defmodule ExAgent.FallbackModelTest do
  use ExUnit.Case, async: true

  alias ExAgent.{Continuation, CostGuard, Message, Model, ModelRequestParameters, ModelSettings}
  alias ExAgent.{RequestError, RunError, Server, Store, Tool, UsageLimits}
  alias ExAgent.Message.Usage
  alias ExAgent.Models.{Fallback, ReqLLM}

  defmodule Scripted do
    @moduledoc false
    @behaviour ExAgent.Model
    defstruct [:name, :script, :preflight]

    def new(name, items) do
      {:ok, script} = Agent.start_link(fn -> items end)
      %__MODULE__{name: name, script: script}
    end

    defp next(model, settings) do
      item = Agent.get_and_update(model.script, fn [item | rest] -> {item, rest} end)
      send(Process.get(:owner, self()), {:attempt, model.name, settings && settings.timeout})
      item
    end

    @impl true
    def request(model, _messages, settings, _params) do
      case next(model, settings) do
        :ok ->
          {:ok,
           Message.new_response([%Message.Part.Text{content: model.name}], finish_reason: :stop),
           model}

        %Message.Response{} = response ->
          {:ok, response, model}

        {:raw, result} ->
          result

        error ->
          {:error, error}
      end
    end

    @impl true
    def request_stream(model, _messages, settings, _params) do
      case next(model, settings) do
        {:raw, events} ->
          events

        :ok ->
          response =
            Message.new_response([%Message.Part.Text{content: model.name}], finish_reason: :stop)

          [{:text_delta, model.name}, {:response, response, model}]

        %Message.Response{} = response ->
          [{:usage, response.usage}, {:response, response, model}]

        {:late, error} ->
          [{:text_delta, "partial"}, {:error, error}]

        error ->
          [{:error, error}]
      end
    end

    @impl true
    def validate_resume(%{preflight: nil}, _, _, _), do: :ok
    def validate_resume(model, _, _, params), do: model.preflight.(params)

    @impl true
    def model_name(model), do: model.name
    @impl true
    def system(_), do: "scripted"
    @impl true
    def profile(model), do: %ExAgent.ModelProfile{supports_tools: model.name != "plain"}
  end

  defmodule Unchecked do
    @behaviour ExAgent.Model
    defstruct [:owner]

    @impl true
    def request(model, _, _, _) do
      send(model.owner, {:attempt, "unchecked", nil})

      response =
        Message.new_response([%Message.Part.Text{content: "unchecked"}], finish_reason: :stop)

      {:ok, response, model}
    end

    @impl true
    def model_name(_), do: "unchecked"
    @impl true
    def system(_), do: "scripted"
  end

  defmodule PlainAdapter do
    defstruct []
    def request(model, _, _, _), do: {:ok, Message.new_response([], finish_reason: :stop), model}
    def model_name(_), do: "plain-adapter"
    def system(_), do: "fixture"
  end

  defmodule Stateful do
    @behaviour ExAgent.Model
    defstruct [:name, :owner, :script, :buffer, step: 0]

    @impl true
    def request(%{script: [item | rest]} = model, _, _, _) do
      send(model.owner, {:stateful_attempt, model.name, model.step})
      next = %{model | script: rest, step: model.step + 1}

      case item do
        %RequestError{} = error ->
          {:error, %{error | model: next}}

        :ok ->
          {:ok,
           Message.new_response([%Message.Part.Text{content: model.name}], finish_reason: :stop),
           next}
      end
    end

    @impl true
    def request_stream(model, messages, settings, params) do
      case request(model, messages, settings, params) do
        {:ok, response, next} ->
          [{:response, response, next}]

        {:error, %RequestError{status: 401} = error} ->
          [{:text_delta, "started"}, {:error, error}]

        {:error, error} ->
          [{:error, error}]
      end
    end

    @impl true
    def model_name(model), do: model.name

    @impl true
    def system(_), do: "stateful"
  end

  defp status(code),
    do: %RequestError{provider: :fixture, status: code, reason: :model_request_failed}

  defp transport_error,
    do: %RequestError{provider: :fixture, reason: :model_request_failed, transport: :econnrefused}

  defp mismatch,
    do: %RequestError{provider: :fixture, reason: {:continuation_mismatch, :target}}

  defp fallback(models, opts \\ []),
    do: Fallback.new(Keyword.merge([models: models, backoff_ms: 1, max_backoff_ms: 2], opts))

  defp request(model, settings \\ %ModelSettings{}, params \\ %ModelRequestParameters{}),
    do: Model.request(model, [], settings, params)

  setup do
    Process.put(:owner, self())
    :ok
  end

  test "the recursive codec restores candidate indices before resuming a paused run" do
    alias ExAgent.Models.Test
    alias ExAgent.Message.Part.ToolCall

    start_supervised!({Store.ETS, name: __MODULE__})
    store = Store.scoped({Store.ETS, __MODULE__}, "nested-fallback")
    owner = self()

    effect =
      Tool.new(
        name: "write",
        requires_approval: true,
        call: fn _, _ ->
          send(owner, :wrote)
          "ok"
        end
      )

    call = %ToolCall{tool_name: "write", tool_call_id: "once", args: %{}}
    script = [{:tool_calls, [call]}, "restored"]
    model = fallback([fallback([%Test{script: script}]), %Test{label: "backup"}])
    agent = ExAgent.new(model: model, tools: [effect])
    ref = %{"id" => "fallback", "version" => "1"}

    config = %{
      id: "codec",
      store: store,
      durability: :ephemeral,
      expires_at: nil,
      lease_ms: 60_000,
      definition: ref,
      policy: ref,
      model_ref: ref,
      model_codec: ReqLLM.codec()
    }

    assert {:error, %RunError{hint: :configure_model_codec} = error} =
             ExAgent.run(agent, "go", continuation: config)

    assert Exception.message(error) =~ "ExAgent.Models.Fallback"
    refute_received :wrote

    codec =
      Fallback.codec(%{
        dump: fn %Test{index: index} -> {:ok, index} end,
        load: fn %Test{} = test, index when is_integer(index) -> {:ok, %{test | index: index}} end
      })

    config = %{config | model_codec: codec}
    assert {:ok, %{status: :paused}} = ExAgent.run(agent, "go", continuation: config)
    assert {:ok, [approval]} = Continuation.pending(store, config.id)

    assert {:ok, %{continuation: pending_ref}} =
             Continuation.decide(store, approval, :approve,
               actor: :operator,
               authorize: fn :operator, :approve, _ -> {:ok, "operator"} end
             )

    assert {:ok,
            %{
              output: "restored",
              model: %Fallback{
                models: [
                  %Fallback{models: [%Test{index: 2}]},
                  %Test{index: 0}
                ]
              }
            }} = ExAgent.resume(agent, pending_ref, continuation: config)

    assert_received :wrote
    refute_received :wrote

    assert {:error, :model_state_not_restorable} =
             codec.load.(model, %{"version" => 1, "models" => [0]})
  end

  test "resume preflight skips mismatches and stops at acceptance or a terminal error" do
    candidate = fn name, result ->
      %{
        Scripted.new(name, [])
        | preflight: fn _ ->
            send(self(), {:checked, name})
            result
          end
      }
    end

    wrong_target = candidate.("wrong-target", {:error, mismatch()})
    accepts = candidate.("accepts", :ok)
    rejects = candidate.("rejects", {:error, :invalid_history})
    params = %ModelRequestParameters{}

    assert :ok =
             Model.validate_resume(fallback([wrong_target, accepts, rejects]), [], nil, params)

    assert_received {:checked, "wrong-target"}
    assert_received {:checked, "accepts"}
    refute_received {:checked, "rejects"}

    assert {:error, :invalid_history} =
             Model.validate_resume(fallback([wrong_target, rejects, accepts]), [], nil, params)

    assert_received {:checked, "wrong-target"}
    assert_received {:checked, "rejects"}
    refute_received {:checked, "accepts"}
  end

  test "a hard preflight error prevents both buffered and streaming dispatch" do
    reason = :model_continuation_preflight_required

    primary = %{
      Scripted.new("primary", [:ok, :ok])
      | preflight: fn _ -> {:error, reason} end
    }

    backup = Scripted.new("backup", [:ok, :ok])
    model = fallback([primary, backup])

    assert {:error, %RequestError{provider: nil, reason: ^reason}} = request(model)

    assert [{:error, %RequestError{provider: nil, reason: ^reason}}] =
             model |> Model.request_stream([], nil, %ModelRequestParameters{}) |> Enum.to_list()

    refute_received {:attempt, _, _}
  end

  test "an ordinary nested fallback can dispatch a model without a resume preflight" do
    primary = %{Scripted.new("primary", []) | preflight: fn _ -> {:error, mismatch()} end}
    nested = fallback([%Unchecked{owner: self()}])

    assert {:ok, response, _} = request(fallback([primary, nested]))
    assert Message.Response.text(response) == "unchecked"
    assert_received {:attempt, "unchecked", _}
    refute_received {:attempt, "primary", _}
  end

  test "persisted fallback rejects unsafe candidates before opening a record" do
    start_supervised!({Store.ETS, name: __MODULE__})
    store = Store.scoped({Store.ETS, __MODULE__}, "fallback")

    config = %{
      id: "preflight",
      store: store,
      durability: :ephemeral,
      expires_at: nil,
      deadline_at: nil,
      lease_ms: 60_000,
      active_time_limit_ms: 30_000,
      definition: %{"id" => "fallback", "version" => "1"},
      policy: %{"id" => "fallback-policy", "version" => "1"},
      model_ref: %{"id" => "fallback-model", "version" => "1"},
      model_codec: %{
        dump: fn _ -> {:ok, %{}} end,
        load: fn model, %{} -> {:ok, model} end
      }
    }

    primary = Scripted.new("primary", [status(503)])
    backup = Scripted.new("backup", [:ok])
    rejects = %{primary | preflight: fn _ -> {:error, :invalid_history} end}
    nested = fallback([%Unchecked{owner: self()}])

    # The preflight reports a model failure as a request would; a missing callback
    # keeps its own reason.
    for {models, reason} <- [
          {[rejects, backup],
           {:model_request_failed, %RequestError{provider: nil, reason: :invalid_history}}},
          {[primary, nested], :model_continuation_preflight_required}
        ] do
      agent = ExAgent.new(model: fallback(models, max_retries: 0))

      assert {:error, %RunError{reason: ^reason, partial: %{request_count: 0}}} =
               ExAgent.run(agent, "go", continuation: config)

      assert {:error, :not_found} = Continuation.get(store, config.id)
      refute_received {:attempt, _, _}
    end

    wrong_target = %{primary | preflight: fn _ -> {:error, mismatch()} end}
    agent = ExAgent.new(model: fallback([wrong_target, backup], max_retries: 0))

    assert {:ok, %{output: "backup", request_count: 1}} =
             ExAgent.run(agent, "go", continuation: config)

    assert {:ok, %{status: :completed}} = Continuation.get(store, config.id)
    assert_received {:attempt, "backup", _}
    refute_received {:attempt, _, _}
  end

  test "a nested fallback dispatches the primary without preflighting its unused backup" do
    primary = Scripted.new("primary", [:ok])

    backup = %{
      Scripted.new("backup", [])
      | preflight: fn _ ->
          send(self(), :checked_backup)
          :ok
        end
    }

    assert {:ok, response, _} = request(fallback([fallback([primary, backup])]))
    assert Message.Response.text(response) == "primary"
    assert_received {:attempt, "primary", _}
    refute_received :checked_backup
  end

  test "retries transient statuses, then falls back to the next model" do
    a = Scripted.new("a", [status(429), status(503), status(500)])
    b = Scripted.new("b", [:ok])
    ref = :telemetry_test.attach_event_handlers(self(), [[:exagent, :model, :retry]])

    assert {:ok, response, %Fallback{models: [_, _]}} = request(fallback([a, b]))
    assert Message.Response.text(response) == "b"

    for name <- ~w(a a a b), do: assert_receive({:attempt, ^name, _})
    refute_receive {:attempt, _, _}, 0

    assert_receive {[:exagent, :model, :retry], ^ref, %{attempt: 1}, %{fallback: false}}
    assert_receive {[:exagent, :model, :retry], ^ref, %{attempt: 2}, %{fallback: false}}

    assert_receive {[:exagent, :model, :retry], ^ref, %{attempt: 3},
                    %{fallback: true, status: 500}}
  end

  test "non-transient errors, partial responses and transport failures are not retried by default" do
    for error <- [
          %{status(400) | retry_after_ms: 10},
          status(401),
          %{status(503) | partial_response: Message.new_response([]), retry_after_ms: 10},
          transport_error(),
          {:unsupported, :tools}
        ] do
      a = Scripted.new("a", [error])
      b = Scripted.new("b", [:ok])

      expected =
        if is_struct(error, RequestError),
          do: error,
          else: %RequestError{provider: nil, reason: error}

      assert {:error, ^expected} = request(fallback([a, b]))
      assert_receive {:attempt, "a", _}
      refute_receive {:attempt, _, _}, 0
    end

    a = Scripted.new("a", [transport_error()])
    b = Scripted.new("b", [:ok])
    assert {:ok, _, _} = request(fallback([a, b], retry_transport: true, max_retries: 0))

    # Without a transport failure, a status-less error (e.g. a decode or
    # pre-IO failure) is never retried, even with retry_transport.
    opaque = %RequestError{provider: :fixture, reason: :model_request_failed}
    a = Scripted.new("a", [opaque])
    b = Scripted.new("b", [:ok])
    assert {:error, ^opaque} = request(fallback([a, b], retry_transport: true))
  end

  test "the run deadline bounds every attempt and stops retries that would outlive it" do
    a = Scripted.new("a", [status(503), status(503)])
    deadline = System.monotonic_time(:millisecond) + 1_000

    assert {:error, %RequestError{status: 503}} =
             request(
               fallback([a], backoff_ms: 5_000, max_backoff_ms: 5_000),
               %ModelSettings{timeout: 30_000},
               %ModelRequestParameters{deadline: deadline}
             )

    assert_receive {:attempt, "a", timeout} when timeout <= 1_000
    refute_receive {:attempt, _, _}, 0
  end

  test "an elapsed deadline prevents the first dispatch even with a custom child" do
    primary = Scripted.new("a", [:ok])
    expired = %ModelRequestParameters{deadline: System.monotonic_time(:millisecond) - 1}

    assert {:error, %RequestError{provider: :fallback, reason: {:timeout, :total}}} =
             request(fallback([primary]), nil, expired)

    refute_received {:attempt, _, _}
  end

  test "exhausting incompatible candidates preserves the dispatched provider error" do
    error = %{status(503) | retry_after_ms: 75_000}
    primary = Scripted.new("primary", [error])

    incompatible = %{
      Scripted.new("incompatible", [])
      | preflight: fn _ -> {:error, mismatch()} end
    }

    assert {:error, ^error} = request(fallback([primary, incompatible], max_retries: 0))
    assert_received {:attempt, "primary", _}
    refute_received {:attempt, _, _}
  end

  test "expired requests skip all compatibility callbacks, while explicit restore still checks them" do
    rejected = mismatch()

    leaf = %{
      Scripted.new("leaf", [])
      | preflight: fn _ ->
          send(self(), :checked)
          {:error, rejected}
        end
    }

    group = fallback([fallback([leaf, leaf, leaf]), leaf])
    params = %ModelRequestParameters{deadline: System.monotonic_time(:millisecond) - 1}

    for mode <- [:buffered, :stream] do
      assert {:error, %RequestError{provider: :fallback, reason: {:timeout, :total}}} =
               request_error(mode, group, params)

      refute_received :checked
      refute_received {:attempt, _, _}
    end

    assert {:error, ^rejected} = Model.validate_resume(group, [], nil, params)
    for _ <- 1..4, do: assert_received(:checked)
    assert {:error, ^rejected} = request(group)
  end

  defp request_error(:buffered, group, params), do: request(group, nil, params)

  defp request_error(:stream, group, params) do
    [error] = Model.request_stream(group, [], nil, params) |> Enum.to_list()
    error
  end

  test "an expired final mismatch reports timeout and skips any remaining nested validators" do
    slow = %{
      Scripted.new("slow", [])
      | preflight: fn params ->
          send(self(), :slow_checked)
          Process.sleep(max(0, params.deadline - System.monotonic_time(:millisecond)) + 1)
          {:error, mismatch()}
        end
    }

    other = %{
      Scripted.new("other", [])
      | preflight: fn _ ->
          send(self(), :other_checked)
          {:error, mismatch()}
        end
    }

    for mode <- [:buffered, :stream],
        group <- [fallback([slow]), fallback([fallback([slow, other]), other])] do
      params = %ModelRequestParameters{deadline: System.monotonic_time(:millisecond) + 100}

      assert {:error, %RequestError{provider: :fallback, reason: {:timeout, :total}}} =
               request_error(mode, group, params)

      assert_received :slow_checked
      refute_received :other_checked
      refute_received {:attempt, _, _}
    end
  end

  test "expiry inside a selected nested group preserves a prior dispatched candidate's state and error" do
    error = status(503)

    for mode <- [:buffered, :stream] do
      calls = :atomics.new(1, [])

      leaf = %{
        Scripted.new("leaf", [])
        | preflight: fn params ->
            if :atomics.add_get(calls, 1, 1) == 1 do
              :ok
            else
              Process.sleep(max(0, params.deadline - System.monotonic_time(:millisecond)) + 1)
              {:error, mismatch()}
            end
          end
      }

      primary = %Stateful{name: "primary", owner: self(), script: [error]}
      inner = fallback([leaf])
      group = fallback([primary, inner], max_retries: 0)
      expected = %{error | model: %{group | models: [%{primary | script: [], step: 1}, inner]}}
      params = %ModelRequestParameters{deadline: System.monotonic_time(:millisecond) + 100}
      assert {:error, ^expected} = request_error(mode, group, params)
      assert :atomics.get(calls, 1) == 2
      assert_received {:stateful_attempt, "primary", 0}
      refute_received {:attempt, _, _}
    end
  end

  for stream? <- [false, true] do
    test "a nested preflight error stops fallback while keeping dispatched state (stream=#{stream?})" do
      primary = %Stateful{name: "primary", owner: self(), script: [status(503)]}
      rejected = %{status(503) | reason: :invalid_history, model: primary, retry_after_ms: 75_000}

      blocked = %{Scripted.new("blocked", [:ok]) | preflight: fn _ -> {:error, rejected} end}
      inner = fallback([primary, blocked], max_retries: 0)
      backup = Scripted.new("outer", [:ok])
      outer = fallback([inner, backup], max_retries: 0)
      updated_inner = %{inner | models: [%{primary | step: 1, script: []}, blocked]}
      expected = %{rejected | model: %{outer | models: [updated_inner, backup]}}

      if unquote(stream?) do
        assert [{:error, ^expected}] =
                 outer
                 |> Model.request_stream([], nil, %ModelRequestParameters{})
                 |> Enum.to_list()
      else
        assert {:error, ^expected} = request(outer)
      end

      assert_received {:stateful_attempt, "primary", 0}
      refute_received {:stateful_attempt, _, _}
      refute_received {:attempt, _, _}
    end

    test "a nested provider error reaches the outer fallback (stream=#{stream?})" do
      primary = Scripted.new("primary", [%{status(503) | retry_after_ms: 75_000}])

      incompatible = %{
        Scripted.new("incompatible", [])
        | preflight: fn _ -> {:error, mismatch()} end
      }

      inner = fallback([primary, incompatible], max_retries: 0)
      outer = fallback([inner, Scripted.new("outer", [:ok])], max_retries: 0)

      assert {:ok, %{output: "outer", request_count: 1}} =
               ExAgent.run(ExAgent.new(model: outer), "go", stream_text: unquote(stream?))

      assert_received {:attempt, "primary", _}
      assert_received {:attempt, "outer", _}
      refute_received {:attempt, _, _}
    end
  end

  for mode <- [:buffered, :stream] do
    test "retries check the history against updated candidate state (#{mode})" do
      ref = :telemetry_test.attach_event_handlers(self(), [[:exagent, :model, :retry]])
      veto = %{status(503) | reason: :invalid_history}

      for rejection <- [mismatch(), veto] do
        updated = %{
          Scripted.new("updated", [:ok])
          | preflight: fn _ ->
              assert_received {[:exagent, :model, :retry], ^ref, %{delay_ms: 1},
                               %{fallback: false}}

              send(self(), :updated_preflight)
              {:error, rejection}
            end
        }

        primary = Scripted.new("primary", [%{status(503) | model: updated, retry_after_ms: 1}])
        backup = Scripted.new("backup", [:ok])
        group = fallback([primary, backup], max_retries: 1, backoff_ms: 0)
        expected_group = %{group | models: [updated, backup]}

        result =
          case unquote(mode) do
            :buffered ->
              request(group)

            :stream ->
              group |> Model.request_stream([], nil, %ModelRequestParameters{}) |> Enum.to_list()
          end

        if rejection == veto do
          error = {:error, %{veto | model: expected_group}}
          assert result == if(unquote(mode) == :stream, do: [error], else: error)
        else
          case unquote(mode) do
            :buffered -> assert {:ok, _response, ^expected_group} = result
            :stream -> assert [{:text_delta, "backup"}, {:response, _, ^expected_group}] = result
          end

          assert_received {:attempt, "backup", _}
        end

        assert_received {:attempt, "primary", _}
        assert_received :updated_preflight
        refute_received {:attempt, _, _}
      end
    end

    test "an unhinted backoff outside the deadline goes straight to the backup (#{mode})" do
      ref = :telemetry_test.attach_event_handlers(self(), [[:exagent, :model, :retry]])
      primary = Scripted.new("primary", [status(503)])
      backup = Scripted.new("backup", [:ok])
      model = fallback([primary, backup], backoff_ms: 10_000, max_backoff_ms: 10_000)
      params = %ModelRequestParameters{deadline: System.monotonic_time(:millisecond) + 1_000}

      case unquote(mode) do
        :buffered ->
          assert {:ok, response, _} = request(model, nil, params)
          assert Message.Response.text(response) == "backup"

        :stream ->
          assert [{:text_delta, "backup"}, {:response, _, _}] =
                   model |> Model.request_stream([], nil, params) |> Enum.to_list()
      end

      assert_received {:attempt, "primary", _}
      assert_received {:attempt, "backup", timeout} when timeout > 0 and timeout <= 1_000
      refute_received {:attempt, _, _}
      assert_received {[:exagent, :model, :retry], ^ref, %{delay_ms: 0}, %{fallback: true}}
    end

    test "a backup whose preflight exhausts the deadline is never called (#{mode})" do
      error = status(503)
      primary = Scripted.new("primary", [error])
      preflight_result = if unquote(mode) == :buffered, do: {:error, :invalid_history}, else: :ok

      backup = %{
        Scripted.new("backup", [:ok])
        | preflight: fn params ->
            send(self(), :backup_preflight)
            Process.sleep(max(0, params.deadline - System.monotonic_time(:millisecond)) + 1)
            preflight_result
          end
      }

      model = fallback([primary, backup], max_retries: 0)
      params = %ModelRequestParameters{deadline: System.monotonic_time(:millisecond) + 250}

      case unquote(mode) do
        :buffered ->
          assert {:error, ^error} = request(model, nil, params)

        :stream ->
          events = Model.request_stream(model, [], nil, params)
          refute_received {:attempt, _, _}
          assert [{:error, ^error}] = Enum.to_list(events)
      end

      assert_received {:attempt, "primary", _}
      assert_received :backup_preflight
      refute_received {:attempt, "backup", _}
    end
  end

  test "without a deadline every attempt keeps its receive timeout" do
    a = Scripted.new("a", [status(503), :ok])
    assert {:ok, _, _} = request(fallback([a]), %ModelSettings{timeout: 30_000})
    assert_receive {:attempt, "a", 30_000}
    assert_receive {:attempt, "a", 30_000}
  end

  test "the same candidate waits at least the hint and only uses it once" do
    ref = :telemetry_test.attach_event_handlers(self(), [[:exagent, :model, :retry]])
    a = Scripted.new("a", [%{status(429) | retry_after_ms: 30}, status(503), :ok])

    a = %{
      a
      | preflight: fn _ ->
          send(self(), :checked_unchanged)
          :ok
        end
    }

    start = System.monotonic_time(:millisecond)
    assert {:ok, _, _} = request(fallback([a], backoff_ms: 0, max_backoff_ms: 30))
    assert System.monotonic_time(:millisecond) - start >= 30
    assert_received :checked_unchanged
    refute_received :checked_unchanged
    assert_receive {[:exagent, :model, :retry], ^ref, %{delay_ms: 30}, %{fallback: false}}
    assert_receive {[:exagent, :model, :retry], ^ref, %{delay_ms: 0}, %{fallback: false}}
  end

  test "a retry still fits the deadline when its observer has already waited the provider delay" do
    ref = make_ref()
    event = [:exagent, :model, :retry]
    name = "observed retry"
    assert :ok = :telemetry.attach(ref, event, &__MODULE__.wait_on_retry/4, {self(), name})
    on_exit(fn -> :telemetry.detach(ref) end)

    error = %{status(429) | retry_after_ms: 800}
    primary = Scripted.new(name, [error, :ok])
    model = fallback([primary], backoff_ms: 0, max_backoff_ms: 800, max_retries: 1)
    params = %ModelRequestParameters{deadline: System.monotonic_time(:millisecond) + 1_400}

    assert {:ok, _, _} = request(model, nil, params)
    assert_received {:observed_retry, 800}
    assert_received {:attempt, ^name, _}
    assert_received {:attempt, ^name, _}
    refute_received {:attempt, _, _}
  end

  def wait_on_retry(_event, %{delay_ms: delay}, %{model: name}, {owner, name})
      when owner == self() do
    send(owner, {:observed_retry, delay})
    Process.sleep(delay)
  end

  def wait_on_retry(_, _, _, _), do: :ok

  test "an excessive wait skips remaining retries and goes directly to the backup" do
    ref = :telemetry_test.attach_event_handlers(self(), [[:exagent, :model, :retry]])

    for {ceiling, deadline} <- [{100, nil}, {60_000, System.monotonic_time(:millisecond) + 5_000}] do
      a = Scripted.new("a", [%{status(429) | retry_after_ms: 60_000}])
      b = Scripted.new("b", [:ok])
      model = fallback([a, b], max_backoff_ms: ceiling)
      assert {:ok, _, _} = request(model, nil, %ModelRequestParameters{deadline: deadline})
      assert_receive {:attempt, "a", _}
      assert_receive {:attempt, "b", _}
      assert_receive {[:exagent, :model, :retry], ^ref, %{delay_ms: 0}, %{fallback: true}}
      refute_receive {[:exagent, :model, :retry], ^ref, _, _}, 0
    end
  end

  test "Retry-After accepts a single delta or future HTTP-date" do
    alias ExAgent.Models.RetryAfter
    assert RetryAfter.from_headers(%{"retry-after" => ["60"]}) == 60_000
    assert RetryAfter.from_headers([{"ReTrY-AfTeR", "0"}]) == 0
    assert RetryAfter.from_headers([{"retry-after", "00060"}]) == 60_000
    future = DateTime.add(DateTime.utc_now(), 60, :second)

    hint =
      RetryAfter.from_headers([
        {"Retry-After", Calendar.strftime(future, "%a, %d %b %Y %H:%M:%S GMT")}
      ])

    assert hint in 55_000..60_000

    assert RetryAfter.from_headers([{"Retry-After", String.duplicate("9", 8192)}]) ==
             RetryAfter.overflow_ms()

    for headers <- [
          nil,
          %{},
          %{"retry-after" => ["60", "120"]},
          [{"Retry-After", "60"}, {"retry-after", "60"}]
        ] do
      assert is_nil(RetryAfter.from_headers(headers))
    end

    for invalid <- ["", "invalid", "-5", "+5", "60 ", "30, 60", "Mon, 01 Jan 2024 09:00:00 GMT"] do
      assert is_nil(RetryAfter.from_headers([{"retry-after", invalid}]))
    end
  end

  test "streams retry only before the first event" do
    a = Scripted.new("a", [status(529)])
    b = Scripted.new("b", [:ok])
    model = fallback([a, b], max_retries: 0)

    events = Model.request_stream(model, [], %ModelSettings{}, %ModelRequestParameters{})

    assert [{:text_delta, "b"}, {:response, _, %Fallback{models: [^a, %Scripted{name: "b"}]}}] =
             Enum.to_list(events)

    late = Scripted.new("a", [{:late, %{status(503) | retry_after_ms: 1}}])
    events = Model.request_stream(fallback([late, b]), [], nil, %ModelRequestParameters{})
    assert [{:text_delta, "partial"}, {:error, %RequestError{status: 503}}] = Enum.to_list(events)
  end

  test "a usage update commits the model stream before the caller sees any text" do
    alias ExAgent.Models.Test
    owner = self()

    backup = %Test{
      script: [
        fn ->
          send(owner, :backup)
          "backup answer"
        end
      ]
    }

    run = fn model_events ->
      primary = %Test{script: [Test.stream(model_events, {:error, status(503)})]}
      agent = ExAgent.new(model: fallback([primary, backup], max_retries: 0))
      Enum.to_list(ExAgent.run_stream(agent, "go"))
    end

    assert {:result, %{output: "backup answer"}} = List.last(run.([]))
    assert_received :backup

    usage = %Usage{input_tokens: 40, output_tokens: 1}
    events = run.(usage: usage)
    refute Enum.any?(events, &match?({:text_delta, _}, &1))
    refute_received :backup

    assert {:error,
            %RunError{
              reason: {:model_request_failed, %RequestError{status: 503}},
              partial: %{usage: %Usage{input_tokens: 40, output_tokens: 1}}
            }} = List.last(events)
  end

  test "a buffered result with invalid candidate state cannot authorize tools or replace the model" do
    owner = self()

    tool =
      Tool.new(
        name: "effect",
        parameters_json_schema: %{"type" => "object"},
        call: fn _, _ ->
          send(owner, :effect)
          "done"
        end
      )

    call = %Message.Part.ToolCall{tool_name: "effect", tool_call_id: "call-1", args: %{}}
    malformed = {:ok, Message.new_response([call], finish_reason: :tool_calls), %{}}
    primary = Scripted.new("primary", [{:raw, malformed}, :ok])
    backup = Scripted.new("backup", [:ok])
    group = fallback([primary, backup])
    server = start_supervised!({Server, agent: ExAgent.new(model: group, tools: [tool])})

    assert {:error,
            %RunError{
              reason:
                {:model_request_failed,
                 %RequestError{provider: nil, reason: :invalid_model_result}},
              partial: %{model: ^group, request_count: 1}
            }} = Server.chat(server, "first")

    assert Agent.get(primary.script, & &1) == [:ok]
    refute_received :effect

    assert {:ok, %{output: "primary", model: ^group}} = Server.chat(server, "second")
    assert Agent.get(backup.script, & &1) == [:ok]
  end

  for stream? <- [false, true] do
    @stateful_stream stream?
    test "Server retains the Fallback after a candidate error with state (stream: #{@stateful_stream})" do
      first_error = %{status(401) | retry_after_ms: 123}
      next_error = status(503)
      primary = %Stateful{name: "primary", owner: self(), script: [first_error, next_error]}

      backup = %Stateful{
        name: "backup",
        owner: self(),
        script: [:ok],
        buffer: :binary.copy("x", 20_480)
      }

      group = fallback([primary, backup], max_retries: 0)
      agent = ExAgent.new(model: group)
      server = start_supervised!({Server, agent: agent, agent_id: "fallback-error-state"})
      updated_group = %{group | models: [%{primary | script: [next_error], step: 1}, backup]}

      assert {:error,
              %RunError{
                reason: {:model_request_failed, ^first_error},
                partial: %{model: ^updated_group}
              }} = Server.chat(server, "first", stream_text: @stateful_stream)

      assert {:ok, %{output: "backup", model: %Fallback{models: [updated, _]}}} =
               Server.chat(server, "second", stream_text: @stateful_stream)

      assert updated.step == 2
      assert_received {:stateful_attempt, "primary", 0}
      assert_received {:stateful_attempt, "primary", 1}
      assert_received {:stateful_attempt, "backup", 0}
      refute_received {:stateful_attempt, _, _}
    end
  end

  test "retry uses the state of the failed attempt and keeps the direct Model error shape" do
    error = %{status(503) | retry_after_ms: 0}
    primary = %Stateful{name: "primary", owner: self(), script: [error, :ok]}
    backup = %Stateful{name: "backup", owner: self(), script: [:ok]}
    next = %{primary | step: 1, script: [:ok]}

    assert {:error, %RequestError{model: ^next, status: 503, retry_after_ms: 0}} =
             request(primary)

    assert_received {:stateful_attempt, "primary", 0}

    assert {:ok, response, %Fallback{models: [%Stateful{step: 2}, ^backup]}} =
             request(fallback([primary, backup], max_retries: 1))

    assert Message.Response.text(response) == "primary"
    assert_received {:stateful_attempt, "primary", 0}
    assert_received {:stateful_attempt, "primary", 1}
    refute_received {:stateful_attempt, _, _}
  end

  test "preflight cannot supply state even after an attempt has updated a candidate" do
    primary = %Stateful{name: "primary", owner: self(), script: [status(503)]}
    rejected = %{status(400) | model: primary}
    backup = %{Scripted.new("backup", []) | preflight: fn _ -> {:error, rejected} end}

    assert {:error, %RequestError{status: 400, model: nil}} =
             request(fallback([backup], max_retries: 0))

    assert {:error, %RequestError{status: 400, model: %Fallback{models: [updated, ^backup]}}} =
             request(fallback([primary, backup], max_retries: 0))

    assert updated.step == 1
    assert_received {:stateful_attempt, "primary", 0}
    refute_received {:attempt, _, _}
    refute_received {:stateful_attempt, _, _}
  end

  for stream? <- [false, true] do
    @stream stream?
    test "metric limits use partial coverage and retain the answering attempt's estimate (stream: #{@stream})" do
      for {limits, reason} <- [
            {%UsageLimits{input_tokens_limit: 12}, {:accounting_unavailable, "input", :missing}},
            {%UsageLimits{accounting: :estimated, request_limit: 2, max_budget_cents: 4},
             {:usage_limit_exceeded, :budget_cents, 5.0}}
          ] do
        agent = usage_agent(Scripted.new("primary", [status(504)]), limits)

        assert {:error, %RunError{reason: ^reason, partial: partial}} =
                 ExAgent.run(agent, "go", stream_text: @stream, estimate_cost: usage_price())

        assert partial.request_count == 1
        assert partial.usage_status == :partial
        assert partial.cost_cents == nil
        assert %Usage{input_tokens: 3, output_tokens: 2, accounting: accounting} = partial.usage
        assert %{"availability" => "partial", "subtotal_cents" => 5.0} = accounting["cost"]
        assert_received {:attempt, "primary", _}
        assert_received {:attempt, "backup", _}
        refute_received {:attempt, _, _}
        refute_received :effect
      end
    end
  end

  test "usage on a terminal error covers only the attempts that reported it" do
    usage = Usage.with_cost(%Usage{input_tokens: 3, output_tokens: 2}, 5, "estimator")
    response = Message.new_response([%Message.Part.Text{content: "partial"}], usage: usage)
    error = %{status(503) | partial_response: response, retry_after_ms: 70_000}

    for mode <- [:buffered, :first_event, :after_delta], previous <- [:dispatched, :skipped] do
      {primary, expected_usage} =
        case previous do
          :dispatched ->
            {Scripted.new("primary", [status(503)]), Usage.partial(usage)}

          :skipped ->
            {%{Scripted.new("primary", []) | preflight: fn _ -> {:error, mismatch()} end}, usage}
        end

      item = if mode == :after_delta, do: {:late, error}, else: error
      backup = Scripted.new("backup", [item])
      model = fallback([primary, backup, Scripted.new("unused", [:ok])], max_retries: 0)
      expected = %{error | partial_response: %{response | usage: expected_usage}}

      case mode do
        :buffered ->
          assert {:error, ^expected} = request(model)

        stream_mode ->
          events = Model.request_stream(model, [], nil, %ModelRequestParameters{})
          prefix = if stream_mode == :after_delta, do: [{:text_delta, "partial"}], else: []
          assert Enum.to_list(events) == prefix ++ [{:error, expected}]
      end

      if previous == :dispatched, do: assert_received({:attempt, "primary", _})
      assert_received {:attempt, "backup", _}
      refute_received {:attempt, _, _}
    end
  end

  test "only a dispatched failure leaves a coverage gap when the run can continue" do
    failed = Scripted.new("primary", [status(503), status(503)])
    skipped = %{Scripted.new("primary", []) | preflight: fn _ -> {:error, mismatch()} end}

    for {primary, expected, cost} <- [{failed, :partial, nil}, {skipped, :complete, 5.0}] do
      agent = usage_agent(primary, %UsageLimits{request_limit: 2})

      assert {:ok,
              %{output: "done", request_count: 2, usage_status: ^expected, cost_cents: ^cost}} =
               ExAgent.run(agent, "go", estimate_cost: usage_price())

      if expected == :partial do
        assert_received {:attempt, "primary", _}
        assert_received {:attempt, "primary", _}
      end

      assert_received {:attempt, "backup", _}
      assert_received {:attempt, "backup", _}
      refute_received {:attempt, _, _}
      assert_received :effect
      refute_received :effect
    end
  end

  defp usage_agent(primary, limits) do
    owner = self()

    call = %Message.Part.ToolCall{tool_name: "effect", tool_call_id: "write-1", args: %{}}

    first =
      Message.new_response([call],
        usage: %Usage{input_tokens: 3, output_tokens: 2},
        finish_reason: :tool_calls
      )

    last =
      Message.new_response([%Message.Part.Text{content: "done"}],
        usage: %Usage{input_tokens: 0, output_tokens: 0},
        finish_reason: :stop
      )

    tool =
      Tool.new(
        name: "effect",
        takes_ctx: false,
        call: fn _ ->
          send(owner, :effect)
          "receipt"
        end
      )

    ExAgent.new(
      model: fallback([primary, Scripted.new("backup", [first, last])], max_retries: 0),
      tools: [tool],
      usage_limits: limits
    )
  end

  defp usage_price,
    do: CostGuard.estimator(%{input_per_1k_cents: 1_000, output_per_1k_cents: 1_000})

  test "profile, binding and options are conservative" do
    tools = Scripted.new("a", [])
    plain = Scripted.new("plain", [])
    assert %{supports_tools: false} = Model.profile(fallback([tools, plain]))
    assert %{supports_tools: true} = Model.profile(fallback([tools, tools]))

    assert {:ok, %{"adapter" => "exagent.fallback", "models" => [nil, nil]}} =
             Model.continuation_binding(fallback([tools, tools]))

    # Strict accounting rejects :normalized, so it must not hide behind :unknown.
    normalized = ReqLLM.new(model: spec("model-a"), profile: :chat_tools_v1)
    assert %{accounting_quality: :normalized} = Model.profile(fallback([normalized, tools]))
    assert %{accounting_quality: :unknown} = Model.profile(fallback([tools, tools]))

    for opts <- [
          [models: []],
          [models: [tools], max_retries: -1],
          [models: [tools], retry_statuses: [1]]
        ] do
      assert_raise ArgumentError, fn -> Fallback.new(opts) end
    end
  end

  test "the effective profile advertises audio only when every fallback candidate supports it" do
    audio = ReqLLM.new(model: "google:gemini-3.5-flash-lite", profile: :gemini_v1)
    unspecified = Scripted.new("plain", [])
    nested = fallback([audio, audio])

    assert %{supports_audio_input: false} = Model.profile(unspecified)
    assert %{supports_audio_input: true} = Model.profile(fallback([audio, nested]))
    assert %{supports_audio_input: false} = Model.profile(fallback([nested, unspecified]))
  end

  test "the audio discovery flag preserves a candidate's C7 handoff catalog fingerprint" do
    model = %ExAgent.Models.Test{}
    specialist = ExAgent.new(name: "specialist", model: model)
    handoff = ExAgent.Handoff.new(id: "specialist", description: "Specialist", agent: specialist)
    root = ExAgent.new(name: "router", model: model, handoffs: [handoff])
    hash = "544a79382cbedff819d6e27a13214fdfe4cc53ee87c115e30db560e06daeda05"

    assert {:ok, %{fingerprint: ^hash}} =
             ExAgent.Continuation.HandoffCatalog.verify(root, %{policy: nil}, %{
               "catalog_hash" => hash
             })
  end

  test "admission rejects non-executable candidates before trying any model" do
    primary = %{
      Scripted.new("primary", [status(503)])
      | preflight: fn _ ->
          send(self(), :checked)
          :ok
        end
    }

    raw = struct(LLMDB.Model, provider: :openai, id: "unresolved")

    for {model, field} <- [
          {%Fallback{models: [primary, raw]}, :models},
          {%Fallback{models: [primary, %Fallback{models: [Date.utc_today()]}]}, :models},
          {%Fallback{models: [primary | :invalid]}, :models},
          {%Fallback{models: [primary], retry_statuses: [503 | :invalid]}, :retry_statuses}
        ] do
      assert_raise ArgumentError, ~r/^invalid Models.Fallback option #{inspect(field)}/, fn ->
        Fallback.new(models: model.models, retry_statuses: model.retry_statuses)
      end

      expected = {:error, %RequestError{provider: :fallback, reason: {:invalid_option, field}}}
      params = %ModelRequestParameters{}
      assert request(model, nil, params) == expected
      assert model |> Model.request_stream([], nil, params) |> Enum.to_list() == [expected]
      # The resume preflight keeps its own bare reasons (it is not a request).
      assert Model.validate_resume(model, [], nil, params) == {:error, {:invalid_option, field}}
      refute_received :checked
      refute_received {:attempt, _, _}
    end

    adapter = %PlainAdapter{}
    assert {:ok, _, %Fallback{models: [^adapter]}} = request(Fallback.new(models: [adapter]))
  end

  test "agent entry points reject an invalid fallback before admitting a request" do
    primary = Scripted.new("primary", [:ok])
    invalid = ~D[2026-01-01]

    for {model, field} <- [
          {%Fallback{models: []}, :models},
          {%Fallback{models: [invalid, primary]}, :models},
          {%Fallback{models: [primary, invalid]}, :models},
          {%Fallback{models: [primary | :invalid]}, :models},
          {%Fallback{models: [%Fallback{models: [invalid]}]}, :models},
          {%Fallback{models: [primary], retry_statuses: [500 | :invalid]}, :retry_statuses}
        ] do
      agent = ExAgent.new(model: model)

      reason =
        {:model_request_failed,
         %RequestError{provider: :fallback, reason: {:invalid_option, field}}}

      assert {:error, %RunError{reason: ^reason, partial: %{request_count: 0}}} =
               ExAgent.run(agent, "go")

      assert [{:error, %RunError{reason: ^reason, partial: %{request_count: 0}}}] =
               agent |> ExAgent.run_stream("go") |> Enum.to_list()
    end

    assert Agent.get(primary.script, & &1) == [:ok]
    agent = ExAgent.new(model: %Fallback{models: []})

    assert_raise ArgumentError, ~r/^invalid run option :max_concurrent_requests/, fn ->
      ExAgent.run(agent, "go", max_concurrent_requests: 0)
    end
  end

  test "an unusable model returned by a candidate cannot become executable group state" do
    raw = struct(LLMDB.Model, provider: :openai, id: "unresolved")
    params = %ModelRequestParameters{}
    response = Message.new_response([%Message.Part.Text{content: "value"}], finish_reason: :stop)

    for {mode, result, category} <- [
          {:buffered, {:ok, response, raw}, :invalid_model_result},
          {:stream, {:response, response, raw}, :invalid_stream_event}
        ] do
      script = {:raw, if(mode == :stream, do: [result], else: result)}

      assert {:error, %RequestError{provider: :fallback, reason: ^category}} =
               request_error(mode, fallback([Scripted.new("bad-success", [script])]), params)

      assert_received {:attempt, "bad-success", _}

      error = %{status(503) | model: raw, retry_after_ms: 100}
      primary = Scripted.new("bad-state", [error])
      group = fallback([fallback([primary]), Scripted.new("backup", [:ok])])
      assert request_error(mode, group, params) == {:error, %{error | model: nil}}
      assert_received {:attempt, "bad-state", _}
      refute_received {:attempt, _, _}
    end
  end

  test "a replacement that drops tools prevents dispatch to the next leaf" do
    params = %ModelRequestParameters{function_tools: [Tool.new(name: "write")]}

    for mode <- [:buffered, :stream] do
      plain = Scripted.new("plain", [:ok])
      first = Scripted.new("primary", [%{status(503) | model: plain}])
      group = fallback([first, Scripted.new("backup", [:ok])], max_retries: 0)

      assert {:error,
              %RequestError{
                provider: :fallback,
                reason: {:unsupported, :tools},
                model: %{models: [^plain, _]}
              }} = request_error(mode, group, params)

      assert_received {:attempt, "primary", _}
      refute_received {:attempt, _, _}
    end
  end

  test "construction rejects duplicate candidate and retry options" do
    primary = Scripted.new("primary", [])
    backup = Scripted.new("backup", [])

    for {key, left, right} <- [
          {:models, [primary], [backup]},
          {:max_retries, 0, 2},
          {:backoff_ms, 20, 200},
          {:max_backoff_ms, 100, 500},
          {:retry_statuses, [], [503]},
          {:retry_transport, false, true},
          {:fallback_on_quota_denial, false, true}
        ] do
      defaults = Keyword.delete([models: [primary]], key)

      message = "unknown or duplicate Models.Fallback options: #{inspect([key])}"

      assert_raise ArgumentError, message, fn ->
        Fallback.new(defaults ++ [{key, left}, {key, right}])
      end
    end

    opts = [models: [primary, backup], max_retries: 0]

    assert_raise ArgumentError, ~r/:fallback_on_quota_denial/, fn ->
      Fallback.new(opts ++ [fallback_on_quota_denial: :fallback])
    end

    assert_raise ArgumentError, "Models.Fallback options must be a keyword list", fn ->
      Fallback.new(Map.new(opts))
    end

    message =
      "unknown or duplicate Models.Fallback options: [:retry_limit, :models, :max_retries]"

    assert_raise ArgumentError, message, fn ->
      Fallback.new([retry_limit: 0] ++ opts ++ opts)
    end

    refute_received {:attempt, _, _}
  end

  # --- end to end over ReqLLM ---------------------------------------------

  defp spec(id) do
    %{
      provider: :openai,
      id: id,
      extra: %{wire: %{protocol: "openai_chat"}},
      capabilities: %{tools: %{enabled: true}, reasoning: %{enabled: false}}
    }
  end

  defp chat(id, message, finish) do
    %{
      "id" => "reply",
      "model" => id,
      "choices" => [%{"index" => 0, "message" => message, "finish_reason" => finish}]
    }
  end

  # One fixture callback per test owner, routed by the requested model.
  defp transport(replies) do
    owner = self()
    {:ok, queues} = Agent.start_link(fn -> replies end)

    ExAgent.Test.ReqTransport.bind(fn request ->
      body = Jason.decode!(IO.iodata_to_binary(request.body))
      id = body["model"]
      send(owner, {:http, id, body})
      send(owner, {:receive_timeout, id, request.options.receive_timeout})

      item =
        Agent.get_and_update(queues, fn queues ->
          [item | rest] = Map.fetch!(queues, id)
          {item, Map.put(queues, id, rest)}
        end)

      case item do
        {:transport, reason} ->
          {request, %Req.TransportError{reason: reason}}

        {status, reply} ->
          {request,
           Req.Response.new(
             status: status,
             headers: [{"content-type", "application/json"}],
             body: Jason.encode!(reply)
           )}
      end
    end)
  end

  defp adapter(id, transport, opts) do
    ReqLLM.new(
      Keyword.merge(
        [
          model: spec(id),
          profile: :chat_tools_v1,
          api_key: "synthetic",
          base_url: "https://fixture.invalid/v1",
          http_options: [adapter: transport]
        ],
        opts
      )
    )
  end

  defp lookup do
    Tool.new(
      name: "lookup",
      parameters_json_schema: %{
        "type" => "object",
        "properties" => %{"q" => %{"type" => "string"}},
        "required" => ["q"],
        "additionalProperties" => false
      },
      call: fn _ctx, %{"q" => q} -> "result for #{q}" end
    )
  end

  test "nested fallback inherits each selected candidate's own receive timeout" do
    transport =
      transport(%{
        "primary" => [{503, %{"error" => "busy"}}],
        "backup" => [{200, chat("backup", %{"role" => "assistant", "content" => "done"}, "stop")}]
      })

    primary =
      adapter("primary", transport, http_options: [adapter: transport, receive_timeout: 113])

    backup =
      adapter("backup", transport, http_options: [adapter: transport, receive_timeout: 227])

    inner = fallback([primary, backup], max_retries: 0)
    agent = ExAgent.new(model: fallback([inner], max_retries: 0))

    assert {:ok, %{output: "done"}} =
             ExAgent.run(agent, "hi", deadline: System.monotonic_time(:millisecond) + 30_000)

    assert_received {:receive_timeout, "primary", 113}
    assert_received {:receive_timeout, "backup", 227}
  end

  defp call_reply(id) do
    chat(
      id,
      %{
        "role" => "assistant",
        "content" => "checking",
        "tool_calls" => [
          %{
            "id" => "call-1",
            "type" => "function",
            "function" => %{
              "name" => "lookup",
              "arguments" => Jason.encode!(%{"arguments" => %{"q" => "x"}})
            }
          }
        ]
      },
      "tool_calls"
    )
  end

  defp run_switch(opts) do
    transport =
      transport(%{
        "model-a" => [{200, call_reply("model-a")}, {503, %{"error" => "busy"}}],
        "model-b" => [
          {200, chat("model-b", %{"role" => "assistant", "content" => "done"}, "stop")}
        ]
      })

    primary = adapter("model-a", transport, opts)
    backup = adapter("model-b", transport, opts)

    agent =
      ExAgent.new(
        model: fallback([primary, backup], max_retries: 0),
        tools: [lookup()]
      )

    ExAgent.run(agent, "go")
  end

  test "a portable history lets the backup continue the primary's conversation" do
    assert {:ok, %{output: "done", request_count: 2} = result} =
             run_switch(foreign_history: :portable)

    assert_receive {:http, "model-a", _}
    assert_receive {:http, "model-a", _}
    assert_receive {:http, "model-b", body}

    assert [_, _, %{"role" => "assistant", "content" => "checking", "tool_calls" => [call]}, tool] =
             body["messages"]

    assert call["function"]["name"] == "lookup"
    assert tool["role"] == "tool" and tool["tool_call_id"] == "call-1"
    responses = Enum.filter(result.messages, &is_struct(&1, Message.Response))
    assert Enum.map(responses, & &1.model_name) == ["model-a", "model-b"]
    assert Message.from_json(Message.to_json(result.messages)) == {:ok, result.messages}
  end

  test "ReqLLM connection failures are marked as transport errors and retried only on opt-in" do
    done = {200, chat("model-b", %{"role" => "assistant", "content" => "done"}, "stop")}
    transport = transport(%{"model-a" => [{:transport, :econnrefused}], "model-b" => [done]})
    models = [adapter("model-a", transport, []), adapter("model-b", transport, [])]

    assert {:ok, %{output: "done"}} =
             ExAgent.run(
               ExAgent.new(model: fallback(models, retry_transport: true, max_retries: 0)),
               "go"
             )

    transport = transport(%{"model-a" => [{:transport, :econnrefused}], "model-b" => [done]})
    models = [adapter("model-a", transport, []), adapter("model-b", transport, [])]

    assert {:error, %ExAgent.RunError{reason: {:model_request_failed, error}}} =
             ExAgent.run(ExAgent.new(model: fallback(models)), "go")

    assert %RequestError{status: nil, reason: :model_request_failed, transport: :econnrefused} =
             error
  end

  # Exercise both stock buffered and SSE adapters against the same local HTTP
  # fixture. The history comes from an actual adapter response and a JSON
  # round-trip, not a manually incomplete continuation descriptor.
  for stream? <- [false, true] do
    test "persisted backup history continues with a compatible model (stream=#{stream?})" do
      server =
        start_supervised!({ExAgent.Test.MCPHTTPServer, owner: self(), handler: &history_reply/1})

      opts = [base_url: ExAgent.Test.MCPHTTPServer.url(server), http_options: []]
      primary_id = "resume-history-primary"
      backup_id = "resume-history-backup"
      primary = adapter(primary_id, nil, opts)
      backup = adapter(backup_id, nil, opts)
      params = %ModelRequestParameters{}
      initial = [Message.new_request([%Message.Part.User{content: "go"}])]
      assert {:ok, response, _} = Model.request(backup, initial, nil, params)
      assert {:ok, history} = Message.from_json(Message.to_json(initial ++ [response]))

      assert {:error, %RequestError{reason: {:continuation_mismatch, :target}}} =
               Model.validate_resume(primary, history, nil, params)

      assert :ok = Model.validate_resume(backup, history, nil, params)
      model = fallback([primary, backup])
      assert :ok = Model.validate_resume(model, history, nil, params)
      ref = :telemetry_test.attach_event_handlers(self(), [[:exagent, :model, :retry]])

      assert {:ok, %{output: "continued", request_count: 1, model: final_model}} =
               ExAgent.run(ExAgent.new(model: model), "continue",
                 message_history: history,
                 stream_text: unquote(stream?)
               )

      assert final_model.models == [primary, backup]
      requests = ExAgent.Test.MCPHTTPServer.journal(server)
      assert Enum.map(requests, & &1.json["model"]) == [backup_id, backup_id]
      assert List.last(requests).json["stream"] == true == unquote(stream?)

      for model_id <- [primary_id, backup_id] do
        refute_received {[:exagent, :model, :retry], ^ref, _, %{model: ^model_id}}
      end

      rejected = fallback([primary, primary])

      assert {:error, %RequestError{reason: {:continuation_mismatch, :target}}} =
               Model.validate_resume(rejected, history, nil, params)

      assert {:error, %RequestError{reason: {:continuation_mismatch, :target}}} =
               Model.request(rejected, history, nil, params)

      assert [{:error, %RequestError{reason: {:continuation_mismatch, :target}}}] =
               rejected |> Model.request_stream(history, nil, params) |> Enum.to_list()

      assert ExAgent.Test.MCPHTTPServer.journal(server) == requests
    end
  end

  test "incomplete continuation history remains invalid without IO" do
    transport = transport(%{})
    primary = adapter("model-a", transport, [])
    backup = adapter("model-b", transport, [])

    history = [
      %{
        Message.new_response([%Message.Part.Text{content: "hi"}])
        | model_name: "model-b",
          continuation: %{
            "provider" => "openai",
            "model" => "model-b",
            "endpoint" => "https://fixture.invalid/v1"
          }
      }
    ]

    params = %ModelRequestParameters{}
    model = fallback([primary, backup])

    assert {:error, %RequestError{reason: :invalid_message_or_options}} =
             Model.validate_resume(model, history, nil, params)

    assert {:error, %RequestError{reason: :invalid_message_or_options}} =
             Model.request(model, history, nil, params)

    refute_receive {:http, _, _}, 0
  end

  test "invalid candidate configuration is terminal instead of being skipped" do
    transport = transport(%{})
    # new/1 rejects this value; an updated struct still reaches the pre-IO guard.
    invalid = %{adapter("model-a", transport, []) | total_timeout: 0}
    backup = adapter("model-b", transport, [])
    model = fallback([invalid, backup])
    params = %ModelRequestParameters{}

    assert {:error, %RequestError{reason: {:invalid_option, :total_timeout}}} =
             Model.request(model, [], nil, params)

    assert [{:error, %RequestError{reason: {:invalid_option, :total_timeout}}}] =
             model |> Model.request_stream([], nil, params) |> Enum.to_list()

    refute_receive {:http, _, _}, 0
  end

  test "without portable history the primary's 503 is returned and the backup sends no request" do
    assert {:error, %RunError{reason: {:model_request_failed, %RequestError{status: 503}}}} =
             run_switch([])

    assert_receive {:http, "model-a", _}
    assert_receive {:http, "model-a", _}
    refute_receive {:http, "model-b", _}, 50
  end

  defp history_reply(%{json: %{"model" => id} = request}) do
    if request["stream"] do
      frame = fn delta, finish ->
        "data: " <>
          Jason.encode!(%{
            "id" => "reply",
            "model" => id,
            "choices" => [%{"index" => 0, "delta" => delta, "finish_reason" => finish}]
          }) <> "\n\n"
      end

      bytes =
        frame.(%{"role" => "assistant", "content" => "continued"}, nil) <>
          frame.(%{}, "stop") <> "data: [DONE]\n\n"

      {200, [{"content-type", "text/event-stream"}], bytes}
    else
      response = chat(id, %{"role" => "assistant", "content" => "continued"}, "stop")
      {200, [{"content-type", "application/json"}], Jason.encode!(response)}
    end
  end
end
