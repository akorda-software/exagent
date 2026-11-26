defmodule ExAgent.Observability.ModelAttemptTest do
  use ExUnit.Case, async: true

  alias ExAgent.{Fixture, RequestError, RunError, Store}
  alias ExAgent.Message.{Part, Response, Usage}
  alias ExAgent.Models.{Fallback, Test}

  @request_start [:exagent, :model, :request, :start]
  @request_stop [:exagent, :model, :request, :stop]
  @attempt_start [:exagent, :model, :attempt, :start]
  @attempt_stop [:exagent, :model, :attempt, :stop]

  defmodule RaisingModel do
    @behaviour ExAgent.Model
    defstruct [:name]

    @impl true
    def model_name(model), do: model.name

    @impl true
    def system(_), do: "custom"

    @impl true
    def request(_, _, _, _), do: raise("private model error")

    @impl true
    def request_stream(_, _, _, _), do: Stream.map([1], fn _ -> raise("private model error") end)
  end

  defmodule LabelModel do
    @behaviour ExAgent.Model
    defstruct [:name]

    @impl true
    def model_name(model), do: model.name

    @impl true
    def system(_), do: "custom"

    @impl true
    def request(model, _, _, _) do
      {:ok, %Response{parts: [%Part.Text{content: "done"}], finish_reason: :stop}, model}
    end

    @impl true
    def request_stream(_, _, _, _), do: []
  end

  test "logical requests and attempts export the same bounded model label", %{agent: name} do
    for {label, expected} <- [
          {"model-1.0", "model-1.0"},
          {String.duplicate("m", 400), "other"},
          {<<0xFF, 0xFE>>, "other"}
        ] do
      model = %LabelModel{name: label}
      assert {:ok, _} = ExAgent.run(ExAgent.new(name: name, model: model), "request")

      assert [
               {@request_start, _, %{model: ^expected}},
               {@attempt_start, _, %{model: ^expected}},
               {@attempt_stop, _, %{model: ^expected}},
               {@request_stop, _, %{model: ^expected}}
             ] = observed()
    end
  end

  setup do
    agent = "attempts-#{System.unique_integer([:positive])}"
    handler = make_ref()

    :ok =
      :telemetry.attach_many(
        handler,
        [@request_start, @request_stop, @attempt_start, @attempt_stop],
        &__MODULE__.capture/4,
        {self(), agent}
      )

    on_exit(fn -> :telemetry.detach(handler) end)
    %{agent: agent}
  end

  def capture(event, measurements, %{agent: agent} = metadata, {owner, agent}),
    do: send(owner, {:observed, event, measurements, metadata})

  def capture(_, _, _, _), do: :ok

  for mode <- [:buffered, :stream, :continuation] do
    @tag mode: mode
    test "one event pair per nested leaf and retry (#{mode})", %{
      agent: name,
      mode: mode
    } do
      stream? = mode == :stream
      options = if mode == :continuation, do: [continuation: continuation()], else: []
      rate_limit = %RequestError{provider: :test, status: 429, reason: "private provider error"}

      partial_response = %Response{parts: [], usage: %Usage{input_tokens: 0, output_tokens: nil}}

      primary = %Test{
        system: "provider-a",
        model_name: "model-a",
        script: [
          Test.stream([], {:error, rate_limit}),
          Test.stream([], {:error, %{rate_limit | partial_response: partial_response}})
        ]
      }

      response = %Response{
        parts: [%Part.Text{content: "private reply"}],
        finish_reason: :stop,
        model_name: "private response model",
        usage: Usage.normalized(%{input_tokens: 8, output_tokens: 3, cached_tokens: 2})
      }

      backup = %Test{system: "provider-b", model_name: "model-b", script: [response]}
      inner = Fallback.new(models: [primary, backup], max_retries: 1, backoff_ms: 0)
      agent = ExAgent.new(name: name, model: Fallback.new(models: [inner]), observability: false)

      assert {:ok, result} =
               ExAgent.run(agent, "private prompt", [stream_text: stream?] ++ options)

      assert result.request_count == 1

      assert [
               {@request_start, _, request},
               {@attempt_start, %{system_time: a1_time}, a1},
               {@attempt_stop, %{duration: a1_duration} = a1_m, a1_stop},
               {@attempt_start, %{system_time: a2_time}, a2},
               {@attempt_stop, %{duration: a2_duration} = a2_m, a2_stop},
               {@attempt_start, %{system_time: b_time}, b},
               {@attempt_stop, %{duration: b_duration} = b_m, b_stop},
               {@request_stop, _, %{model_request_id: request_id, model: "model-a"}}
             ] = observed()

      assert request_id == request.model_request_id
      assert %{provider: "provider-a", model: "model-a"} = a1
      assert %{provider: "provider-a", model: "model-a"} = a2
      assert %{provider: "provider-b", model: "model-b"} = b
      namespace = if mode == :continuation, do: "model-attempt"
      assert request.namespace == namespace

      contexts =
        for {start, stop} <- [{a1, a1_stop}, {a2, a2_stop}, {b, b_stop}] do
          assert %{
                   agent: ^name,
                   run_id: run_id,
                   root_run_id: run_id,
                   model_request_id: ^request_id,
                   source: :test,
                   stream: ^stream?,
                   fixture: nil,
                   namespace: ^namespace,
                   telemetry_span_context: context
                 } = start

          assert run_id == result.run_id
          assert is_binary(context)
          assert Map.take(stop, Map.keys(start)) == start
          refute inspect({start, stop}) =~ "private"
          context
        end

      assert length(Enum.uniq([request.telemetry_span_context | contexts])) == 4
      assert Enum.all?([a1_time, a2_time, b_time], &is_integer/1)
      assert Enum.all?([a1_duration, a2_duration, b_duration], &(is_integer(&1) and &1 >= 0))

      assert %{outcome: :failed, http_status: 429, usage_status: :unknown, usage_quality: nil} =
               a1_stop

      assert %{
               outcome: :failed,
               http_status: 429,
               usage_status: :partial,
               usage_quality: "reported"
             } =
               a2_stop

      assert %{
               outcome: :succeeded,
               finish_reason: :stop,
               usage_status: :complete,
               usage_quality: "normalized"
             } =
               b_stop

      assert a1_m == %{duration: a1_duration}
      assert a2_m == %{duration: a2_duration, input_tokens: 0}

      assert b_m == %{
               duration: b_duration,
               input_tokens: 8,
               output_tokens: 3,
               cache_read_tokens: 2
             }
    end
  end

  for stream? <- [false, true] do
    @tag stream?: stream?
    test "an adapter exception still closes the dispatched attempt privately (stream: #{stream?})",
         %{agent: name, stream?: stream?} do
      model = %RaisingModel{name: "private-model-" <> String.duplicate("x", 256)}
      agent = ExAgent.new(name: name, model: model)
      assert {:error, %RunError{}} = ExAgent.run(agent, "private prompt", stream_text: stream?)

      assert [
               {@request_start, _, _},
               {@attempt_start, _,
                %{
                  model: "other",
                  provider: "custom",
                  source: :adapter,
                  telemetry_span_context: span
                }},
               {@attempt_stop, %{duration: _} = measurements,
                %{outcome: :failed, telemetry_span_context: span} = terminal}
             ] = observed()

      assert Map.keys(measurements) == [:duration]
      refute inspect(terminal) =~ "private"
    end
  end

  test "stream totals preserve observed dimensions with mixed quality when the terminal omits them",
       %{agent: name} do
    first = %Usage{input_tokens: 7, output_tokens: nil}

    # A numeric field without availability evidence cannot replace the known
    # subtotal from the earlier cumulative report.
    last = Usage.normalized(%{input_tokens: 90, output_tokens: 3})
    last = put_in(last.accounting["availability"]["input"], "unavailable")

    response = %Response{
      finish_reason: :length,
      parts: [%Part.Text{content: "draft"}],
      usage: last
    }

    script = Test.stream([{:usage, first}], {:finish, response})
    agent = ExAgent.new(name: name, model: %Test{script: [script]})

    assert {:error, %RunError{reason: {:incomplete_response, :length}}} =
             ExAgent.run(agent, "go", stream_text: true)

    assert [
             {@request_start, _, _},
             {@attempt_start, _, _},
             {@attempt_stop, %{duration: _, input_tokens: 7, output_tokens: 3},
              %{
                outcome: :incomplete,
                finish_reason: :length,
                usage_status: :partial,
                usage_quality: "mixed"
              }},
             {@request_stop, _, %{finish_reason: :length}}
           ] = observed()
  end

  @tag :tmp_dir
  test "recording dispatches normally and replay only reports a logical request", %{
    agent: name,
    tmp_dir: dir
  } do
    agent = ExAgent.new(name: name, model: Fallback.new(models: [%Test{}]))
    path = Path.join(dir, "attempt.json")

    assert {:ok, fixture} = Fixture.open(path, mode: :record)
    assert {:ok, recorded} = ExAgent.run(agent, "go", fixture: fixture)
    assert {:ok, %{recorded: 1}} = Fixture.close(fixture)

    assert [
             {@request_start, _, %{fixture: :record}},
             {@attempt_start, _, %{fixture: :record, source: :test}},
             {@attempt_stop, _, %{fixture: :record, source: :test, outcome: :succeeded}},
             {@request_stop, _, %{fixture: :record}}
           ] = observed()

    assert {:ok, fixture} = Fixture.open(path, mode: :replay)
    assert {:ok, replayed} = ExAgent.run(agent, "go", fixture: fixture, stream_text: true)
    assert replayed.output == recorded.output
    assert {:ok, %{hits: 1}} = Fixture.close(fixture)

    assert [
             {@request_start, _, %{fixture: :replay}},
             {@request_stop, _, %{fixture: :replay}}
           ] = observed()
  end

  test "closing a stream emits one cancelled terminal with the last known subtotal", %{
    agent: name
  } do
    usage = %Usage{input_tokens: 7, output_tokens: 0}
    response = %Response{finish_reason: :stop, parts: [%Part.Text{content: "unused"}]}
    script = Test.stream([{:usage, usage}, {:text_delta, "draft"}], {:finish, response})
    agent = ExAgent.new(name: name, model: %Test{script: [script]})

    assert {:text_delta, %{text: "draft"}} =
             agent
             |> ExAgent.run_stream("go")
             |> Enum.find(&match?({:text_delta, _}, &1))

    assert_receive {:observed, @attempt_start, _, %{telemetry_span_context: span}}
    assert_receive {:observed, @attempt_stop, measurements, metadata}, 1_000
    assert %{duration: _, input_tokens: 7, output_tokens: 0} = measurements

    assert %{
             outcome: :cancelled,
             usage_status: :partial,
             usage_quality: "reported",
             telemetry_span_context: ^span
           } = metadata

    refute_received {:observed, @attempt_stop, _, _}
  end

  defp continuation do
    start_supervised!({Store.ETS, name: __MODULE__})

    %{
      store: Store.scoped({Store.ETS, __MODULE__}, "model-attempt"),
      id: "conversation",
      durability: :ephemeral,
      expires_at: nil,
      lease_ms: 60_000,
      active_time_limit_ms: 30_000,
      definition: %{"id" => "fallback", "version" => "1"},
      policy: %{"id" => "policy", "version" => "1"},
      model_ref: %{"id" => "fallback", "version" => "1"},
      model_codec: %{dump: fn _ -> {:ok, %{}} end, load: fn model, _ -> {:ok, model} end}
    }
  end

  defp observed(acc \\ []) do
    receive do
      {:observed, event, measurements, metadata} ->
        observed([{event, measurements, metadata} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end
end
