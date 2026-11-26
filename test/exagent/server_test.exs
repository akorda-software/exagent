defmodule ExAgent.ServerTest do
  # Each case owns its Server; shared supervisors/Registry only provide services.
  use ExUnit.Case, async: true
  import ExAgent.TestSupport.Read, only: [read_ok!: 1]

  alias ExAgent.{Event, Models.Test, PubSub, Server}

  describe "chat/3 — stateful conversation" do
    test "a failure to encode terminal output preserves the confirmed chat and next turn" do
      alias ExAgent.Store
      start_supervised!({Store.ETS, name: __MODULE__})
      store = {Store.ETS, __MODULE__}

      for {label, kind, output} <- [
            {"throw", :structured, Jason.Fragment.new(fn _ -> throw(:encoder_unavailable) end)},
            {"exit", :structured, Jason.Fragment.new(fn _ -> exit(:encoder_unavailable) end)},
            {"bytes", :text, <<255>>}
          ] do
        id = "event-output-#{label}"

        validator = fn
          "first", _ -> {:ok, output}
          _, _ -> :ok
        end

        agent =
          ExAgent.new(model: %Test{script: ["first", "next"]}, output_validators: [validator])

        :ok = PubSub.subscribe(PubSub.normalize(:local), Event.agent_topic(id))

        server =
          start_supervised!({Server, agent: agent, agent_id: id, pubsub: :local, store: store},
            id: id
          )

        assert {:ok, %ExAgent.Result{output: ^output, run_id: run_id, request_count: 1}} =
                 Server.chat(server, "go")

        assert_receive {:exagent_event,
                        %Event{type: :run_finished, agent_id: ^id, run_id: ^run_id} = event}

        assert %{
                 output: %{serialization_error: true},
                 output_kind: ^kind,
                 output_text: nil,
                 persistence: %{status: :confirmed, revision: 1}
               } = event.payload

        assert {:ok, _} = Jason.encode(event)
        assert {:ok, %{revision: 1}} = Store.load_agent_snapshot(store, id)
        assert {:ok, %{output: "next"}} = Server.chat(server, "again")
      end
    end

    test "threads history across chats and preserves the stateful model" do
      # If the model were NOT preserved between chats, the script index would
      # reset and both chats would return "hello".
      model = %Test{script: ["hello", "world"]}
      {:ok, server} = start_server(model: model)

      assert {:ok, %{output: "hello"}} = Server.chat(server, "msg one")
      assert {:ok, %{output: "world"}} = Server.chat(server, "msg two")

      {:ok, history} = Server.history(server)
      # req(instructions+user) · resp · req(user) · resp
      assert length(history) == 4

      {:ok, usage} = Server.usage(server)
      assert usage.input_tokens > 0 and usage.output_tokens > 0
    end

    test "does not duplicate system instructions on subsequent chats" do
      model = %Test{label: "ok"}
      {:ok, server} = start_server(model: model, instructions: "you are a DM")

      Server.chat(server, "first")
      Server.chat(server, "second")

      [%ExAgent.Message.Request{} = first_req | rest] = read_ok!(Server.history(server))

      # First request carries the system instruction.
      assert Enum.any?(first_req.parts, &match?(%ExAgent.Message.Part.System{}, &1))

      # The second request (third message) carries only the new user prompt.
      second_req = Enum.at(rest, 1)

      assert %ExAgent.Message.Request{parts: [%ExAgent.Message.Part.User{content: "second"}]} =
               second_req
    end

    test "returns :busy when a run is already in flight" do
      model = blocking_model()

      {:ok, server} = start_server(model: model)

      runner =
        Task.async(fn -> Server.chat(server, "blocking") end)

      assert_receive {:model_waiting, worker}, 1000

      assert {:error, :busy} = Server.chat(server, "meanwhile")

      send(worker, :release_model)
      assert {:ok, %{output: "done"}} = Task.await(runner)
    end

    test "a chat timeout leaves the admitted turn running and returns unconfirmed result" do
      {:ok, server} =
        start_server(model: blocking_model(), pubsub: :local, agent_id: "chat-result-timeout")

      :ok = PubSub.subscribe({PubSub.Local, []}, Event.agent_topic("chat-result-timeout"))
      request_id = "chat-timeout"

      caller =
        Task.async(fn ->
          Server.chat(server, "private prompt",
            request_id: request_id,
            timeout: 50,
            deps: %{private: "value"}
          )
        end)

      assert_receive {:model_waiting, worker}, 1000
      assert {:error, :result_unconfirmed} = Task.await(caller)
      assert {:ok, %{status: :running}} = Server.health(server)
      send(worker, :release_model)

      assert_receive {:exagent_event,
                      %Event{
                        type: :run_finished,
                        request_id: ^request_id,
                        payload: %{output: "done"}
                      }},
                     1000

      assert {:ok, %{status: :idle}} = Server.health(server)
      refute_received {:exagent_event, %Event{type: :run_finished, request_id: ^request_id}}
    end
  end

  test "synchronous controls report an absent Server as unavailable and a lost reply as unconfirmed" do
    {server, ref} = spawn_monitor(fn -> :ok end)
    assert_receive {:DOWN, ^ref, :process, ^server, :normal}

    reference = %{version: 1, id: "conversation", record_id: "record", run_id: "run", revision: 1}

    for {operation, args} <- [
          {:resume, [reference, [deps: %{private: "value"}]]},
          {:abort, []},
          {:abort_run, ["run-id"]},
          {:set_model, [%Test{label: "private-model"}]},
          {:reset, []},
          {:checkpoint, []}
        ] do
      assert apply(Server, operation, [server | args]) == {:error, :unavailable}
      assert apply(Server, operation, [__MODULE__.Unregistered | args]) == {:error, :unavailable}
      assert apply(Server, operation, [lost_reply() | args]) == {:error, :result_unconfirmed}
      assert_receive {:lost_reply, _request}
    end
  end

  test "start option values raise in the caller without echoing them" do
    agent = ExAgent.new(model: %Test{})

    for {opts, key} <- [
          {[agent: "secret-agent"], :agent},
          {[agent: agent, agent_id: 42], :agent_id},
          {[agent: agent, max_pending: -1], :max_pending},
          {[agent: agent, max_input_bytes: 0], :max_input_bytes},
          {[agent: agent, metadata: "secret-metadata"], :metadata},
          {[agent: agent, continuation: %{secret: "value"}], :continuation}
        ] do
      error = assert_raise ArgumentError, fn -> Server.start_link(opts) end
      assert error.message =~ "invalid Server option #{inspect(key)}:"
      refute error.message =~ "secret"
    end
  end

  describe "send_message/3 — async via events" do
    test "delivers the result as a :run_finished event on the agent topic" do
      {:ok, server} = start_server(pubsub: :local, agent_id: "async-agent")

      :ok = PubSub.subscribe({ExAgent.PubSub.Local, []}, Event.agent_topic("async-agent"))

      {:ok, %{request_id: request_id, run_id: run_id, status: :admitted}} =
        Server.send_message(server, "hi")

      assert_receive {:exagent_event,
                      %Event{type: :run_started, request_id: ^request_id, run_id: ^run_id}}

      assert_receive {:exagent_event,
                      %Event{type: :run_finished, request_id: ^request_id, run_id: ^run_id}}
    end

    test "asynchronous calls name the request of an unconfirmed delivery without its data" do
      {server, ref} = spawn_monitor(fn -> :ok end)
      assert_receive {:DOWN, ^ref, :process, ^server, :normal}
      opts = [deps: %{private: "value"}, timeout: 2_000]

      for operation <- [:send_message, :steer] do
        assert {:error, :unavailable} = apply(Server, operation, [server, "private prompt", opts])

        assert {:error, {:delivery_unconfirmed, id}} =
                 apply(Server, operation, [lost_reply(), "private prompt", opts])

        assert_receive {:lost_reply, {^operation, "private prompt", sent}}
        assert "req_" <> _ = id
        assert sent[:request_id] == id
        refute Keyword.has_key?(sent, :timeout)

        assert {:error, {:delivery_unconfirmed, "mine"}} =
                 apply(Server, operation, [lost_reply(), "p", [request_id: "mine"]])

        assert_receive {:lost_reply, _}

        assert {:error, :invalid_request_id} =
                 apply(Server, operation, [lost_reply(), "p", [request_id: <<255>>]])

        refute_received {:lost_reply, _}
      end
    end

    test "submit and receipt validate control timeouts before contacting the server" do
      for options <- [
            [timeout: nil],
            [timeout: -1],
            [timeout: 4_294_967_296],
            [timeout: 1, timeout: 2]
          ] do
        for operation <- [:send_message, :steer] do
          assert_raise ArgumentError, fn ->
            apply(Server, operation, [__MODULE__.Unregistered, "prompt", options])
          end
        end

        assert_raise ArgumentError, fn ->
          Server.receipt(__MODULE__.Unregistered, Server.new_admission_key(), options)
        end
      end
    end
  end

  describe "events" do
    test "request IDs are bounded UTF-8 text or generated by the Server" do
      {:ok, server} = start_server(pubsub: :local, agent_id: "request-ids")
      :ok = PubSub.subscribe({PubSub.Local, []}, Event.agent_topic("request-ids"))

      for id <- [make_ref(), <<255>>, "", String.duplicate("a", 513)] do
        assert {:error, :invalid_request_id} =
                 Server.send_message(server, "invalid", request_id: id)
      end

      assert Server.history(server) == {:ok, []}
      refute_received {:exagent_event, _}

      for id <- [String.duplicate("é", 256), "注文-7", nil, false] do
        assert {:ok, %{request_id: admitted}} =
                 Server.send_message(server, "valid", request_id: id)

        if id, do: assert(admitted == id), else: assert("req_" <> _ = admitted)
        assert %Event{request_id: ^admitted} = List.last(collect_until_finished())
      end
    end

    test "published with monotonic seq and carry agent_id + request_id" do
      {:ok, server} = start_server(pubsub: :local, agent_id: "evt-agent")

      :ok = PubSub.subscribe({ExAgent.PubSub.Local, []}, Event.agent_topic("evt-agent"))

      assert {:ok, _} = Server.chat(server, "hello")

      events = collect_until_finished()

      types = Enum.map(events, & &1.type)
      assert :run_started in types
      assert :run_finished in types

      seqs = Enum.map(events, & &1.seq)
      assert seqs == Enum.to_list(1..length(seqs))
      assert length(seqs) > 1
      assert Enum.all?(events, &(&1.agent_id == "evt-agent"))
      assert Enum.all?(events, &(&1.version == 2))
      assert [run_id] = events |> Enum.map(& &1.run_id) |> Enum.uniq()
      assert Enum.all?(events, &(&1.root_run_id == run_id and &1.parent_run_id == nil))
      assert [request_id] = events |> Enum.map(& &1.request_id) |> Enum.uniq()
      assert is_binary(request_id)
    end
  end

  describe "abort/1" do
    test "cancels the in-flight run and emits :server_request_cancelled" do
      model = blocking_model()

      {:ok, server} = start_server(model: model, pubsub: :local, agent_id: "abort-agent")

      :ok = PubSub.subscribe({ExAgent.PubSub.Local, []}, Event.agent_topic("abort-agent"))

      {:ok, %{request_id: request_id}} = Server.send_message(server, "block")
      assert_receive {:model_waiting, worker}, 1000
      monitor = Process.monitor(worker)

      assert :ok = Server.abort(server)
      assert_receive {:DOWN, ^monitor, :process, ^worker, _}, 1000

      assert_receive {:exagent_event,
                      %Event{
                        type: :server_request_cancelled,
                        request_id: ^request_id,
                        payload: %{
                          status: :cancelled,
                          partial: %{usage_status: :partial, cost_status: :unknown} = partial
                        }
                      }},
                     500

      refute Map.has_key?(partial, :status)

      # The server must be idle again immediately.
      assert {:ok, %{status: :idle}} = Server.health(server)
    end
  end

  test "aborting a displayed run twice leaves the next run with the same request ID active" do
    model = blocking_model()

    {:ok, server} =
      start_server(
        model: %{model | script: model.script ++ model.script},
        pubsub: :local,
        agent_id: "scoped-abort"
      )

    :ok = PubSub.subscribe({PubSub.Local, []}, Event.agent_topic("scoped-abort"))

    assert {:ok, %{request_id: "shared", run_id: first}} =
             Server.send_message(server, "first", request_id: "shared")

    assert_receive {:exagent_event, %Event{type: :run_started, run_id: ^first}}, 1000
    assert_receive {:model_waiting, _}, 1000

    assert {:ok, %{request_id: "shared", run_id: second}} =
             Server.send_message(server, "second", request_id: "shared")

    assert :ok = Server.abort_run(server, first)
    assert_receive {:exagent_event, %Event{type: :server_request_cancelled, run_id: ^first}}, 1000
    assert_receive {:exagent_event, %Event{type: :run_started, run_id: ^second}}, 1000
    assert_receive {:model_waiting, worker}, 1000
    assert first != second
    assert {:error, :run_not_active} = Server.abort_run(server, first)
    send(worker, :release_model)

    assert_receive {:exagent_event,
                    %Event{type: :run_finished, run_id: ^second, payload: %{output: "done"}}},
                   1000

    assert {:error, :run_not_active} = Server.abort_run(server, second)
    refute_received {:exagent_event, %Event{type: :server_request_cancelled}}
  end

  describe "backpressure" do
    test "queued and completed prompts retain only their text from larger documents" do
      blocking = blocking_model()
      model = %{blocking | script: blocking.script ++ ["ok", "ok"]}
      id = "prompt-slices"
      {:ok, server} = start_server(model: model, pubsub: :local, agent_id: id)
      :ok = PubSub.subscribe({PubSub.Local, []}, Event.agent_topic(id))
      assert {:ok, _} = Server.send_message(server, "hold")
      assert_receive {:model_waiting, worker}, 1000

      read_field = fn char ->
        doc = Jason.encode!(%{body: :binary.copy("x", 2_097_152), text: :binary.copy(char, 200)})
        Jason.decode!(doc)["text"]
      end

      first = read_field.("a")
      second = read_field.("b")
      assert {:ok, _} = Server.send_message(server, first)

      assert {:ok, %{request_id: last_id}} =
               Server.send_message(server, [%{type: :text, text: second}])

      [{{queued_text, _}, _, _}, {{[%{type: :text, text: queued_part}], _}, _, _}] =
        server |> :sys.get_state() |> Map.fetch!(:pending) |> :queue.to_list()

      assert :binary.referenced_byte_size(queued_text) == 200
      assert :binary.referenced_byte_size(queued_part) == 200
      send(worker, :release_model)
      assert_receive {:exagent_event, %Event{type: :run_finished, request_id: ^last_id}}, 1000

      assert ["hold", saved_text, [%{"type" => "text", "text" => saved_part}]] =
               for(
                 %ExAgent.Message.Part.User{content: content} <-
                   ExAgent.Message.parts(read_ok!(Server.history(server))),
                 do: content
               )

      assert {saved_text, saved_part} == {first, second}
      assert :binary.referenced_byte_size(saved_text) == 200
      assert :binary.referenced_byte_size(saved_part) == 200
    end

    test "send_message returns :queue_full past max_pending while busy" do
      model = blocking_model()

      {:ok, server} = start_server(model: model, max_pending: 2)

      # First starts immediately (idle → running); the rest queue up.
      assert {:ok, _} = Server.send_message(server, "running")
      assert_receive {:model_waiting, _worker}, 1000

      assert {:ok, _} = Server.send_message(server, "q1")
      assert {:ok, _} = Server.send_message(server, "q2")
      assert {:error, :queue_full} = Server.send_message(server, "overflow")

      Server.abort(server)
    end

    test "steer/2 enqueues at the front" do
      owner = self()

      observed = fn messages, _ ->
        %ExAgent.Message.Part.User{content: prompt} =
          messages
          |> ExAgent.Message.parts()
          |> Enum.reverse()
          |> Enum.find(&match?(%ExAgent.Message.Part.User{}, &1))

        send(owner, {:executed_prompt, prompt})
        prompt
      end

      blocking = blocking_model()
      model = %{blocking | script: blocking.script ++ [observed, observed]}

      id = "steer-#{System.unique_integer([:positive])}"
      {:ok, server} = start_server(model: model, max_pending: 2, pubsub: :local, agent_id: id)
      :ok = PubSub.subscribe({PubSub.Local, []}, Event.agent_topic(id))

      assert {:ok, %{request_id: first_id}} = Server.send_message(server, "rear-1")
      assert_receive {:model_waiting, worker}, 1000

      assert {:error, :invalid_request_id} =
               Server.steer(server, "invalid", request_id: make_ref())

      assert {:ok, %{pending: 0, pending_bytes: 0}} = Server.health(server)

      assert {:ok, %{request_id: rear_id, run_id: rear_run}} =
               Server.send_message(server, "rear-2")

      assert {:ok, %{request_id: front_id, run_id: front_run}} = Server.steer(server, "front")
      assert {:error, :queue_full} = Server.send_message(server, "full")

      [rear_seq, front_seq] =
        for {request_id, run_id, position} <- [
              {rear_id, rear_run, :back},
              {front_id, front_run, :front}
            ] do
          assert_receive {:exagent_event,
                          %Event{
                            type: :server_request_queued,
                            source: :server,
                            run_id: ^run_id,
                            root_run_id: ^run_id,
                            request_id: ^request_id,
                            seq: seq,
                            payload: payload
                          }}

          assert payload == %{position: position}
          seq
        end

      assert rear_seq < front_seq
      refute_received {:exagent_event, %Event{type: :server_request_queued}}

      {:ok, health} = Server.health(server)
      assert health.pending == 2
      assert is_binary(front_id)
      send(worker, :release_model)

      finished =
        for _ <- 1..3 do
          assert_receive {:exagent_event, %Event{type: :run_finished, request_id: request}}, 1000
          request
        end

      assert finished == [first_id, front_id, rear_id]

      prompts =
        for _ <- 1..2 do
          assert_receive {:executed_prompt, prompt}
          prompt
        end

      assert prompts == ["front", "rear-2"]
    end
  end

  describe "send_message(stream_text: true) — text deltas via events" do
    test "publishes :text_delta chunks then :run_finished" do
      {:ok, server} =
        start_server(pubsub: :local, agent_id: "stream-agent", model: %Test{label: "hello world"})

      :ok = PubSub.subscribe({ExAgent.PubSub.Local, []}, Event.agent_topic("stream-agent"))

      assert {:ok, %{request_id: request_id}} =
               Server.send_message(server, "hi", stream_text: true)

      events = collect_until_finished()
      deltas = for %Event{type: :text_delta, payload: %{step: 1, text: t}} <- events, do: t

      assert deltas != []
      assert Enum.join(deltas) == "hello world"

      assert %Event{type: :run_finished, request_id: ^request_id} =
               Enum.find(events, &(&1.type == :run_finished))
    end

    test "without :pubsub the deltas are kept for events_since/2" do
      {:ok, server} = start_server(model: %Test{label: "hello world"})

      assert {:ok, %{request_id: request_id}} =
               Server.send_message(server, "hi", stream_text: true)

      events = buffered_until_finished(server, request_id)

      deltas =
        for %Event{type: :text_delta, request_id: ^request_id, payload: %{text: t}} <- events,
            do: t

      assert Enum.join(deltas) == "hello world"
    end

    test "without stream_text no deltas are published and Server.stream is gone" do
      {:ok, server} =
        start_server(pubsub: :local, agent_id: "quiet-agent", model: %Test{label: "hello world"})

      :ok = PubSub.subscribe({ExAgent.PubSub.Local, []}, Event.agent_topic("quiet-agent"))
      assert {:ok, _} = Server.send_message(server, "hi")
      refute Enum.any?(collect_until_finished(), &(&1.type == :text_delta))
      refute function_exported?(Server, :stream, 2)
      refute function_exported?(Server, :stream, 3)
    end
  end

  describe "control / introspection" do
    test "set_model/2 replaces the model when idle" do
      {:ok, server} = start_server(model: %Test{label: "old"})
      assert :ok = Server.set_model(server, %Test{label: "new"})
      assert {:ok, %{output: "new"}} = Server.chat(server, "x")
    end

    test "set_model/2 with a string spec resolves it" do
      {:ok, server} = start_server(model: %Test{label: "x"})
      assert :ok = Server.set_model(server, "test:resolved")
      assert {:ok, %{output: "resolved"}} = Server.chat(server, "x")
    end

    test "health/1 reports status and pending depth" do
      {:ok, server} = start_server(model: %Test{label: "x"})
      assert {:ok, %{status: :idle, pending: 0}} = Server.health(server)
    end
  end

  # ---------------------------------------------------------------------------
  # Helpers
  # ---------------------------------------------------------------------------

  defp start_server(opts) do
    model = Keyword.get(opts, :model, %Test{label: "hi"})
    instructions = Keyword.get(opts, :instructions)
    agent = ExAgent.new(model: model, instructions: instructions)

    start_opts =
      [agent: agent]
      |> maybe_put(:pubsub, Keyword.get(opts, :pubsub))
      |> maybe_put(:agent_id, Keyword.get(opts, :agent_id))
      |> maybe_put(:max_pending, Keyword.get(opts, :max_pending))

    {:ok, start_supervised!({Server, start_opts})}
  end

  defp maybe_put(list, _key, nil), do: list
  defp maybe_put(list, key, value), do: Keyword.put(list, key, value)

  defp blocking_model do
    owner = self()

    %Test{
      script: [
        fn ->
          send(owner, {:model_waiting, self()})
          receive do: (:release_model -> "done")
        end
      ]
    }
  end

  defp buffered_until_finished(server, request_id, attempts \\ 200) do
    {:ok, %{items: events, cursor: _cursor}} = Server.events_since(server, nil)

    cond do
      Enum.any?(events, &match?(%Event{type: :run_finished, request_id: ^request_id}, &1)) ->
        events

      attempts > 0 ->
        Process.sleep(5)
        buffered_until_finished(server, request_id, attempts - 1)

      true ->
        flunk("run #{request_id} did not finish")
    end
  end

  defp collect_until_finished(acc \\ []) do
    receive do
      {:exagent_event, %Event{type: :run_finished} = e} -> Enum.reverse([e | acc])
      {:exagent_event, %Event{} = e} -> collect_until_finished([e | acc])
    after
      1000 -> flunk("Server did not publish a terminal event")
    end
  end

  # Receives one call, reports it and exits without replying.
  defp lost_reply do
    owner = self()

    spawn(fn ->
      receive do
        {:"$gen_call", _from, {:observed, request, _context}} ->
          send(owner, {:lost_reply, request})

        {:"$gen_call", _from, request} ->
          send(owner, {:lost_reply, request})
      end

      exit(:lost)
    end)
  end
end
