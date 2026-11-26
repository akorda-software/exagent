defmodule ExAgent.EventStreamContractTest do
  # K5: typed run stream (cut 5), Event v2 and backlog (cut 6), telemetry without
  # content (cut 7) and one persistence shape (cut 9).
  use ExUnit.Case, async: true
  import ExAgent.TestSupport.Read, only: [read_ok!: 1]

  alias ExAgent.{Event, PubSub, Server, Tool}
  alias ExAgent.Message.{Part, Response, Usage}
  alias ExAgent.Models.Test, as: TestModel
  alias ExAgent.Tool.Identity

  defmodule FailingModel do
    @behaviour ExAgent.Model
    defstruct []
    def model_name(_), do: "failing"
    def system(_), do: "test"
    def request(_, _, _, _), do: {:error, :boom}
    def request_stream(_, _, _, _), do: [{:error, :boom}]
  end

  defmodule PreviewSource do
    @behaviour ExAgent.Model
    defstruct [:owner, :final]
    def model_name(_), do: "tool-preview"
    def system(_), do: "test"
    def profile(_), do: %ExAgent.ModelProfile{supports_tools: true}
    def request(_, _, _, _), do: {:error, :stream_only}

    def request_stream(model, _, _, params) do
      send(model.owner, {:opt_in, params.tool_call_deltas})

      [
        {:tool_call_delta, %{index: 0, name: "declared_preview", fragment: ""}},
        {:tool_call_delta, %{index: 0, name: nil, fragment: ~s({"text":"Ho)}},
        {:tool_call_delta, %{index: 1, name: "untrusted-preview-name", fragment: "{}"}},
        {:tool_call_delta, %{index: 0, name: nil, fragment: :malformed}},
        {:response, model.final, %TestModel{}}
      ]
    end
  end

  defmodule Answer do
    use Ecto.Schema
    @primary_key false
    embedded_schema do
      field(:value, :integer)
    end

    def changeset(struct, params),
      do:
        struct
        |> Ecto.Changeset.cast(params, [:value])
        |> Ecto.Changeset.validate_required([:value])
  end

  defmodule Unchanged do
    @behaviour ExAgent.Compaction
    def compact(messages, _opts, _context), do: {:ok, messages}
  end

  defp call(name, id, args \\ %{}),
    do: %Part.ToolCall{tool_name: name, args: args, tool_call_id: id}

  defp tool(name, owner) do
    Tool.new(
      name: name,
      takes_ctx: false,
      parameters_json_schema: %{"type" => "object"},
      call: fn args ->
        send(owner, {:tool_ran, name, self()})
        {:ok, %{"echo" => args}}
      end
    )
  end

  defp shape({:run_step_finished, %{step: step, outcome: outcome}}),
    do: {:run_step_finished, step, outcome}

  defp shape({:run_step_started, %{step: step}}), do: {:run_step_started, step}
  defp shape({:text_delta, %{text: text}}), do: {:text_delta, text}
  defp shape({:model_response, %{step: step}}), do: {:model_response, step}
  defp shape({:tool_call_started, %{call: call}}), do: {:tool_call_started, call.tool_call_id}

  defp shape({:tool_call_finished, %{return: part}}),
    do: {:tool_call_finished, part.tool_call_id, part.status}

  defp shape({:result, result}), do: {:result, result.status}
  defp shape({:error, error}), do: {:error, error.reason}
  defp shape({type, _}), do: type

  describe "cut 5: typed run stream" do
    test "a tool step and a final step yield the exact element sequence" do
      owner = self()

      agent =
        ExAgent.new(
          model: %TestModel{
            script: [{:tool_calls, [call("echo", "c1", %{"x" => 1})]}, "all done"]
          },
          tools: [tool("echo", owner)]
        )

      elements = agent |> ExAgent.run_stream("hi") |> Enum.to_list()

      assert Enum.map(elements, &shape/1) == [
               :run_started,
               {:run_step_started, 1},
               {:model_response, 1},
               {:tool_call_started, "c1"},
               {:tool_call_finished, "c1", :succeeded},
               {:run_step_finished, 1, :continued},
               {:run_step_started, 2},
               {:text_delta, "all "},
               {:text_delta, "done"},
               {:model_response, 2},
               {:run_step_finished, 2, :succeeded},
               {:result, :succeeded}
             ]

      [{:run_started, started} | _] = elements
      {:result, result} = List.last(elements)

      assert started == %{
               run_id: result.run_id,
               root_run_id: result.run_id,
               parent_run_id: nil,
               attempt_id: nil
             }

      assert {:tool_call_started, %{step: 1, call: %Part.ToolCall{args: %{"x" => 1}}}} =
               Enum.find(elements, &match?({:tool_call_started, _}, &1))

      assert {:tool_call_finished,
              %{return: %Part.ToolReturn{content: %{"echo" => %{"x" => 1}}}, duration_ms: ms}} =
               Enum.find(elements, &match?({:tool_call_finished, _}, &1))

      assert is_integer(ms)

      assert {:model_response, %{response: %Response{parts: [%Part.Text{content: "all done"}]}}} =
               Enum.at(elements, 9)
    end

    test "a failed step finishes with :failed before the error terminal, exactly once" do
      agent = ExAgent.new(model: %FailingModel{})

      assert [
               :run_started,
               {:run_step_started, 1},
               {:run_step_finished, 1, :failed},
               {:error, {:model_request_failed, %ExAgent.RequestError{reason: :boom}}}
             ] = agent |> ExAgent.run_stream("hi") |> Enum.to_list() |> Enum.map(&shape/1)

      # A failure after a step already continued closes no step a second time.
      limited =
        ExAgent.new(
          model: %TestModel{script: [{:tool_calls, [call("echo", "c1")]}]},
          tools: [tool("echo", self())],
          max_steps: 1
        )

      shapes = limited |> ExAgent.run_stream("hi") |> Enum.to_list() |> Enum.map(&shape/1)

      assert Enum.take(shapes, -2) == [
               {:run_step_finished, 1, :continued},
               {:error, {:max_steps_exceeded, 1}}
             ]
    end

    test "without demand the run and its tool tasks block after one delivery" do
      owner = self()

      model = %TestModel{
        script: [
          fn _, _ ->
            send(owner, :model_called)
            {:tool_calls, [call("a", "ca"), call("b", "cb")]}
          end,
          "done"
        ]
      }

      agent = ExAgent.new(model: model, tools: [tool("a", owner), tool("b", owner)])
      {element, cont} = pull(ExAgent.run_stream(agent, "hi"))
      assert {:run_started, _} = element
      {element, cont} = pull(cont)
      assert {:run_step_started, _} = element
      refute_receive :model_called, 100

      {{:model_response, _}, cont} = pull(cont)
      assert_received :model_called
      {{:tool_call_started, %{call: first}}, cont} = pull(cont)

      # One tool task delivered its element and waits; the other cannot deliver.
      refute_receive {:tool_ran, _, _}, 100

      {{:tool_call_started, %{call: second}}, cont} = pull(cont)
      assert first.tool_call_id != second.tool_call_id
      assert_receive {:tool_ran, ran, task}, 1_000
      assert ran == first.tool_name
      refute_receive {:tool_ran, _, _}, 100

      # Halting releases the task still waiting at its delivery without its effect.
      monitor = Process.monitor(task)
      assert {:halted, nil} = cont.({:halt, nil})
      refute_receive {:tool_ran, _, _}, 200
      assert_receive {:DOWN, ^monitor, :process, ^task, _}, 1_000
    end

    test "tool-argument previews are opt-in stream elements" do
      final = %Response{
        finish_reason: :stop,
        parts: [%Part.Text{content: "Hola"}],
        usage: %Usage{input_tokens: 1, output_tokens: 1}
      }

      agent =
        ExAgent.new(
          model: %PreviewSource{owner: self(), final: final},
          tools: [tool("declared_preview", self())]
        )

      elements = agent |> ExAgent.run_stream("go", tool_call_deltas: true) |> Enum.to_list()
      assert_receive {:opt_in, true}

      assert [
               %{step: 1, index: 0, tool: "declared_preview", fragment: ""},
               %{tool: nil, fragment: ~s({"text":"Ho)},
               %{index: 1, tool: "unknown_tool", fragment: "{}"}
             ] = for({:tool_call_delta, data} <- elements, do: data)

      elements = agent |> ExAgent.run_stream("go") |> Enum.to_list()
      assert_receive {:opt_in, false}
      refute Enum.any?(elements, &match?({:tool_call_delta, _}, &1))
    end
  end

  defp pull(enumerable) when is_function(enumerable, 1), do: suspended(enumerable.({:cont, nil}))

  defp pull(enumerable),
    do: suspended(Enumerable.reduce(enumerable, {:cont, nil}, fn x, _ -> {:suspend, x} end))

  defp suspended({:suspended, element, cont}), do: {element, cont}

  describe "cut 6: Event v2 and backlog" do
    setup do
      agent =
        ExAgent.new(
          model: %TestModel{script: [{:tool_calls, [call("echo", "c1")]}, "done"]},
          tools: [tool("echo", self())]
        )

      %{agent: agent}
    end

    defp start_server(agent, opts \\ []) do
      server = start_supervised!({Server, [agent: agent, pubsub: :local] ++ opts}, id: make_ref())
      {:ok, health} = Server.health(server)
      topic = Event.agent_topic(health.agent_id, health.namespace)
      :ok = PubSub.subscribe({ExAgent.PubSub.Local, []}, topic)
      server
    end

    defp live_events(acc \\ []) do
      receive do
        {:exagent_event, %Event{type: type} = event} when type in [:run_finished, :run_failed] ->
          Enum.reverse([event | acc])

        {:exagent_event, event} ->
          live_events([event | acc])
      after
        2_000 -> flunk("no terminal event")
      end
    end

    test "events_since replays k+1..n without gaps and expires other emitters", %{agent: agent} do
      server = start_server(agent)
      assert {:ok, %{output: "done"}} = Server.chat(server, "secret prompt", stream_text: true)
      live = live_events()

      assert Enum.map(live, & &1.seq) == Enum.to_list(1..length(live))
      assert {:ok, %{items: ^live, cursor: current}} = Server.events_since(server, nil)
      assert current == Event.cursor(List.last(live))

      for k <- 0..length(live) do
        cursor = read_ok!(Server.health(server)).emitter_id <> ":" <> Integer.to_string(k)
        assert {:ok, %{items: replay, cursor: ^current}} = Server.events_since(server, cursor)
        assert replay == Enum.drop(live, k)
        assert Enum.all?(replay, &Event.after?(&1, cursor))
        refute Enum.any?(Enum.take(live, k), &Event.after?(&1, cursor))
      end

      for stale <- ["emitter_restarted:1", read_ok!(Server.health(server)).emitter_id <> ":999"] do
        assert {:error, {:cursor_expired, ^current}} = Server.events_since(server, stale)
      end

      assert_raise ArgumentError, fn -> Server.events_since(server, "no-seq") end

      # The envelope is version 2 with the run's lineage.
      [started | _] = for %{source: :run} = e <- live, do: e
      assert %Event{version: 2, type: :run_started, run_id: run_id} = started
      assert started.root_run_id == run_id and started.parent_run_id == nil
      assert started.payload.prompt == "secret prompt"
      assert %{"version" => 2, "root_run_id" => ^run_id} = Jason.decode!(Jason.encode!(started))

      finished = List.last(live)
      assert finished.type == :run_finished and finished.run_id == run_id
      refute Map.has_key?(finished.payload, :messages) or Map.has_key?(finished.payload, :steps)
      assert [_ | _] = finished.payload.new_messages
      assert %{mode: :disabled} = finished.payload.persistence

      types = Enum.map(live, & &1.type)

      assert types -- [:text_delta] == [
               :run_started,
               :run_step_started,
               :model_response,
               :tool_call_started,
               :tool_call_finished,
               :run_step_finished,
               :run_step_started,
               :model_response,
               :run_step_finished,
               :run_finished
             ]
    end

    test "the bounded buffer expires cursors older than it", %{agent: agent} do
      server = start_server(agent, event_buffer: [max_events: 3])
      assert {:ok, _} = Server.chat(server, "go")
      live = live_events()
      n = length(live)
      assert {:ok, %{items: last_three, cursor: current}} = Server.events_since(server, nil)
      assert last_three == Enum.drop(live, n - 3)

      assert {:ok, %{items: ^last_three, cursor: ^current}} =
               Server.events_since(server, Event.cursor(Enum.at(live, n - 4)))

      assert {:error, {:cursor_expired, ^current}} =
               Server.events_since(server, Event.cursor(Enum.at(live, n - 5)))

      disabled = start_server(agent, event_buffer: false)
      assert {:ok, _} = Server.chat(disabled, "go")
      live = live_events()
      assert {:ok, %{items: [], cursor: current}} = Server.events_since(disabled, nil)
      assert {:ok, %{items: [], cursor: ^current}} = Server.events_since(disabled, current)

      assert {:error, {:cursor_expired, ^current}} =
               Server.events_since(disabled, Event.cursor(hd(live)))

      for invalid <- [[max_events: 0], [max_bytes: :all], [other: 1], :none] do
        assert_raise ArgumentError, ~r/:event_buffer/, fn ->
          Server.start_link(agent: agent, event_buffer: invalid)
        end
      end
    end

    @canary "CANARY-7f3a"

    test "review events expose identifiers and exclude decision and deferral content" do
      item = %{
        kind: :deferred,
        id: "d",
        run_id: "r",
        call_ref: Identity.call_ref("r", "q", "c"),
        tool: "tool"
      }

      private = %{args: @canary, message: @canary, meta: @canary, result: @canary}
      rule = "rule-2-" <> String.duplicate("a", 64)
      approval = %{item | kind: :approval, id: "a"} |> Map.put(:permission_rule, rule)

      for {type, data, expected} <- [
            {:approval_requested, %{pending: [Map.merge(item, private)]}, %{pending: [item]}},
            {:approval_requested, %{pending: [Map.merge(approval, private)]},
             %{pending: [approval]}},
            {:approval_decided, %{action: :edit, approval_id: "a"},
             %{action: :edit, approval_id: "a"}},
            {:deferred_result_supplied, %{deferral_id: "d", status: :succeeded},
             %{deferral_id: "d", status: :succeeded}}
          ] do
        data = Map.merge(data, private)
        expected = Map.put(expected, :continuation, nil)
        assert Event.payload(type, data) == expected

        assert Event.strip_content(Event.new(type: type, seq: 1, payload: data)).payload ==
                 expected
      end
    end

    test "strip_content clears every content field of the catalog and keeps the rest" do
      reference = Identity.call_ref("r", "q", "c")
      part = %Part.ToolReturn{tool_name: "t", tool_call_id: "c", content: @canary}
      tool_call = %Part.ToolCall{tool_name: "t", tool_call_id: "c", args: %{"q" => @canary}}

      response = %Response{
        parts: [%Part.Text{content: @canary}],
        usage: %Usage{input_tokens: 1, output_tokens: 1}
      }

      result = %{
        output: @canary,
        new_messages: [response],
        pending_response: response,
        run_id: "r"
      }

      catalog = [
        {:run_started,
         Event.payload(:run_started, %{
           run_id: "r",
           root_run_id: "r",
           parent_run_id: nil,
           attempt_id: nil,
           prompt: @canary
         })},
        {:run_step_started, Event.payload(:run_step_started, %{step: 1})},
        {:text_delta, Event.payload(:text_delta, %{step: 1, text: @canary})},
        {:thinking_delta, Event.payload(:thinking_delta, %{step: 1, text: @canary})},
        {:tool_call_delta,
         Event.payload(:tool_call_delta, %{step: 1, index: 0, tool: "t", fragment: @canary})},
        {:model_response, Event.payload(:model_response, %{step: 1, response: response})},
        {:tool_call_started,
         Event.payload(:tool_call_started, %{
           step: 1,
           call: tool_call,
           tool: "t",
           call_ref: reference
         })},
        {:tool_call_finished,
         Event.payload(:tool_call_finished, %{
           step: 1,
           return: part,
           tool: "t",
           call_ref: reference,
           duration_ms: 2,
           duration_measured: true
         })},
        {:tool_data,
         Event.payload(:tool_data, %{
           step: 1,
           call_ref: reference,
           tool: "t",
           part_id: "p",
           name: "progress",
           data: %{"note" => @canary},
           transient: false
         })},
        {:approval_requested, Event.payload(:approval_requested, %{continuation: nil})},
        {:run_step_finished, Event.payload(:run_step_finished, %{step: 1, outcome: :continued})},
        {:run_finished, Event.result_payload(result)},
        {:run_paused, Event.result_payload(result)},
        {:run_failed, Event.error_payload(%ExAgent.RunError{reason: :boom, partial: result})},
        {:server_request_cancelled,
         Event.error_payload(%ExAgent.CheckpointError{
           operation: :abort,
           reason: :boom,
           revision: 1,
           result: {:ok, result}
         })},
        {:server_request_queued, %{position: :back}},
        {:shared_state_updated, %{participant_id: "p"}},
        {:future_type, %{anything: @canary}}
      ]

      for {type, payload} <- catalog do
        event = Event.new(type: type, seq: 1, emitter_id: "e", payload: payload)
        assert Jason.encode!(event) =~ @canary or not (inspect(payload) =~ @canary)
        stripped = Event.strip_content(event)
        refute Jason.encode!(stripped) =~ @canary, "#{type} leaks content"
        refute inspect(stripped) =~ @canary

        unless type == :future_type do
          # Only content fields change.
          assert Map.keys(stripped.payload) == Map.keys(payload)
          assert %{stripped | payload: nil} == %{event | payload: nil}
        end
      end

      assert Event.strip_content(Event.new(type: :future_type, seq: 1, payload: %{a: 1})).payload ==
               %{}

      # The UI projection keeps application strings in `reason`; outside the
      # boundary every error reason, nested or in persistence, is its diagnostic.
      persistence =
        ExAgent.ServerPersistence.atomic(1, %ExAgent.CheckpointError{
          operation: :agent,
          reason: {:store_failed, @canary},
          revision: 1,
          result: :applied
        })

      failed =
        %ExAgent.RunError{reason: {:output_validation_failed, @canary}, partial: result}
        |> Event.error_payload()
        |> Map.put(:persistence, persistence)

      cancelled =
        Event.error_payload(%ExAgent.CheckpointError{
          operation: :abort,
          reason: @canary,
          revision: 1,
          result: {:error, %ExAgent.RunError{reason: {:boom, @canary}, partial: result}}
        })

      for {type, payload} <- [
            run_failed: failed,
            server_request_cancelled: cancelled,
            run_finished: Map.put(Event.result_payload(result), :persistence, persistence),
            session_paused: %{persistence: persistence}
          ] do
        assert inspect(payload) =~ @canary
        stripped = Event.strip_content(Event.new(type: type, seq: 1, payload: payload)).payload
        refute inspect(stripped) =~ @canary, "#{type} leaks a reason"
        assert Map.keys(stripped) == Map.keys(payload)
      end

      stripped = Event.strip_content(Event.new(type: :run_failed, seq: 1, payload: failed))
      assert stripped.payload.reason == %{type: "output_validation_failed"}
      assert stripped.payload.persistence.error.reason == %{type: "store_failed"}

      stripped =
        Event.strip_content(
          Event.new(type: :server_request_cancelled, seq: 1, payload: cancelled)
        )

      assert stripped.payload.reason == %{type: "operation_failed"}
      assert stripped.payload.result.error.reason == %{type: "boom"}

      assert %{step: 1, tool: "t", call_ref: ^reference, status: :succeeded, content: nil} =
               Event.strip_content(
                 Event.new(
                   type: :tool_call_finished,
                   seq: 1,
                   payload: Enum.at(catalog, 7) |> elem(1)
                 )
               ).payload
    end
  end

  describe "cut 7: telemetry without content" do
    @events [
      [:exagent, :run, :start],
      [:exagent, :run, :stop],
      [:exagent, :run, :exception],
      [:exagent, :tool, :stop],
      [:exagent, :model, :request, :start],
      [:exagent, :model, :request, :stop],
      [:exagent, :model, :request, :exception],
      [:exagent, :model, :retry],
      [:exagent, :compaction, :stop]
    ]

    defp observe(name) do
      owner = self()
      handler = "k5-#{name}-#{System.unique_integer([:positive])}"

      :telemetry.attach_many(
        handler,
        @events,
        fn event, measurements, metadata, _ ->
          if metadata[:agent] == name,
            do: send(owner, {:telemetry, event, measurements, metadata})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)
    end

    defp received(acc \\ []) do
      receive do
        {:telemetry, event, measurements, metadata} ->
          received([{event, measurements, metadata} | acc])
      after
        0 -> Enum.reverse(acc)
      end
    end

    test "no metadata or measurement carries the prompt; output retries count requests" do
      name = "k5-canary-agent"
      observe(name)
      canary = "PROMPT-CANARY-91c2"

      agent =
        ExAgent.new(
          name: name,
          model: %TestModel{
            usage: %ExAgent.Message.Usage{input_tokens: 1, output_tokens: 1},
            script: [
              {:tool_calls, [call("echo", "c1", %{"q" => canary})]},
              {:tool_calls, [call("final_result", "o1", %{"value" => "not an integer"})]},
              {:tool_calls, [call("final_result", "o2", %{"value" => 7})]}
            ]
          },
          tools: [tool("echo", self())],
          output: Answer,
          capabilities: [ExAgent.Compaction.capability(Unchanged)]
        )

      assert {:ok, %{output: %Answer{value: 7}} = result} =
               ExAgent.run(agent, canary, stream_text: true)

      observed = received()
      refute inspect(observed) =~ canary
      stops = for {[:exagent, :model, :request, :stop], m, md} <- observed, do: {m, md}
      starts = for {[:exagent, :model, :request, :start], _, md} <- observed, do: md
      assert length(stops) == result.request_count and result.request_count == 3
      assert length(starts) == 3

      assert Enum.map(starts, & &1.telemetry_span_context) ==
               Enum.map(stops, fn {_, md} -> md.telemetry_span_context end)

      for {{measurements, metadata}, step} <- Enum.zip(stops, 1..3) do
        assert %{run_id: run_id, root_run_id: run_id, step: ^step, stream: true} = metadata
        assert run_id == result.run_id
        assert %{model: "test", provider: "test", usage_status: :complete} = metadata
        # The scripted model reports no finish reason; the key is still present.
        assert Map.has_key?(metadata, :finish_reason)
        assert %{duration: _, input_tokens: 1, output_tokens: 1} = measurements
        refute Map.has_key?(measurements, :cache_read_tokens)
        refute Map.has_key?(measurements, :reasoning_tokens)
      end

      [{_, _, run_start}] = for {[:exagent, :run, :start], _, _} = e <- observed, do: e

      assert %{run_id: run_id, root_run_id: run_id, parent_run_id: nil, attempt_id: nil} =
               run_start

      refute Map.has_key?(run_start, :prompt)

      assert [%{run_id: ^run_id, call_ref: reference, tool_name: "echo"}] =
               for({[:exagent, :tool, :stop], _, md} <- observed, do: md)

      assert reference == Identity.call_ref(run_id, hd(starts).model_request_id, "c1")

      assert [%{agent: ^name, run_id: ^run_id} | _] =
               for({[:exagent, :compaction, :stop], _, md} <- observed, do: md)
    end

    test "a reused provider ID has one reference per model request across all tool events" do
      name = "request-scoped-tool-observations"
      observe(name)
      provider_id = "reused-private-provider-id"
      batch = {:tool_calls, [call("progress", provider_id)]}

      progress =
        Tool.new(
          name: "progress",
          call: fn ctx, _ ->
            :ok = ExAgent.RunContext.emit(ctx, "progress", %{"done" => true})
            "ok"
          end
        )

      agent =
        ExAgent.new(
          name: name,
          model: %TestModel{script: [batch, batch, "done"]},
          tools: [progress]
        )

      pid = start_supervised!({Server, agent: agent})

      assert {:ok, %{run_id: run_id, new_messages: messages}} =
               Server.chat(pid, "go", stream_text: true)

      observed = received()

      [first, second, _last] =
        for {[:exagent, :model, :request, :start], _, %{model_request_id: id}} <- observed, do: id

      references = Enum.map([first, second], &Identity.call_ref(run_id, &1, provider_id))
      assert [left, right] = references
      refute left == right

      assert ^references =
               for({[:exagent, :tool, :stop], _, %{call_ref: ref}} <- observed, do: ref)

      assert {:ok, %{items: raw}} = Server.events_since(pid, nil)
      assert {:ok, %{events: %{items: exported}}} = ExAgent.Runtime.info(pid, events: 40)

      for events <- [raw, exported],
          type <- [:tool_call_started, :tool_data, :tool_call_finished] do
        assert ^references =
                 for(%Event{type: ^type, payload: %{call_ref: ref}} <- events, do: ref)
      end

      assert [^provider_id, ^provider_id] =
               for(%Part.ToolReturn{tool_call_id: id} <- ExAgent.Message.parts(messages), do: id)

      refute Jason.encode!(exported) =~ provider_id
    end

    test "completion events, Runtime and telemetry report undeclared tools with a fixed marker" do
      agent_name = "untrusted-tool-observation"
      observe(agent_name)
      private_name = "model-controlled-tool-name"
      private_id = "model-controlled-call-id"

      model = %TestModel{
        script: [{:tool_calls, [call(private_name, private_id), call("echo", "known")]}, "done"]
      }

      agent = ExAgent.new(name: agent_name, model: model, tools: [tool("echo", self())])
      pid = start_supervised!({Server, agent: agent})
      assert {:ok, %{run_id: run_id}} = Server.chat(pid, "go")

      assert {:ok, %{items: raw}} = Server.events_since(pid, nil)
      assert {:ok, %{events: %{items: exported}}} = ExAgent.Runtime.info(pid, events: 40)
      observed = received()

      [request, _] =
        for {[:exagent, :model, :request, :start], _, %{model_request_id: id}} <- observed, do: id

      for events <- [raw, exported] do
        finished = for %Event{type: :tool_call_finished, payload: payload} <- events, do: payload

        assert [%{tool: "unknown_tool", call_ref: unknown}, %{tool: "echo", call_ref: known}] =
                 Enum.sort_by(finished, &(&1.tool == "echo"))

        assert unknown == Identity.call_ref(run_id, request, private_id)
        assert known == Identity.call_ref(run_id, request, "known")
        refute Enum.any?(finished, &Map.has_key?(&1, :tool_name))
        refute Enum.any?(finished, &Map.has_key?(&1, :tool_call_id))
      end

      refute Jason.encode!(exported) =~ private_name
      refute Jason.encode!(exported) =~ private_id
      stops = for {[:exagent, :tool, :stop], _, metadata} <- observed, do: metadata
      assert Enum.any?(stops, &match?(%{tool_name: "unknown_tool", call_ref: _}, &1))
      refute inspect(stops) =~ private_name
      refute inspect(stops) =~ private_id
    end

    test "a run exception carries the bounded diagnostic, never the model output" do
      name = "k5-validator-agent"
      observe(name)
      canary = "MODEL-OUTPUT-CANARY-5d1e"

      # A validator that raises on the output, and one returning the output
      # instead of :ok: both causes embed the model's text.
      for validator <- [
            fn output, _ -> {:ok, _} = Jason.decode(output) end,
            fn output, _ -> output end
          ] do
        agent =
          ExAgent.new(
            name: name,
            model: %TestModel{script: ["not json " <> canary]},
            output_validators: [validator]
          )

        assert {:error, %ExAgent.RunError{reason: reason}} = ExAgent.run(agent, "go")
        assert inspect(reason) =~ canary

        [{_, _, metadata}] = for {[:exagent, :run, :exception], _, _} = e <- received(), do: e
        refute inspect(metadata) =~ canary
        assert metadata.reason == ExAgent.ErrorProjection.diagnostic(reason)
      end
    end

    test "a failed request reports an exception and unreported usage is absent" do
      name = "k5-failure-agent"
      observe(name)
      agent = ExAgent.new(name: name, model: %FailingModel{})
      assert {:error, _} = ExAgent.run(agent, "go")

      assert [
               {[:exagent, :run, :start], _, _},
               {[:exagent, :model, :request, :start], _, %{telemetry_span_context: span}},
               {[:exagent, :model, :request, :exception], %{duration: _} = measurements,
                %{telemetry_span_context: span, reason: %{type: "request_error"}}},
               {[:exagent, :run, :exception], _, _}
             ] = received()

      assert Map.keys(measurements) == [:duration]

      reported = %Usage{input_tokens: 12, output_tokens: nil}
      assert Usage.available_measurements(reported) == %{input_tokens: 12}

      assert Usage.available_measurements(%Usage{
               input_tokens: 3,
               output_tokens: 4,
               details: %{"cached_tokens" => 2, "reasoning_tokens" => 0}
             }) == %{input_tokens: 3, output_tokens: 4, cache_read_tokens: 2, reasoning_tokens: 0}
    end
  end

  describe "cut 9: one persistence shape" do
    test "ETS projects the accepted output branch into its terminal event" do
      name = ExAgent.EventStreamContractTest.OutputStore
      start_supervised!({ExAgent.Store.ETS, name: name})
      assert_output_terminal({ExAgent.Store.ETS, name}, :ephemeral)
    end

    @tag :postgres
    test "PostgreSQL projects the accepted output branch into its terminal event" do
      assert_output_terminal({ExAgent.Store.Postgres, ExAgent.TestRepo}, :durable)
    end

    defp assert_output_terminal(store, durability) do
      id = "quote-" <> Base.url_encode64(:crypto.strong_rand_bytes(8), padding: false)
      reply = {:tool_calls, [call("quote", "chosen", %{"value" => 9})]}

      agent =
        ExAgent.new(
          model: %TestModel{script: [reply]},
          output: [ExAgent.Output.tool(Answer, name: "quote"), :text]
        )

      config = ExAgent.Test.ContinuationTraceFixture.config(store, durability)

      server =
        start_server(agent,
          agent_id: id,
          namespace: id,
          store: store,
          continuation: Map.drop(config, [:id, :store]),
          event_buffer: [max_events: 32, max_bytes: 131_072]
        )

      assert {:ok, %{output: %Answer{value: 9}, output_name: "quote", run_id: run_id}} =
               Server.chat(server, "request a quote")

      [terminal] = for %Event{type: :run_finished} = e <- live_events(), do: e
      assert {:ok, %{items: items}} = Server.events_since(server, nil)
      assert terminal in items

      assert %Event{
               version: 2,
               run_id: ^run_id,
               payload: %{
                 output_name: "quote",
                 output_mode: :tool,
                 output: %{"value" => 9},
                 persistence: %{mode: :atomic, status: :confirmed}
               }
             } = terminal

      assert %{"version" => 2, "payload" => %{"output_name" => "quote", "output" => nil}} =
               terminal |> Event.strip_content() |> Jason.encode!() |> Jason.decode!()
    end

    test "health and terminal payloads share the persistence keys in every mode" do
      start_supervised!({ExAgent.Store.ETS, name: __MODULE__})
      store = {ExAgent.Store.ETS, __MODULE__}
      agent = ExAgent.new(model: %TestModel{label: "ok"})

      modes = [
        disabled: [],
        snapshot: [store: store],
        atomic: [
          store: store,
          namespace: "k5",
          continuation: %{
            durability: :ephemeral,
            expires_at: nil,
            deadline_at: nil,
            lease_ms: 60_000,
            active_time_limit_ms: 30_000,
            definition: %{"id" => "fixture", "version" => "1"},
            policy: %{"id" => "policy", "version" => "1"},
            model_ref: %{"id" => "test-model", "version" => "1"},
            model_codec: %{
              dump: fn model -> {:ok, %{"index" => model.index}} end,
              load: fn model, %{"index" => index} -> {:ok, %{model | index: index}} end
            }
          }
        ]
      ]

      for {mode, opts} <- modes do
        server = start_server(agent, [agent_id: "k5-#{mode}"] ++ opts)
        assert {:ok, _} = Server.chat(server, "go")
        [terminal] = for %Event{type: :run_finished} = e <- live_events(), do: e
        health = read_ok!(Server.health(server)).persistence
        assert Map.keys(health) |> Enum.sort() == [:error, :mode, :revision, :status]
        assert terminal.payload.persistence == health
        assert %{mode: ^mode, status: :confirmed, error: nil} = health
        assert :ok = Server.checkpoint(server)
      end
    end
  end
end
