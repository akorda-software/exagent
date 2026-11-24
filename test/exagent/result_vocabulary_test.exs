defmodule ExAgent.ResultVocabularyTest do
  # K2: one public vocabulary for incomplete terminals, model failures,
  # success, pause, exceptions and the internal run options (K1).
  use ExUnit.Case, async: false

  alias ExAgent.Coordination.{Composition, Flow}
  alias ExAgent.Message.{Part, Response}
  alias ExAgent.Models.{Fallback, Test}
  alias ExAgent.{Permissions, RequestError, RunError, Store, Tool}

  defmodule HookSpy do
    use ExAgent.Capability
    defstruct [:owner]

    def after_model_request(cap, response, _req, _ctx) do
      send(cap.owner, :after_model)
      {:ok, response}
    end
  end

  defmodule Adapter do
    @behaviour ExAgent.Model
    defstruct [:owner, :reply, name: "adapter"]
    def model_name(model), do: model.name
    def system(_), do: "custom"
    def profile(_), do: %ExAgent.ModelProfile{supports_tools: true}

    def request(model, _, _, _) do
      send(model.owner, {:requested, model.name})
      if model.reply == :raise, do: raise("adapter bug"), else: model.reply
    end
  end

  defmodule Candidate do
    @behaviour ExAgent.Model
    defstruct [:owner, :name, :mismatch]
    def model_name(model), do: model.name
    def system(_), do: "custom"
    def profile(_), do: %ExAgent.ModelProfile{supports_tools: true}

    def validate_resume(%{mismatch: nil}, _, _, _), do: :ok

    def validate_resume(%{mismatch: kind}, _, _, _),
      do: {:error, %RequestError{provider: :custom, reason: {:continuation_mismatch, kind}}}

    def request(model, _, _, _) do
      send(model.owner, {:requested, model.name})
      {:ok, %Response{parts: [%Part.Text{content: model.name}], finish_reason: :stop}, model}
    end
  end

  defp effect(owner) do
    Tool.new(
      name: "effect",
      takes_ctx: false,
      parameters_json_schema: %{"type" => "object"},
      call: fn _ ->
        send(owner, :effect)
        {:ok, "done"}
      end
    )
  end

  defp execute(agent, :sync, opts), do: ExAgent.run(agent, "go", opts)

  defp execute(agent, :stream_text, opts),
    do: ExAgent.run(agent, "go", [stream_text: true] ++ opts)

  defp execute(agent, :run_stream, opts),
    do: agent |> ExAgent.run_stream("go", opts) |> Enum.to_list() |> List.last()

  defp ref(id), do: %{"id" => id, "version" => "1"}

  defp store do
    start_supervised!({Store.ETS, table: __MODULE__})
    Store.scoped({Store.ETS, __MODULE__}, "k2")
  end

  defp leaf(id, script),
    do: %{
      id: id,
      agent: ExAgent.new(model: %Test{script: script}),
      definition: ref(id),
      policy: ref("policy"),
      model_ref: ref("model"),
      output_ref: ref("output"),
      model_codec: %{
        dump: fn m -> {:ok, %{"index" => m.index}} end,
        load: fn m, d -> {:ok, %{m | index: d["index"]}} end
      }
    }

  defp workflow_config(store),
    do: %{
      store: store,
      id: "workflow",
      policy: ref("policy"),
      durability: :ephemeral,
      expires_at: nil,
      lease_ms: 60_000
    }

  defp agent_config(store, id),
    do: %{
      store: store,
      id: id,
      durability: :ephemeral,
      expires_at: nil,
      deadline_at: nil,
      lease_ms: 60_000,
      active_time_limit_ms: 30_000,
      definition: ref("agent"),
      policy: ref("policy"),
      model_ref: ref("model"),
      model_codec: %{
        dump: fn model -> {:ok, %{"index" => Map.get(model, :index)}} end,
        load: fn
          %Test{} = model, %{"index" => index} -> {:ok, %{model | index: index}}
          model, _ -> {:ok, model}
        end
      }
    }

  describe "incomplete terminal" do
    test "every incomplete finish of a custom model is one reason, outside history, hooks and tools" do
      owner = self()

      for finish <- [:length, :content_filter, :unknown],
          mode <- [:sync, :stream_text, :run_stream] do
        truncated = %Response{
          parts: [
            %Part.Text{content: "cut"},
            %Part.ToolCall{tool_name: "effect", tool_call_id: "c1", args: %{}}
          ],
          finish_reason: finish,
          model_name: "m"
        }

        agent =
          ExAgent.new(
            model: %Test{script: [truncated]},
            tools: [effect(owner)],
            capabilities: [%HookSpy{owner: owner}]
          )

        assert {:error, %RunError{reason: {:incomplete_response, ^finish}, partial: partial}} =
                 execute(agent, mode, [])

        assert %Response{finish_reason: ^finish} = partial.pending_response
        refute Enum.any?(partial.messages, &match?(%Response{}, &1))
        assert partial.status == :failed and partial.request_count == 1
        refute_received :after_model
        refute_received :effect
      end
    end

    test "an adapter's incomplete RequestError ends with the same terminal" do
      cut = %Response{parts: [%Part.Text{content: "cut"}], finish_reason: :content_filter}

      reply =
        {:error,
         %RequestError{
           provider: :custom,
           reason: {:incomplete_response, :content_filter},
           partial_response: cut
         }}

      agent = ExAgent.new(model: %Adapter{owner: self(), reply: reply})

      assert {:error,
              %RunError{reason: {:incomplete_response, :content_filter}, partial: partial}} =
               ExAgent.run(agent, "go")

      assert %Response{parts: [%Part.Text{content: "cut"}]} = partial.pending_response
      refute Enum.any?(partial.messages, &match?(%Response{}, &1))
    end

    test "an oversized incomplete response keeps its terminal and omits the payload, as an adapter's" do
      text = String.duplicate("x", 20_000)
      cut = %Response{parts: [%Part.Text{content: text}], finish_reason: :length, model_name: "m"}

      reply =
        {:error,
         %RequestError{
           provider: :custom,
           reason: {:incomplete_response, :length},
           partial_response: cut
         }}

      for model <- [%Test{script: [cut]}, %Adapter{owner: self(), reply: reply}] do
        assert {:error, %RunError{reason: {:incomplete_response, :length}, partial: partial}} =
                 ExAgent.run(ExAgent.new(model: model), "go", max_payload_bytes: 8_192)

        assert %Response{
                 parts: [],
                 finish_reason: :length,
                 payload_omitted: %{"boundary" => "response", "limit" => 8_192}
               } = partial.pending_response

        refute Enum.any?(partial.messages, &match?(%Response{}, &1))
      end
    end
  end

  describe "model failures" do
    test "bare reasons, results outside the contract and missing streaming are RequestErrors" do
      owner = self()

      cases = [
        {{:error, :busy}, [], :busy},
        {:not_a_result, [], {:invalid_model_result, :not_a_result}},
        {{:ok, "text", nil}, [], {:invalid_model_result, {:ok, "text", nil}}},
        {{:error, :busy}, [stream_text: true], {:unsupported, :streaming}}
      ]

      for {reply, opts, expected} <- cases do
        agent = ExAgent.new(model: %Adapter{owner: owner, reply: reply})

        assert {:error,
                %RunError{
                  reason: {:model_request_failed, %RequestError{provider: nil, reason: ^expected}}
                }} = ExAgent.run(agent, "go", opts)
      end
    end

    test "a raising adapter and an exhausted Test script keep the exception in a RequestError" do
      agent = ExAgent.new(model: %Adapter{owner: self(), reply: :raise})

      assert {:error,
              %RunError{
                reason:
                  {:model_request_failed,
                   %RequestError{provider: nil, reason: %RuntimeError{message: "adapter bug"}}}
              }} = ExAgent.run(agent, "go")

      call = %Part.ToolCall{tool_name: "effect", tool_call_id: "c1", args: %{}}
      agent = ExAgent.new(model: %Test{script: [{:tool_calls, [call]}]}, tools: [effect(self())])

      assert {:error,
              %RunError{
                reason:
                  {:model_request_failed,
                   %RequestError{provider: :test, reason: %ArgumentError{}}}
              }} = ExAgent.run(agent, "go")
    end

    test "Fallback skips target, routing and mode mismatches without requesting them" do
      owner = self()

      models =
        for {name, mismatch} <- [{"routing", :routing}, {"mode", :mode}, {"target", :target}] do
          %Candidate{owner: owner, name: name, mismatch: mismatch}
        end

      model = Fallback.new(models: models ++ [%Candidate{owner: owner, name: "answer"}])

      assert {:ok, %{status: :succeeded, output: "answer"}} =
               ExAgent.run(ExAgent.new(model: model), "go")

      assert_received {:requested, "answer"}
      refute_received {:requested, _}
    end

    test "a durable run's preflight reports a mismatch with the shape of a request failure" do
      store = store()
      owner = self()
      single = %Candidate{owner: owner, name: "a", mismatch: :target}

      group =
        Fallback.new(
          models: [
            %Candidate{owner: owner, name: "x", mismatch: :routing},
            %Candidate{owner: owner, name: "y", mismatch: :mode}
          ]
        )

      # Fallback preflights its candidates in every run; a durable run also
      # preflights its model before resuming and before each request.
      assert {:error, %RunError{reason: ordinary}} = ExAgent.run(ExAgent.new(model: group), "go")

      assert {:model_request_failed,
              %RequestError{provider: :custom, reason: {:continuation_mismatch, :routing}}} =
               ordinary

      for {model, id} <- [{single, "single"}, {group, "group"}] do
        assert {:error, %RunError{reason: reason, partial: %{request_count: 0}}} =
                 ExAgent.run(ExAgent.new(model: model), "go",
                   continuation: agent_config(store, id)
                 )

        assert {:model_request_failed,
                %RequestError{provider: :custom, reason: {:continuation_mismatch, _}, model: nil}} =
                 reason

        if model == group, do: assert(reason == ordinary)
      end

      refute_received {:requested, _}
    end

    test "Fallback's own failures are RequestErrors from :fallback" do
      model = %{Fallback.new(models: [%Candidate{owner: self(), name: "a"}]) | max_retries: 99}

      assert {:error,
              %RunError{
                reason:
                  {:model_request_failed,
                   %RequestError{provider: :fallback, reason: {:invalid_option, :max_retries}}},
                partial: %{request_count: 0}
              }} = ExAgent.run(ExAgent.new(model: model), "go")

      refute_received {:requested, _}
    end
  end

  describe "success" do
    test "Composition reports :succeeded for the result and each step" do
      store = store()

      {:ok, definition} =
        Composition.new(
          id: "sequence",
          version: "1",
          steps: [leaf("A", ["A out"]), leaf("B", ["B out"])]
        )

      assert {:ok, result} =
               Composition.run(definition, "in", continuation: workflow_config(store))

      assert result.status == :succeeded and result.output == "B out"
      assert Enum.map(result.steps, & &1.status) == [:succeeded, :succeeded]
    end

    test "Flow reports :succeeded for the result, steps, branches and merge input" do
      store = store()

      {:ok, definition} =
        Flow.new(
          id: "parallel",
          version: "1",
          kind: :parallel,
          branches: [leaf("A", ["A out"]), leaf("B", ["B out"])]
        )

      assert {:ok, result} = Flow.run(definition, "in", continuation: workflow_config(store))
      assert result.status == :succeeded
      assert Enum.map(result.steps, & &1.status) == [:succeeded, :succeeded]
      assert Enum.map(result.branches, & &1["status"]) == ["succeeded", "succeeded"]
      assert Enum.map(result.output, & &1["status"]) == ["succeeded", "succeeded"]
    end
  end

  describe "run!/3" do
    test "raises the RunError that run/3 returns" do
      agent = ExAgent.new(model: %Adapter{owner: self(), reply: {:error, :busy}})

      error = assert_raise RunError, fn -> ExAgent.run!(agent, "go") end
      assert {:model_request_failed, %RequestError{reason: :busy}} = error.reason
      assert error.partial.status == :failed
      assert Exception.message(error) =~ "busy"

      reason = error.reason
      assert {:error, %RunError{reason: ^reason}} = ExAgent.run(agent, "go")
    end

    test "raises RunPaused with the continuation of a persisted approval" do
      store = store()
      owner = self()
      call = %Part.ToolCall{tool_name: "effect", tool_call_id: "c1", args: %{}}

      config = %{
        store: store,
        id: "conversation",
        durability: :ephemeral,
        expires_at: nil,
        deadline_at: nil,
        lease_ms: 60_000,
        active_time_limit_ms: 30_000,
        definition: ref("fixture"),
        policy: ref("policy"),
        model_ref: ref("test-model"),
        model_codec: %{
          dump: fn model -> {:ok, %{"index" => model.index}} end,
          load: fn model, %{"index" => index} -> {:ok, %{model | index: index}} end
        }
      }

      agent =
        ExAgent.new(model: %Test{script: [{:tool_calls, [call]}, "done"]}, tools: [effect(owner)])

      opts = [continuation: config, permissions: Permissions.new!(default: :ask)]
      paused = assert_raise ExAgent.RunPaused, fn -> ExAgent.run!(agent, "go", opts) end
      assert %{status: :paused, continuation: %{id: "conversation"}} = paused.result
      assert Exception.message(paused) =~ "ExAgent.resume/3"
      refute_received :effect
    end
  end

  describe "internal run options" do
    test "run/3, run_stream/3 and resume/3 reject the run plumbing before any IO" do
      owner = self()
      agent = ExAgent.new(model: %Adapter{owner: owner, reply: {:error, :busy}})

      internal = [
        on_event: fn _ -> :ok end,
        run_id: "forged",
        prepend_instructions: false,
        parent_context: %{},
        observability_operation: :forged
      ]

      for {key, value} <- internal, entry <- [:run, :run_stream, :resume] do
        message = "unknown or duplicate run options: [#{inspect(key)}]"

        assert_raise ArgumentError, message, fn ->
          case entry do
            :run -> ExAgent.run(agent, "go", [{key, value}])
            :run_stream -> ExAgent.run_stream(agent, "go", [{key, value}])
            :resume -> ExAgent.resume(agent, %{}, [continuation: %{}] ++ [{key, value}])
          end
        end
      end

      refute_received {:requested, _}
    end

    test "run_child/4 checks caller options and refuses a durable parent with a RunError" do
      agent = ExAgent.new(model: %Adapter{owner: self(), reply: {:error, :busy}})

      scope = %ExAgent.ExecutionScope{
        pid: self(),
        token: make_ref(),
        run_id: "parent",
        root_run_id: "parent"
      }

      parent = %{execution_scope: scope, continuation: self(), deps: nil}

      for opts <- [[run_id: "forged"], [execution_scope: scope], [parent_context: parent]] do
        assert_raise ArgumentError, ~r/unknown or duplicate run options/, fn ->
          ExAgent.run_child(parent, agent, "go", opts)
        end
      end

      assert {:error,
              %RunError{
                reason: :continuation_child_descriptor_required,
                partial: %{status: :failed, request_count: 0, messages: []}
              }} = ExAgent.run_child(parent, agent, "go")

      refute_received {:requested, _}
    end

    test "run_child/4 asks the execution scope, not the context, whether the run is durable" do
      store = store()
      owner = self()
      child = ExAgent.new(model: %Adapter{owner: owner, reply: {:error, :busy}, name: "child"})

      tool =
        Tool.new(
          name: "delegate",
          takes_ctx: true,
          parameters_json_schema: %{"type" => "object"},
          call: fn ctx, _ ->
            send(owner, {:child, ExAgent.run_child(%{ctx | continuation: nil}, child, "x")})
            {:ok, "ok"}
          end
        )

      call = %Part.ToolCall{tool_name: "delegate", tool_call_id: "c1", args: %{}}
      agent = ExAgent.new(model: %Test{script: [{:tool_calls, [call]}, "done"]}, tools: [tool])

      assert {:ok, %{status: :succeeded}} =
               ExAgent.run(agent, "go", continuation: agent_config(store, "guard"))

      assert_received {:child,
                       {:error,
                        %RunError{
                          reason: :continuation_child_descriptor_required,
                          partial: %{request_count: 0}
                        }}}

      refute_received {:requested, "child"}

      # Without a journal the same context runs the child under the parent's scope.
      assert {:ok, %{status: :succeeded}} = ExAgent.run(agent, "go")
      assert_received {:child, {:error, %RunError{reason: {:model_request_failed, _}}}}
      assert_received {:requested, "child"}
    end

    test "Composition and Flow step options are run/3 options under its rules" do
      store = store()
      owner = self()
      {:ok, sequence} = Composition.new(id: "seq", version: "1", steps: [leaf("A", ["A out"])])

      {:ok, flow} =
        Flow.new(id: "par", version: "1", kind: :parallel, branches: [leaf("A", ["A out"])])

      invalid = [
        [on_event: fn event -> send(owner, {:event, event.type}) end],
        [prepend_instructions: false],
        [permission_floor: Permissions.new!(default: :deny)],
        [on_progress: :not_a_function]
      ]

      for {module, definition} <- [{Composition, sequence}, {Flow, flow}], options <- invalid do
        assert {:error, %RunError{reason: :invalid_composition_options}} =
                 module.run(definition, "in",
                   continuation: workflow_config(store),
                   step_options: %{"A" => options}
                 )

        assert {:error, :not_found} = Store.load_record(store, :agent, "workflow")
      end

      refute_received {:event, _}

      assert {:ok, %{status: :succeeded}} =
               Composition.run(sequence, "in",
                 continuation: workflow_config(store),
                 step_options: %{"A" => [on_progress: fn _ -> send(owner, :progress) end]}
               )

      assert_received :progress
    end
  end
end
