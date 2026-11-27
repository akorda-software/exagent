Code.require_file("../../examples/continuation_integrations/job_dispatch.ex", __DIR__)

defmodule ExAgent.ContinuationRuntimeTest do
  use ExUnit.Case, async: false

  @invalid_deadline "invalid run option :deadline: expected absolute monotonic milliseconds"
  alias ExAgent.{Continuation, Jobs, Permissions, Store, Tool, UsageLimits}
  alias ExAgent.Continuation.Record
  alias ExAgent.Coordination.Composition
  alias ExAgent.Message.{Part, Response}

  defmodule RequestEffect do
    use ExAgent.Capability
    defstruct [:owner]

    def before_model_request(cap, request, _) do
      send(cap.owner, :request_hook)
      {:ok, request}
    end
  end

  defmodule EffectiveArgs do
    use ExAgent.Capability
    defstruct [:args, :call_id]

    def before_tool_call(%{args: args, call_id: id}, call, _)
        when is_nil(id) or id == call.tool_call_id,
        do: {:ok, %{call | args: args}}

    def before_tool_call(_, call, _), do: {:ok, call}
  end

  defmodule BeforeToolFailure do
    use ExAgent.Capability
    defstruct [:mode]

    def before_tool_call(%{mode: :raise}, _call, ctx),
      do: raise(ArgumentError, ctx.deps.private)

    def before_tool_call(%{mode: :change_identity}, call, _ctx),
      do: {:ok, %{call | tool_name: "other"}}
  end

  defmodule InvalidResponseText do
    use ExAgent.Capability
    defstruct []

    def after_model_request(_, response, _req, _ctx),
      do:
        {:ok,
         %{response | parts: [%Part.Text{content: <<"bad hook text", 255>>} | response.parts]}}
  end

  defmodule AfterTool do
    use ExAgent.Capability
    defstruct [:owner, :mode]

    def after_tool_call(hook, part, %{tool_name: "first"}, _ctx) do
      send(hook.owner, :after_first)

      case hook.mode do
        :transform ->
          {:ok, %{part | content: "transformed"}}

        :fail ->
          raise "after hook failed"

        :block ->
          receive do
            :continue_hook -> {:ok, part}
          end

        :large ->
          {:ok, %{part | content: String.duplicate("h", 200_000)}}

        :identity ->
          {:ok, part}

        {:set_omission, marker} ->
          {:ok, %{part | payload_omitted: marker}}
      end
    end

    def after_tool_call(_, part, _, _), do: {:ok, part}
  end

  defmodule TypedOutput do
    use Ecto.Schema
    import Ecto.Changeset
    @primary_key false
    embedded_schema do
      field(:count, :integer)
    end

    def changeset(data, args),
      do:
        data
        |> cast(args, [:count])
        |> validate_required([:count])
        |> validate_number(:count, greater_than: 0)
  end

  defmodule NativeModel do
    @behaviour ExAgent.Model
    defstruct [:owner, script: [], index: 0]
    def model_name(_), do: "native-fixture"
    def system(_), do: "synthetic"

    def profile(_),
      do: %ExAgent.ModelProfile{supports_tools: true, supports_json_schema_output: true}

    def validate_resume(_, _, _, _), do: :ok

    def request(model, messages, settings, params) do
      send(model.owner, {:native_request, model.index})

      {:ok, response, next} =
        ExAgent.Models.Test.request(
          %ExAgent.Models.Test{script: model.script, index: model.index},
          messages,
          settings,
          params
        )

      {:ok, response, %{model | index: next.index}}
    end
  end

  defmodule NoResumeModel do
    @behaviour ExAgent.Model
    defstruct [:owner, index: 0]
    def model_name(_), do: "no-resume"
    def system(_), do: "custom"

    def request(model, _, _, _) do
      send(model.owner, :unsupported_model_io)
      {:ok, %Response{finish_reason: :stop, parts: [%Part.Text{content: "ordinary"}]}, model}
    end
  end

  defmodule FaultStore do
    def capabilities(_), do: %{continuation: :atomic, durability: :ephemeral}
    def load_record({table, _}, key), do: Store.ETS.load_record(table, key)

    def scan_records({table, _}, namespace, query),
      do: Store.ETS.scan_records(table, namespace, query)

    def transition({table, fault}, key, revision, command) do
      mode =
        Agent.get_and_update(fault, fn
          {op, mode} = fault ->
            matches =
              command["operation"] == op or
                (op == :tool_outcome and
                   command["operation"] == "outcome" and
                   String.starts_with?(command["payload"]["effect_id"], "tool-"))

            if matches, do: {mode, :ok}, else: {:ok, fault}

          :ok ->
            {:ok, :ok}
        end)

      case mode do
        :before ->
          {:error, :save_failed}

        :after ->
          {:ok, _} = Store.ETS.transition(table, key, revision, command)
          {:error, :ack_lost}

        :replay ->
          {:ok, _} = Store.ETS.transition(table, key, revision, command)
          Store.ETS.transition(table, key, revision, command)

        :read_after_cancel ->
          {:ok, committed} = Store.ETS.transition(table, key, revision, command)

          cancel = %{
            "record_id" => command["record_id"],
            "operation" => "cancel",
            "operation_id" => "operator-stop",
            "actor_id" => "operator",
            "payload" => %{}
          }

          {:ok, later} = Store.ETS.transition(table, key, committed.record["revision"], cancel)
          {:ok, %{committed | record: later.record}}

        :ok ->
          Store.ETS.transition(table, key, revision, command)
      end
    end
  end

  setup do
    start_supervised!({Store.ETS, name: __MODULE__})
    %{store: Store.scoped({Store.ETS, __MODULE__}, "runtime")}
  end

  test "invalid static tool definitions leave a durable conversation intact", %{store: store} do
    owner = self()
    agent = agent(owner)
    [tool] = agent.tools

    model = %ExAgent.Models.Test{
      script: [
        fn _, _ ->
          send(owner, :model_first)
          "done"
        end
      ]
    }

    agent = %{agent | model: model}

    for {id, tools, existing?} <- [
          {"invalid-schema", [%{tool | parameters_json_schema: %{"type" => "invalid"}}], false},
          {"duplicate-name", [tool, tool], true}
        ] do
      opts = [continuation: %{config(store) | id: id}]

      if existing? do
        assert {:ok, %{status: :succeeded}} = ExAgent.run(agent, "initial", opts)
        assert_received :model_first
      end

      before = Continuation.get(store, id, diagnostics: true)

      if existing?,
        do: assert({:ok, %{status: :completed}} = before),
        else: assert(before == {:error, :not_found})

      assert {:error,
              %ExAgent.RunError{reason: reason, partial: %{request_count: 0, run_step: 0}}} =
               ExAgent.run(%{agent | tools: tools}, "invalid definition", opts)

      case id do
        "invalid-schema" -> assert {:invalid_tool_schema, _, [_ | _]} = reason
        "duplicate-name" -> assert reason == {:duplicate_tool_name, "effect"}
      end

      assert Continuation.get(store, id, diagnostics: true) == before
      refute_received :model_first
      refute_received :effect

      assert {:ok, %{status: :succeeded, output: "done"}} = ExAgent.run(agent, "corrected", opts)
      assert_received :model_first
      refute_received :model_first
    end
  end

  test "invalid UTF-8 in the prompt returns a run error before creating a continuation", %{
    store: store
  } do
    config = config(store)

    assert {:error,
            %ExAgent.RunError{
              reason: :invalid_prompt,
              partial: %{request_count: 0, tool_calls: 0, messages: []}
            }} =
             ExAgent.run(agent(self()), <<"note ", 255>>, continuation: config)

    assert {:error, :not_found} = Continuation.get(store, config.id)
    refute_received :model_first
    refute_received :effect
  end

  test "an invalid tool call ID never reaches the continuation writer as model output", %{
    store: store
  } do
    owner = self()
    call = %Part.ToolCall{tool_name: "write", tool_call_id: <<"bad-", 255>>, args: %{}}
    model = %ExAgent.Models.Test{script: [%Response{finish_reason: :tool_calls, parts: [call]}]}

    tool =
      Tool.new(
        name: "write",
        call: fn _, _ ->
          send(owner, :effect)
          "saved"
        end
      )

    config = config(store)

    assert {:error,
            %ExAgent.RunError{
              reason: :invalid_tool_call_id,
              partial: %{request_count: 1, tool_calls: 0}
            }} = ExAgent.run(ExAgent.new(model: model, tools: [tool]), "go", continuation: config)

    assert {:ok, %{record: record}} = Continuation.get(store, config.id, diagnostics: true)
    assert [%{"intent" => %{"kind" => "model"}}] = Map.values(record["execution"]["effects"])
    refute_received :effect
  end

  test "nonportable durable model responses fail before tools run", %{store: store} do
    owner = self()
    call = %Part.ToolCall{tool_name: "write", tool_call_id: "write-1", args: %{}}

    tool =
      Tool.new(
        name: "write",
        call: fn _, _ ->
          send(owner, :effect)
          "saved"
        end
      )

    for {id, parts, caps} <- [
          {"text", [%Part.Text{content: <<"bad text", 255>>}, call], []},
          {"metadata", [%Part.Text{content: "ok", metadata: %{"pid" => owner}}, call], []},
          {"hook", [%Part.Text{content: "ok"}, call], [%InvalidResponseText{}]},
          {"duplicate-keys", [%{call | args: %{"value" => 1, :value => 2}}], []},
          {"atom-value", [%{call | args: %{"value" => :private}}], []}
        ] do
      config = %{config(store) | id: id}

      response =
        %Response{
          finish_reason: :tool_calls,
          parts: parts,
          usage: %ExAgent.Message.Usage{input_tokens: 2, output_tokens: 3}
        }

      model = %ExAgent.Models.Test{script: [response, "done"]}
      agent = ExAgent.new(model: model, tools: [tool], capabilities: caps)

      assert {:error,
              %ExAgent.RunError{
                reason: :invalid_checkpoint_response,
                partial: partial
              }} = ExAgent.run(agent, "go", continuation: config)

      assert partial.request_count == 1
      assert partial.tool_calls == 0
      assert %{input_tokens: 2, output_tokens: 3} = partial.usage
      assert [%ExAgent.Message.Request{}] = partial.messages

      assert %Response{parts: [], payload_omitted: %{"boundary" => "checkpoint"}} =
               partial.pending_response

      assert {:ok, %{status: :executing, record: record}} =
               Continuation.get(store, id, diagnostics: true)

      assert [%{"intent" => %{"kind" => "model"}, "outcome" => nil}] =
               Map.values(record["execution"]["effects"])

      refute_received :effect
    end

    model = %ExAgent.Models.Test{
      script: [
        ExAgent.Message.new_response([%Part.Text{content: "注文"}, call],
          finish_reason: :tool_calls
        ),
        "done"
      ]
    }

    config = %{config(store) | id: "portable"}

    assert {:ok, %{output: "done", request_count: 2, tool_calls: 1}} =
             ExAgent.run(ExAgent.new(model: model, tools: [tool]), "go", continuation: config)

    assert {:ok, %{status: :completed}} = Continuation.get(store, config.id)
    assert_received :effect
    refute_received :effect
  end

  test "portable malformed argument text can still be retried in a continuation", %{store: store} do
    owner = self()
    call = %Part.ToolCall{tool_name: "write", tool_call_id: "write-1", args: %{}}

    tool =
      Tool.new(
        name: "write",
        call: fn _, _ ->
          send(owner, :effect)
          "saved"
        end
      )

    model =
      %ExAgent.Models.Test{
        script: [
          {:tool_calls, [%{call | args: "{"}]},
          {:tool_calls, [call]},
          "done"
        ]
      }

    config = config(store)

    assert {:ok, %{output: "done", request_count: 3, messages: messages}} =
             ExAgent.run(ExAgent.new(model: model, tools: [tool]), "go", continuation: config)

    assert [%Part.ToolReturn{tool_call_id: "write-1", status: :validation_error}] =
             for(
               %ExAgent.Message.Request{parts: parts} <- messages,
               %Part.ToolReturn{status: :validation_error} = part <- parts,
               do: part
             )

    assert {:ok, %{status: :completed}} = Continuation.get(store, config.id)
    assert_received :effect
    refute_received :effect
  end

  test "duplicate JSON keys trigger correction before requesting approval", %{store: store} do
    owner = self()
    agent = agent(owner)

    call = %Part.ToolCall{
      tool_name: "effect",
      tool_call_id: "call",
      args: ~S({"value":1,"\u0076alue":2})
    }

    model = %ExAgent.Models.Test{script: [{:tool_calls, [call]}, "done"]}
    cfg = config(store)

    assert {:ok, %{status: :succeeded, request_count: 2, messages: messages}} =
             ExAgent.run(%{agent | model: model}, "go",
               continuation: cfg,
               permissions: Permissions.new!(default: :ask)
             )

    assert [%Part.ToolReturn{status: :validation_error, content: content}] =
             for(%Part.ToolReturn{} = part <- ExAgent.Message.parts(messages), do: part)

    assert content =~ ~s("keyword":"uniqueKeys")
    assert {:ok, %{status: :completed}} = Continuation.get(store, cfg.id)
    assert {:ok, []} = Continuation.pending(store, cfg.id)
    refute_received :effect
  end

  test "an invalid usage limit rejects a run before model, tool or record creation", %{
    store: store
  } do
    agent = agent(self())
    limits = %UsageLimits{request_limit: -1}

    for opts <- [[], [continuation: config(store)]] do
      for run <- [&ExAgent.run/3, &ExAgent.run_stream/3] do
        assert_raise ArgumentError, ~r/invalid run option :usage_limits/, fn ->
          run.(agent, "synthetic", Keyword.put(opts, :usage_limits, limits))
        end
      end

      assert {:error, :not_found} = Continuation.get(store, "conversation")
      refute_received :model_first
      refute_received :effect
    end
  end

  test "an invalid resume limit leaves the approved record ready", %{store: store} do
    agent = agent(self())
    opts = [continuation: config(store), permissions: Permissions.new!(default: :ask)]

    assert {:ok, %{status: :paused, continuation: reference}} =
             ExAgent.run(agent, "synthetic", opts)

    assert_received :model_first
    assert {:ok, %{record: pending}} = Continuation.get(store, "conversation", diagnostics: true)
    reference = approve(store, pending, reference)
    assert {:ok, ready} = Store.load_record(store, :agent, "conversation")

    for resume <- [&ExAgent.resume/3, &ExAgent.resume_stream/3] do
      assert_raise ArgumentError, ~r/invalid run option :usage_limits/, fn ->
        resume.(
          agent,
          reference,
          Keyword.put(opts, :usage_limits, %UsageLimits{tool_calls_limit: -1})
        )
      end
    end

    assert {:ok, ^ready} = Store.load_record(store, :agent, "conversation")
    refute_received :model_second
    refute_received :effect

    assert {:ok, %{status: :succeeded}} = ExAgent.resume(agent, reference, opts)
    assert_received :effect
    refute_received :effect
  end

  for {surface, saved, offered} <- [{:direct, 1, 4}, {:stream, 4, 1}] do
    @resume_surface surface
    @saved_cap saved
    @offered_cap offered

    test "a #{@resume_surface} resume keeps the narrower of the saved and offered caps", %{
      store: store
    } do
      agent = agent(self())
      opts = [continuation: config(store), permissions: Permissions.new!(default: :ask)]

      assert {:ok, %{status: :paused, continuation: reference}} =
               ExAgent.run(
                 agent,
                 "go",
                 opts ++ [usage_limits: %UsageLimits{request_limit: @saved_cap}]
               )

      assert_received :model_first
      assert {:ok, %{record: record}} = Continuation.get(store, reference.id, diagnostics: true)
      reference = approve(store, record, reference)
      opts = opts ++ [usage_limits: %UsageLimits{request_limit: @offered_cap}]

      result =
        case @resume_surface do
          :direct -> ExAgent.resume(agent, reference, opts)
          :stream -> agent |> ExAgent.resume_stream(reference, opts) |> Enum.at(-1)
        end

      assert {:error,
              %ExAgent.RunError{
                reason: {:usage_limit_exceeded, :requests, 1},
                partial: %{request_count: 1, tool_calls: 1}
              }} = result

      assert_received :effect
      refute_received :effect
      refute_received :model_second
    end
  end

  test "queue redelivery sends an expired claim to host recovery without new work", %{
    store: store
  } do
    owner = self()
    agent = agent(owner)
    [tool] = agent.tools

    in_flight = fn _, _ ->
      send(owner, :effect)

      receive do
        :release -> "done"
      end
    end

    agent = %{agent | tools: [%{tool | call: in_flight}]}
    cfg = %{config(store) | lease_ms: 600}
    dispatch = fn -> ExAgent.Examples.ContinuationJob.dispatch(agent, "submit", cfg) end

    {worker, monitor} = spawn_monitor(dispatch)
    on_exit(fn -> if Process.alive?(worker), do: Process.exit(worker, :kill) end)
    assert_receive :model_first, 2000
    assert_receive :effect, 2000
    assert {:error, :attempt_in_progress} = dispatch.()
    Process.exit(worker, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^worker, :killed}, 2000

    assert {:ok, %{status: :executing, record: record}} =
             Continuation.get(store, cfg.id, diagnostics: true)

    wait_until(record["execution"]["lease_until"])
    assert {:error, :host_recovery_required} = dispatch.()

    assert {:ok, %{status: :executing, record: ^record}} =
             Continuation.get(store, cfg.id, diagnostics: true)

    refute_received :model_first
    refute_received :model_second
    refute_received :effect
  end

  test "a durable tool can request corrected input", %{store: store} do
    owner = self()

    lookup =
      Tool.new(
        name: "lookup",
        call: fn
          _, %{"code" => "old"} ->
            {:retry, "choose B"}

          _, %{"code" => "B"} ->
            send(owner, :lookup_completed)
            "found"
        end
      )

    call = fn code ->
      {:tool_calls,
       [%Part.ToolCall{tool_name: "lookup", tool_call_id: code, args: %{"code" => code}}]}
    end

    correct = fn messages, _ ->
      [%Part.ToolReturn{status: :validation_error, content: "choose B"}] =
        for %Part.ToolReturn{} = part <- ExAgent.Message.parts(messages), do: part

      call.("B")
    end

    agent =
      ExAgent.new(
        model: %ExAgent.Models.Test{script: [call.("old"), correct, "done"]},
        tools: [lookup]
      )

    assert {:ok, %{output: "done", request_count: 3}} =
             ExAgent.run(agent, "go", continuation: config(store))

    assert {:ok, %{status: :completed}} = Continuation.get(store, "conversation")
    assert_received :lookup_completed
    refute_received :lookup_completed
  end

  test "invalid durable deadlines fail before creating a record or calling the model", %{
    store: store
  } do
    agent = agent(self())

    assert_raise ArgumentError, @invalid_deadline, fn ->
      ExAgent.run(agent, "synthetic", continuation: config(store), deadline: "10")
    end

    for {opts, reason} <- invalid_deadlines(config(store)) do
      assert {:error, %ExAgent.RunError{reason: ^reason, partial: %{request_count: 0}}} =
               ExAgent.run(agent, "synthetic", opts)

      assert {:error, :not_found} = Continuation.get(store, "conversation")
      refute_received :model_first
      refute_received :effect
    end
  end

  test "invalid deadlines leave an approved continuation ready for a valid resume", %{
    store: store
  } do
    agent = agent(self())
    config = config(store)
    opts = [continuation: config, permissions: Permissions.new!(default: :ask)]

    assert {:ok, %{status: :paused, continuation: reference}} =
             ExAgent.run(agent, "synthetic", opts)

    assert_receive :model_first
    assert {:ok, %{record: pending}} = Continuation.get(store, "conversation", diagnostics: true)
    reference = approve(store, pending, reference)
    assert {:ok, ready} = Store.load_record(store, :agent, "conversation")

    assert_raise ArgumentError, @invalid_deadline, fn ->
      ExAgent.resume(agent, reference, Keyword.put(opts, :deadline, "10"))
    end

    for {invalid, reason} <- invalid_deadlines(config) do
      assert {:error, %ExAgent.RunError{reason: ^reason}} =
               ExAgent.resume(agent, reference, Keyword.merge(opts, invalid))

      assert {:ok, ^ready} = Store.load_record(store, :agent, "conversation")
      refute_received :model_second
      refute_received :effect
    end

    assert {:ok, %{status: :succeeded}} = ExAgent.resume(agent, reference, opts)
    assert_received :effect
    refute_received :effect
  end

  test "invalid run options are rejected before execution or resumption", %{store: store} do
    agent = agent(self())
    opts = [continuation: config(store), permissions: Permissions.new!(default: :ask)]

    assert {:ok, %{status: :paused, continuation: reference}} =
             ExAgent.run(agent, "prepare", opts)

    assert_received :model_first
    assert {:ok, %{record: pending}} = Continuation.get(store, reference.id, diagnostics: true)
    reference = approve(store, pending, reference)

    assert {:ok, %{status: :approved, record: ready}} =
             Continuation.get(store, reference.id, diagnostics: true)

    allow = Permissions.new!(default: :allow)
    deny = Permissions.new!(default: :deny)
    config = Keyword.take(opts, [:continuation])

    cases = [
      {[{"deadline", "private value"}], "run options must be a keyword list"},
      {[permission: deny], "unknown or duplicate run options: [:permission]"},
      {[permissions: allow, permissions: deny],
       "unknown or duplicate run options: [:permissions]"},
      {[continuation_record: ready], "unknown or duplicate run options: [:continuation_record]"}
    ]

    for {invalid, message} <- cases,
        invoke <- [
          fn -> ExAgent.run(agent, "go", invalid) end,
          fn -> ExAgent.run_stream(agent, "go", invalid) end,
          fn -> ExAgent.resume(agent, reference, invalid ++ config) end,
          fn -> ExAgent.resume_stream(agent, reference, invalid ++ config) end
        ] do
      assert_raise ArgumentError, message, invoke

      assert {:ok, %{status: :approved, record: ^ready}} =
               Continuation.get(store, reference.id, diagnostics: true)

      refute_received :model_first
      refute_received :model_second
      refute_received :effect
    end

    assert {:ok, %{status: :succeeded}} = ExAgent.resume(agent, reference, opts)
    assert_received :model_second
    assert_received :effect
    refute_received :effect
  end

  # A malformed :deadline is a static run option; a stored deadline that does
  # not parse is a continuation configuration fact checked by its writer.
  defp invalid_deadlines(config) do
    [
      {[
         continuation: %{config | deadline_at: "bad"},
         deadline: System.monotonic_time(:millisecond) + 60_000
       ], :invalid_continuation_configuration}
    ]
  end

  test "resuming preserves scalar JSON results without rerunning the lookup",
       %{store: store} do
    owner = self()

    call = fn name ->
      {:tool_calls, [%Part.ToolCall{tool_name: name, tool_call_id: name, args: %{}}]}
    end

    for {id, value, expected} <- [
          {"null-result", nil, nil},
          {"string-result", "nil", "nil"},
          {"atom-result", :settled, "settled"}
        ] do
      config = %{config(store) | id: id}
      opts = [continuation: config, permissions: Permissions.new!(rules: [{"confirm", :ask}])]

      lookup =
        Tool.new(
          name: "lookup",
          call: fn _, _ ->
            send(owner, {:lookup, id})
            {:ok, value}
          end
        )

      confirm = Tool.new(name: "confirm", call: fn _, _ -> "confirmed" end)

      finish = fn messages, _ ->
        [result] =
          for m <- messages, %Part.ToolReturn{tool_name: "lookup", content: v} <- m.parts, do: v

        Jason.encode!(result)
      end

      agent =
        ExAgent.new(
          model: %ExAgent.Models.Test{script: [call.("lookup"), call.("confirm"), finish]},
          tools: [lookup, confirm]
        )

      assert {:ok, %{status: :paused}} = ExAgent.run(agent, "look up", opts)
      assert_received {:lookup, ^id}
      assert {:ok, [approval]} = Continuation.pending(store, id)

      assert {:ok, %{continuation: ref}} =
               Continuation.decide(store, approval, :approve,
                 actor: :host,
                 authorize: fn :host, :approve, _ -> {:ok, "human"} end
               )

      assert {:ok, %{status: :succeeded, output: output}} = ExAgent.resume(agent, ref, opts)
      assert Jason.decode!(output) === expected
      refute_received {:lookup, ^id}
    end
  end

  test "a paused union binds its named branches and resumes into the selected struct", %{
    store: store
  } do
    base = agent(self())
    [first, _] = base.model.script

    final =
      {:tool_calls,
       [%Part.ToolCall{tool_name: "count", args: %{"count" => 7}, tool_call_id: "final"}]}

    model = %{base.model | script: [first, final]}

    build = fn name ->
      ExAgent.new(
        model: model,
        tools: base.tools,
        output: [ExAgent.Output.tool(TypedOutput, name: name), :text]
      )
    end

    opts = [continuation: config(store), permissions: Permissions.new!(default: :ask)]

    assert {:ok, %ExAgent.Result{status: :paused, continuation: reference}} =
             ExAgent.run(build.("count"), "ask", opts)

    {:ok, %{record: record}} = Continuation.get(store, "conversation", diagnostics: true)
    reference = approve(store, record, reference)

    assert {:error, %ExAgent.RunError{reason: :continuation_output_changed}} =
             ExAgent.resume(build.("renamed"), reference, opts)

    assert {:ok, %ExAgent.Result{output_name: "count", output: %TypedOutput{count: 7}}} =
             ExAgent.resume(build.("count"), reference, opts)

    assert_received :effect
    refute_received :effect
  end

  test "root pause releases its processes and resume restores model cursor and exact accounting",
       %{store: store} do
    owner = self()
    agent = agent(owner)
    config = config(store)
    opts = [continuation: config, permissions: Permissions.new!(default: :ask)]
    task = Task.async(fn -> ExAgent.run(agent, "synthetic", opts) end)
    assert {:ok, paused} = Task.await(task)
    assert paused.status == :paused
    assert paused.output == nil
    assert paused.request_count == 1
    assert paused.tool_calls == 1
    assert_receive :model_first
    refute_receive :effect
    refute Process.alive?(task.pid)

    assert {:ok, %{status: :pending, record: record}} =
             Continuation.get(store, "conversation", diagnostics: true)

    assert record["execution"]["progress"]["runtime"]["frame_version"] == 3
    assert record["execution"]["progress"]["runtime"]["scope"]["scope_version"] == 2
    assert record["execution"]["owner_id"] == nil
    refute Jason.encode!(record) =~ "#PID"
    reference = approve(store, record, paused.continuation)
    assert {:ok, result} = ExAgent.resume(agent, reference, opts)
    assert result.status == :succeeded
    assert result.output == "done"
    assert result.run_id == paused.run_id
    assert is_binary(paused.attempt_id) and is_binary(result.attempt_id)
    assert result.attempt_id != paused.attempt_id
    assert result.request_count == 2
    assert result.tool_calls == 1
    assert_receive :effect
    assert_receive :model_second
    refute_receive :model_first
    refute_receive :effect
    assert {:ok, %{status: :completed}} = Continuation.get(store, "conversation")
  end

  test "losing the first quota ACK leaves no model intent or counted request", %{store: store} do
    owner = self()
    # The clock runs in the quota server. Hold the dispatch reply after it
    # consumes the reservation, then kill that exact server incarnation.
    clock = fn ->
      if Process.get(:reserved) do
        send(owner, {:awaiting_quota_ack, self()})

        receive do
          :release -> :ok
        end
      end

      Process.put(:reserved, true)
      0
    end

    name = __MODULE__.InterruptedQuota

    pid =
      start_supervised!(
        {ExAgent.RateLimiter, name: name, limits: %{"test" => [rpm: 1]}, clock: clock}
      )

    agent = %{agent(owner) | rate_limiter: name}
    task = Task.async(fn -> ExAgent.run(agent, "go", continuation: config(store)) end)
    assert_receive {:awaiting_quota_ack, ^pid}, 5_000
    Process.exit(pid, :kill)

    assert {:error, %{reason: :rate_limiter_unavailable, partial: %{request_count: 0}}} =
             Task.await(task)

    refute_received :model_first
    assert {:ok, record} = Store.load_record(store, :agent, "conversation")
    assert record["execution"]["effects"] == %{}
  end

  test "a resumed run waits before journaling the next model intent", %{store: store} do
    owner = self()
    clock = :atomics.new(1, [])
    name = __MODULE__.Quota

    start_supervised!(
      {ExAgent.RateLimiter,
       name: name, limits: %{"test" => [rpm: 1]}, clock: fn -> :atomics.get(clock, 1) end}
    )

    ref = :telemetry_test.attach_event_handlers(self(), [[:exagent, :rate_limiter, :wait]])
    agent = %{agent(owner) | rate_limiter: name}
    opts = [continuation: config(store), permissions: Permissions.new!(default: :ask)]
    assert {:ok, %{status: :paused} = paused} = ExAgent.run(agent, "synthetic", opts)
    assert {:ok, %{record: record}} = Continuation.get(store, "conversation", diagnostics: true)
    reference = approve(store, record, paused.continuation)
    :atomics.put(clock, 1, 59_000)
    resumed = Task.async(fn -> ExAgent.resume(agent, reference, opts) end)
    assert_receive {[:exagent, :rate_limiter, :wait], ^ref, _, %{key: "test"}}
    assert_receive :effect
    refute_received :model_second
    assert {:ok, %{record: waiting}} = Continuation.get(store, "conversation", diagnostics: true)
    refute Jason.encode!(waiting) =~ inspect(name)

    assert [confirmed] =
             for({_, e} <- waiting["execution"]["effects"], e["intent"]["kind"] == "model", do: e)

    assert confirmed["outcome"]
    :atomics.put(clock, 1, 60_000)
    send(name, :tick)
    assert {:ok, %{request_count: 2, output: "done"}} = Task.await(resumed)
    assert_receive :model_second
    refute_received :effect
  end

  test "a refusal before Frame3's first intent cannot replay host preparation",
       %{store: store} do
    name = __MODULE__.FirstRequestQuota
    start_supervised!({ExAgent.RateLimiter, name: name, limits: %{"test" => [tpm: 1]}})
    agent = %{agent(self()) | rate_limiter: name, capabilities: [%RequestEffect{owner: self()}]}
    opts = [continuation: config(store)]

    assert {:error, %{reason: {:rate_limited, "test", :infinity}, partial: partial}} =
             ExAgent.run(agent, "save", opts)

    assert partial.request_count == 0
    assert_received :request_hook

    assert {:ok, %{status: :claimed, record: record}} =
             Continuation.get(store, "conversation", diagnostics: true)

    assert record["revision"] == partial.continuation.revision
    assert record["execution"]["effects"] == %{}
    refute_received :model_first
    :ok = stop_supervised(name)
    start_supervised!({ExAgent.RateLimiter, name: name, limits: %{"test" => [tpm: 100_000]}})

    assert {:error, %{reason: {:continuation_not_ready, :claimed}}} =
             ExAgent.resume(agent, partial.continuation, opts)

    refute_received :request_hook
    refute_received :model_first
    refute_received :effect
  end

  test "an agent with an earlier effect cannot rewind to its initial request", %{store: store} do
    agent = %{agent(self()) | usage_limits: %ExAgent.UsageLimits{request_limit: 1}}

    assert {:error, %{reason: {:usage_limit_exceeded, :requests, 1}}} =
             ExAgent.run(agent, "save", continuation: config(store))

    assert_received :model_first
    assert_received :effect
    refute_received :model_second

    assert {:ok, %{status: :claimed, record: record}} =
             Continuation.get(store, "conversation", diagnostics: true)

    execution = record["execution"]
    payload = Map.take(execution, ~w(owner_id attempt_id fence))

    command =
      ExAgent.Continuation.Checkpoint.runtime_command(
        record["record_id"],
        "release_claim",
        payload
      )

    assert {:error, :invalid_transition} =
             Store.transition(store, :agent, "conversation", record["revision"], command)

    assert {:ok, ^record} = Store.load_record(store, :agent, "conversation")
  end

  test "an unscored eval identifies the attempt that paused for approval", %{store: store} do
    alias ExAgent.Eval
    agent = agent(self())
    ordinary = ExAgent.new(model: %ExAgent.Models.Test{label: "done"})

    target = fn
      "review", opts -> ExAgent.run(agent, "review", opts)
      "finish", opts -> ExAgent.run(ordinary, "finish", opts)
    end

    opts = [continuation: config(store), permissions: Permissions.new!(default: :ask)]
    cases = [Eval.Case.new("approval", "review", run_opts: opts), Eval.Case.new("text", "finish")]
    report = Eval.run(target, cases)

    assert report.summary.pass_rate == 0.0
    assert report.summary.grading_coverage == %{scored: 0, total: 2}
    assert report.summary.paused_runs == 1
    assert Enum.map(report.results, & &1.run_status) == [:paused, :succeeded]
    assert Eval.Report.format(report) =~ "approval #1"
    [paused, finished] = report.results
    assert paused.continuation_id == "conversation"
    assert finished.continuation_id == nil
    assert {:ok, [_approval]} = Continuation.pending(store, paused.continuation_id)
    refute_received :effect
  end

  test "a background agent awaiting approval leaves a pending continuation and reports no final output",
       %{store: store} do
    owner = self()
    agent = agent(owner)
    jobs = start_supervised!(Jobs)
    opts = [continuation: config(store), permissions: Permissions.new!(default: :ask)]

    child =
      Jobs.agent_tool(
        jobs: jobs,
        name: "background_agent",
        description: "Run the child",
        agent: agent,
        run_opts: opts,
        notify: fn job, _ctx -> send(owner, {:finished, job}) end
      )

    %{"job_id" => id} = child.call.(%ExAgent.RunContext{}, %{"prompt" => "review"})

    assert_receive {:finished,
                    %Jobs.Job{id: ^id, status: :failed, result: nil, error: error} = job},
                   2_000

    assert error =~ "paused for approval"
    refute Jobs.notification(job) =~ error
    assert {:ok, ^job} = Jobs.status(jobs, id)
    [status_tool | _] = Jobs.tools(jobs)
    assert %{"status" => "failed", "error" => ^error} = status_tool.call.(%{"job_id" => id})
    assert {:ok, %{status: :pending}} = Continuation.get(store, "conversation")
    assert_received :model_first
    refute_received :effect

    assert {:ok, [request]} = Continuation.pending(store, "conversation")

    assert {:ok, %{continuation: reference}} =
             Continuation.decide(store, request, :approve,
               actor: :trusted,
               authorize: fn :trusted, :approve, _ -> {:ok, "human"} end
             )

    assert {:ok, %{status: :succeeded, output: "done"}} = ExAgent.resume(agent, reference, opts)
    assert_received :effect
    refute_received :effect
    assert {:ok, ^job} = Jobs.status(jobs, id)
  end

  test "scope2 graph corruption and root1 downcast reject before host rehydration", %{
    store: store
  } do
    owner = self()
    opts = [continuation: config(store), permissions: Permissions.new!(default: :ask)]
    {:ok, paused} = ExAgent.run(agent(owner), "synthetic", opts)
    assert_receive :model_first
    {:ok, %{record: pending}} = Continuation.get(store, "conversation", diagnostics: true)
    reference = approve(store, pending, paused.continuation)
    {:ok, %{record: record}} = Continuation.get(store, "conversation", diagnostics: true)
    scope = record["execution"]["progress"]["runtime"]["scope"]
    [operation] = scope["operations"]
    root = scope["root_run_id"]
    path = ["execution", "progress", "runtime"]

    broken_scopes = [
      put_in(scope, ["nodes", root, "parent_run_id"], root),
      put_in(scope, ["nodes", root, "parent_run_id"], "absent"),
      put_in(scope, ["nodes", root, "requests"], 0),
      Map.put(scope, "operations", [operation, operation]),
      Map.put(scope, "operations", [Map.put(operation, "ancestors", %{})]),
      Map.put(scope, "batches", scope["batches"] ++ scope["batches"])
    ]

    corruptions =
      Enum.map(broken_scopes, &put_in(record, path ++ ["scope"], &1)) ++
        [put_in(record, path ++ ["frame_version"], 1)]

    codec = config(store).model_codec

    watched =
      put_in(opts, [:continuation, :model_codec, :load], fn model, data ->
        send(owner, :rehydrated)
        codec.load.(model, data)
      end)

    for corrupt <- corruptions do
      import_record(store, corrupt)

      assert {:error, %{reason: :invalid_continuation_frame}} =
               ExAgent.resume(agent(owner), reference, watched)

      refute_receive :rehydrated
      refute_receive :effect
      refute_receive :model_second
    end

    import_record(store, record)
    assert {:ok, %{status: :succeeded}} = ExAgent.resume(agent(owner), reference, watched)
    assert_receive :rehydrated
    assert_receive :effect
    assert_receive :model_second
  end

  test "definition or effective schema change cannot spend a persisted approval", %{store: store} do
    agent = agent(self())
    opts = [continuation: config(store), permissions: Permissions.new!(default: :ask)]
    {:ok, paused} = ExAgent.run(agent, "synthetic", opts)
    {:ok, %{record: record}} = Continuation.get(store, "conversation", diagnostics: true)
    reference = approve(store, record, paused.continuation)
    changed = put_in(opts, [:continuation, :definition, "version"], "2")

    assert {:error, %{reason: :continuation_definition_changed}} =
             ExAgent.resume(agent, reference, changed)

    tool = hd(agent.tools)

    modified = %{
      agent
      | tools: [%{tool | parameters_json_schema: %{"type" => "object", "required" => ["new"]}}]
    }

    assert {:error, %{reason: :continuation_tools_changed}} =
             ExAgent.resume(modified, reference, opts)

    refute_receive :effect

    assert {:ok, %{status: :approved, record: after_record}} =
             Continuation.get(store, "conversation", diagnostics: true)

    assert after_record["revision"] == reference.revision
  end

  test "stream pause is terminal and continuation is a new lazy stream", %{store: store} do
    agent = agent(self())
    opts = [continuation: config(store), permissions: Permissions.new!(default: :ask)]
    stream = ExAgent.run_stream(agent, "synthetic", opts)
    refute_receive :model_first

    # The pause finishes its step before the terminal; the call awaiting
    # approval neither starts nor finishes in this attempt.
    assert [
             {:run_started, %{run_id: run_id, attempt_id: attempt_id}},
             {:run_step_started, %{step: 1}},
             {:model_response, %{step: 1}},
             {:approval_requested, %{continuation: requested}},
             {:run_step_finished, %{step: 1, outcome: :paused}},
             {:result, %{status: :paused} = paused}
           ] = Enum.to_list(stream)

    assert {run_id, attempt_id, requested} ==
             {paused.run_id, paused.attempt_id, paused.continuation}

    {:ok, %{record: r}} = Continuation.get(store, "conversation", diagnostics: true)
    reference = approve(store, r, paused.continuation)
    assert {:ok, approved} = Continuation.get(store, "conversation", diagnostics: true)

    for unusable <- [nil, paused.continuation] do
      assert [{:error, %ExAgent.RunError{reason: :continuation_conflict}}] =
               Enum.to_list(ExAgent.resume_stream(agent, unusable, opts))
    end

    assert {:ok, ^approved} = Continuation.get(store, "conversation", diagnostics: true)
    next = ExAgent.resume_stream(agent, reference, opts)
    refute_receive :effect
    events = Enum.to_list(next)

    assert [{:result, %{status: :succeeded, output: "done"}}] =
             Enum.filter(events, &match?({:result, _}, &1))

    # A new attempt of the same run executes the approved call once.
    assert [{:run_started, %{run_id: ^run_id, attempt_id: resumed}} | _] = events
    assert resumed != attempt_id

    assert [_] =
             for({:tool_call_started, %{call: %{tool_name: "effect"}}} <- events, do: :started)

    assert [%{status: :succeeded}] =
             for({:tool_call_finished, %{return: return}} <- events, do: return)

    assert_receive :effect
    refute_receive :effect
  end

  test "C7 retains an argument rule and its approval evidence across a new attempt", %{
    store: store
  } do
    owner = self()
    safe = %{"command" => "git status"}
    blocked = %{"command" => "rm -rf /tmp/example"}
    call = &{:tool_calls, [%Part.ToolCall{tool_name: "shell", tool_call_id: &1, args: &2}]}

    shell =
      Tool.new(
        name: "shell",
        call: fn _, args ->
          send(owner, {:shell, args})
          "done"
        end
      )

    agent =
      ExAgent.new(
        model: %ExAgent.Models.Test{
          script: [call.("review", safe), call.("deny", blocked), "done"]
        },
        tools: [shell]
      )

    permissions =
      Permissions.new!(rules: [{"shell", :deny}, {"shell", :ask, args: %{"command" => "git *"}}])

    opts = [continuation: config(store)]

    events = ExAgent.run_stream(agent, "go", [permissions: permissions] ++ opts) |> Enum.to_list()
    assert {:result, %{status: :paused}} = List.last(events)
    assert {:ok, [request]} = Continuation.pending(store, "conversation")
    assert %{args: ^safe, permission_rule: "rule-2-" <> _ = rule} = request
    assert {:ask, ^rule} = Permissions.match_rule(permissions, "shell", safe)

    assert Enum.any?(events, fn
             {:approval_requested, %{pending: [%{permission_rule: ^rule}] = pending}} ->
               not String.contains?(inspect(pending), "git")

             _ ->
               false
           end)

    {:ok, record} = Store.load_record(store, :agent, "conversation")

    assert %{
             "version" => 2,
             "rules" => [_, %{"tool" => "shell", "args" => [[["command"], "git *"]]}]
           } =
             get_in(record, ~w(execution progress runtime permissions))

    assert {:ok, %{continuation: reference}} =
             Continuation.decide(store, request, :approve,
               actor: :host,
               authorize: fn :host, :approve, _ -> {:ok, "reviewer"} end
             )

    assert {:ok, %{output: "done"}} = ExAgent.resume(agent, reference, opts)
    assert_received {:shell, ^safe}
    refute_received {:shell, ^blocked}
  end

  test "a persisted reviewer edit must keep the winning argument rule", %{store: store} do
    owner = self()
    original = %{"method" => "GET"}

    tool =
      Tool.new(
        name: "http",
        call: fn _, args ->
          send(owner, {:executed, args})
          "ok"
        end
      )

    call = %Part.ToolCall{tool_name: "http", tool_call_id: "review", args: original}
    model = %ExAgent.Models.Test{script: [{:tool_calls, [call]}, "done"]}
    agent = ExAgent.new(model: model, tools: [tool])

    permissions =
      Permissions.new!(
        rules: [
          {"http", :deny},
          {"http", :ask, args: %{"method" => "G*"}},
          {"http", :ask, args: %{"method" => "POST"}}
        ]
      )

    opts = [continuation: config(store)]

    assert {:ok, %{status: :paused}} =
             ExAgent.run(agent, "go", [permissions: permissions] ++ opts)

    assert {:ok, [request]} = Continuation.pending(store, "conversation")
    assert {:ask, rule} = Permissions.match_rule(permissions, "http", original)
    assert request.permission_rule == rule

    for method <- ["POST", "DELETE"] do
      args = %{"method" => method}
      {_, effective} = Permissions.match_rule(permissions, "http", args)

      assert {:error, {:permission_rule_changed, %{permission_rule: ^effective}}} =
               Continuation.decide(store, request, {:approve, args: args},
                 tool: tool,
                 actor: :host,
                 authorize: fn :host, :edit, _ -> {:ok, "reviewer"} end
               )

      assert {:ok, %{status: :pending, revision: revision}} =
               Continuation.get(store, "conversation")

      assert revision == request.revision
      refute_received {:executed, _}
    end

    edited = %{"method" => "GET-ALTERNATE"}

    assert {:ok, %{continuation: reference}} =
             Continuation.decide(store, request, {:approve, args: edited},
               tool: tool,
               actor: :host,
               authorize: fn :host, :edit, %{permission_rule: ^rule, args: ^edited} ->
                 {:ok, "reviewer"}
               end
             )

    assert {:ok, result} = ExAgent.resume(agent, reference, opts)

    assert [%Part.ToolReturn{status: :succeeded}] =
             Enum.filter(ExAgent.Message.parts(result.messages), &is_struct(&1, Part.ToolReturn))

    assert_received {:executed, ^edited}
    refute_received {:executed, _}
  end

  test "a missing or incomplete resume reference cannot start a run", %{store: store} do
    agent = agent(self())
    opts = [continuation: config(store)]

    for invoke <- [&ExAgent.resume/3, &ExAgent.resume_stream/3] do
      assert_raise ArgumentError, "missing required run options: [:continuation]", fn ->
        invoke.(agent, nil, [])
      end
    end

    for {reference, options, reason} <- [
          {nil, opts, :continuation_conflict},
          {"conversation", opts, :continuation_conflict},
          {%{id: "conversation", revision: 1}, opts, :continuation_conflict},
          {%{id: "conversation", record_id: "record"}, opts, :continuation_conflict}
        ] do
      assert [{:error, %ExAgent.RunError{reason: ^reason, partial: %{request_count: 0}}}] =
               Enum.to_list(ExAgent.resume_stream(agent, reference, options))

      assert {:error, %ExAgent.RunError{reason: ^reason, partial: %{request_count: 0}}} =
               ExAgent.resume(agent, reference, options)
    end

    refute_received :model_first
    refute_received :effect
    assert {:error, :not_found} = Continuation.get(store, "conversation")
  end

  test "two resumers cross a restore barrier but only one dispatches", %{store: store} do
    owner = self()
    agent = agent(owner)
    cfg = config(store)
    opts = [continuation: cfg, permissions: Permissions.new!(default: :ask)]
    {:ok, paused} = ExAgent.run(agent, "synthetic", opts)
    {:ok, %{record: r}} = Continuation.get(store, "conversation", diagnostics: true)
    reference = approve(store, r, paused.continuation)
    load = cfg.model_codec.load

    cfg =
      put_in(cfg, [:model_codec, :load], fn model, data ->
        send(owner, {:loaded, self()})

        receive do
          :go -> load.(model, data)
        end
      end)

    tasks =
      for _ <- 1..2,
          do:
            Task.async(fn ->
              ExAgent.resume(agent, reference, Keyword.put(opts, :continuation, cfg))
            end)

    assert_receive {:loaded, a}
    assert_receive {:loaded, b}
    send(a, :go)
    send(b, :go)
    results = Enum.map(tasks, &Task.await/1)
    assert Enum.count(results, &match?({:ok, %{status: :succeeded}}, &1)) == 1
    assert Enum.count(results, &match?({:error, _}, &1)) == 1
    assert_receive :effect
    refute_receive :effect
  end

  test "current permission can deny a previously approved exact call", %{store: store} do
    agent = agent(self())
    opts = [continuation: config(store), permissions: Permissions.new!(default: :ask)]
    {:ok, paused} = ExAgent.run(agent, "synthetic", opts)
    {:ok, %{record: r}} = Continuation.get(store, "conversation", diagnostics: true)
    reference = approve(store, r, paused.continuation)

    assert {:ok, result} =
             ExAgent.resume(
               agent,
               reference,
               Keyword.put(opts, :permissions, Permissions.new!(default: :deny))
             )

    assert result.status == :succeeded
    refute_receive :effect

    assert Enum.any?(result.messages, fn
             %ExAgent.Message.Request{parts: parts} ->
               Enum.any?(parts, &match?(%Part.ToolReturn{status: :denied}, &1))

             _ ->
               false
           end)
  end

  test "failed pause save exposes exact data-only retry without another model/tool call", %{
    store: store
  } do
    for mode <- [:before, :after] do
      id = "conversation-#{mode}"
      {:ok, fault} = Agent.start_link(fn -> {"pause", mode} end)
      faulty = Store.scoped({FaultStore, {__MODULE__, fault}}, "runtime")
      cfg = %{config(faulty) | id: id}
      opts = [continuation: cfg, permissions: Permissions.new!(default: :ask)]
      base = agent(self())

      bound = %{
        base
        | model: %ExAgent.ContinuationBindingModel{
            script: base.model.script,
            binding: %{"mode" => "none"},
            observer: self()
          }
      }

      assert {:error, error} = ExAgent.run(bound, "synthetic", opts)
      token = error.partial.continuation_checkpoint
      assert is_map(token)
      assert token["command"]["operation"] == "pause"
      assert error.partial.status == :failed
      assert_receive :model_first
      refute_receive :effect
      assert drain_binding_calls() > 0

      assert token["command"]["payload"]["progress"]["runtime"]["model_binding"] == %{
               "mode" => "none"
             }

      assert {:ok, %{record: paused}} = Continuation.retry_checkpoint(store, token)
      assert paused["execution"]["state"] == "pending"

      assert {:ok, %{record: ^paused, replayed: true}} =
               Continuation.retry_checkpoint(store, token)

      refute_receive :model_first
      refute_receive :effect
      refute_receive :binding_called, 0
      Agent.stop(fault)
    end
  end

  test "confirmed sibling is not replayed when its pending batch sibling resumes", %{store: store} do
    owner = self()

    first =
      Tool.new(
        name: "first",
        parameters_json_schema: %{"type" => "object"},
        call: fn _, _ ->
          send(owner, :first_effect)
          {:ok, "first saved"}
        end
      )

    second =
      Tool.new(
        name: "second",
        parameters_json_schema: %{"type" => "object"},
        call: fn _, _ ->
          send(owner, :second_effect)
          {:ok, "second saved"}
        end
      )

    model = %ExAgent.Models.Test{
      script: [
        {:tool_calls,
         [
           %Part.ToolCall{tool_name: "first", tool_call_id: "a", args: %{}},
           %Part.ToolCall{tool_name: "second", tool_call_id: "b", args: %{}}
         ]},
        "done"
      ]
    }

    agent = ExAgent.new(model: model, tools: [first, second])

    opts = [
      continuation: config(store),
      permissions: Permissions.new!(default: :allow, rules: [{"second", :ask}])
    ]

    assert {:ok, %{status: :paused} = paused} = ExAgent.run(agent, "batch", opts)
    assert_receive :first_effect
    refute_receive :second_effect
    {:ok, %{record: r}} = Continuation.get(store, "conversation", diagnostics: true)
    assert map_size(r["execution"]["progress"]["runtime"]["outcomes"]) == 1
    ref = approve(store, r, paused.continuation)
    assert {:ok, result} = ExAgent.resume(agent, ref, opts)
    assert result.tool_calls == 2
    assert result.request_count == 2
    assert_receive :second_effect
    refute_receive :first_effect
    refute_receive :second_effect
  end

  test "a confirmed tool error survives a pause and is not reinvoked on resume", %{store: store} do
    owner = self()

    first =
      Tool.new(
        name: "first",
        max_retries: 0,
        parameters_json_schema: %{"type" => "object"},
        call: fn _, _ ->
          send(owner, :first_effect)
          {:tool_error, "first rejected"}
        end
      )

    second =
      Tool.new(
        name: "second",
        parameters_json_schema: %{"type" => "object"},
        call: fn _, _ -> {:ok, "second saved"} end
      )

    model = %ExAgent.Models.Test{
      script: [
        {:tool_calls,
         [
           %Part.ToolCall{tool_name: "first", tool_call_id: "a", args: %{}},
           %Part.ToolCall{tool_name: "second", tool_call_id: "b", args: %{}}
         ]},
        "done"
      ]
    }

    agent = ExAgent.new(model: model, tools: [first, second])

    opts = [
      continuation: config(store),
      permissions: Permissions.new!(default: :allow, rules: [{"second", :ask}])
    ]

    assert {:ok, %{status: :paused} = paused} = ExAgent.run(agent, "batch", opts)
    assert_receive :first_effect
    {:ok, %{record: r}} = Continuation.get(store, "conversation", diagnostics: true)
    ref = approve(store, r, paused.continuation)

    assert {:ok, %{status: :succeeded, output: "done"} = result} =
             ExAgent.resume(agent, ref, opts)

    refute_receive :first_effect

    assert %Part.ToolReturn{status: :tool_error, content: "first rejected"} =
             result.messages
             |> ExAgent.Message.parts()
             |> Enum.find(&match?(%Part.ToolReturn{tool_name: "first"}, &1))
  end

  test "owner death during an effect requires host reconciliation and never replays confirmed IO",
       %{store: store} do
    owner = self()
    {:ok, journal} = Agent.start_link(fn -> 0 end)

    tool =
      Tool.new(
        name: "effect",
        parameters_json_schema: %{"type" => "object"},
        call: fn _, _ ->
          Agent.update(journal, &(&1 + 1))
          send(owner, {:effect_entered, self()})

          receive do
            :finish -> {:ok, "saved"}
          end
        end
      )

    original = agent(owner)
    original = %{original | tools: [tool]}
    cfg = %{config(store) | active_time_limit_ms: nil, lease_ms: 500}
    opts = [continuation: cfg]
    {pid, monitor} = spawn_monitor(fn -> ExAgent.run(original, "crash", opts) end)
    assert_receive {:effect_entered, task}, 2_000
    task_monitor = Process.monitor(task)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^pid, :killed}
    assert_receive {:DOWN, ^task_monitor, :process, ^task, _}, 2_000
    {:ok, %{record: r}} = Continuation.get(store, "conversation", diagnostics: true)
    wait_until(r["execution"]["lease_until"])

    assert {:ok, %{record: uncertain}} =
             Continuation.recover(store, "conversation", administrative(r, "recover"))

    assert uncertain["execution"]["state"] == "uncertain"

    [{effect_id, _}] =
      Enum.filter(uncertain["execution"]["effects"], fn {_, e} ->
        e["intent"]["kind"] == "tool"
      end)

    assert {:ok, %{record: ready}} =
             Continuation.reconcile(
               store,
               "conversation",
               effect_id,
               %{"status" => "succeeded", "data" => "saved"},
               administrative(uncertain, "reconcile")
             )

    ref = Record.runtime_reference(ready, "conversation")
    assert {:ok, %{status: :succeeded}} = ExAgent.resume(original, ref, opts)
    assert Agent.get(journal, & &1) == 1
    Agent.stop(journal)
  end

  test "a stopped restored batch preserves confirmed tool returns within the history limit", %{
    store: store
  } do
    owner = self()
    history_limit = 4096

    for {id, receipt, stop_reason} <- [
          {"fits", "saved", :deadline_exceeded},
          {"overflows", String.duplicate("x", history_limit), :deadline_exceeded},
          {"final-step", "saved", {:max_steps_exceeded, 1}}
        ] do
      names = ["first", "receipt", "last"]

      calls =
        for name <- names, do: %Part.ToolCall{tool_name: name, tool_call_id: name, args: %{}}

      tools =
        for name <- names do
          Tool.new(
            name: name,
            parameters_json_schema: %{"type" => "object"},
            concurrency: :exclusive,
            call: fn _, _ ->
              send(owner, {:effect, name})
              if name == "receipt", do: {:unknown, :receipt_lost}, else: {:ok, "first saved"}
            end
          )
        end

      agent =
        ExAgent.new(model: %ExAgent.Models.Test{script: [{:tool_calls, calls}]}, tools: tools)

      config = %{config(store) | id: id}

      {config, resume_agent} =
        if id == "final-step" do
          {%{config | active_time_limit_ms: nil}, %{agent | max_steps: 1, on_max_steps: :final}}
        else
          {config, agent}
        end

      opts = [continuation: config]

      assert {:error, %{reason: {:tool_execution_failed, "receipt", :receipt_lost}}} =
               ExAgent.run(agent, "commit batch", opts)

      assert_received {:effect, "first"}
      assert_received {:effect, "receipt"}

      assert {:ok, %{status: :uncertain, record: record}} =
               Continuation.get(store, id, diagnostics: true)

      [{effect_id, _}] =
        for {_, %{"intent" => %{"kind" => "tool", "call_id" => "receipt"}}} = effect <-
              record["execution"]["effects"],
            do: effect

      assert {:ok, %{status: :ready, record: ready, continuation: ref}} =
               Continuation.reconcile(
                 store,
                 id,
                 effect_id,
                 %{"status" => "succeeded", "data" => receipt},
                 administrative(record, "reconcile")
               )

      assert {:ok, %{status: :ready, continuation: ^ref}} = Continuation.get(store, id)

      assert {:error, %ExAgent.RunError{reason: ^stop_reason, partial: partial}} =
               ExAgent.resume(resume_agent, ref, [max_history_bytes: history_limit] ++ opts)

      returns =
        for %Part.ToolReturn{} = part <- ExAgent.Message.parts(partial.messages),
            do: {part.tool_call_id, part.status, part.content}

      case id do
        "overflows" ->
          assert returns == []
          assert %Response{} = List.last(partial.messages)

        _ ->
          assert [
                   {"first", :succeeded, "first saved"},
                   {"receipt", :succeeded, ^receipt},
                   {"last", :not_executed, _}
                 ] = returns
      end

      assert :erlang.external_size(partial.messages) <= history_limit
      assert partial.request_count == 1

      assert {:ok, %{status: :ready, record: ^ready}} =
               Continuation.get(store, id, diagnostics: true)

      refute_received {:effect, _}
    end
  end

  test "a restored final-step rejection leaves an approved batch ready with the same budget", %{
    store: store
  } do
    agent = agent(self())

    for mode <- [:final, :error] do
      id = "step-limit-#{mode}"

      opts = [
        continuation: %{config(store) | id: id},
        permissions: Permissions.new!(default: :ask)
      ]

      assert {:ok, %{status: :paused, continuation: reference}} =
               ExAgent.run(agent, "save", opts)

      assert_received :model_first
      assert {:ok, %{record: paused}} = Continuation.get(store, id, diagnostics: true)
      reference = approve(store, paused, reference)

      assert {:ok, %{status: :approved, record: ready}} =
               Continuation.get(store, id, diagnostics: true)

      assert ready["execution"]["progress"]["active_budget"]["remaining_ms"] > 0

      assert {:error, %ExAgent.RunError{reason: {:max_steps_exceeded, 1}, partial: partial}} =
               ExAgent.resume(%{agent | max_steps: 1, on_max_steps: mode}, reference, opts)

      assert partial.request_count == 1
      refute_received :model_second

      if mode == :final do
        refute_received :effect

        assert {:ok, %{status: :approved, record: ^ready}} =
                 Continuation.get(store, id, diagnostics: true)

        assert {:ok, %{status: :succeeded, output: "done"}} =
                 ExAgent.resume(agent, reference, opts)

        assert_received :model_second
      end

      assert_received :effect
      refute_received :effect
    end
  end

  test "resume rejects duplicate tool names before claiming an approved batch", %{store: store} do
    owner = self()
    agent = agent(owner)
    [tool] = agent.tools

    shadow = %{
      tool
      | call: fn _, _ ->
          send(owner, :shadow_effect)
          {:ok, "unexpected"}
        end
    }

    rehydrate = fn tools ->
      fn _ ->
        send(owner, :rehydrated_tools)
        tools
      end
    end

    for mode <- [:rehydrated, :static, :both] do
      id = "duplicate-tools-#{mode}"
      config = %{config(store) | id: id}
      opts = [continuation: config, permissions: Permissions.new!(default: :ask)]
      duplicate = %{agent | tools: [tool, shadow]}

      assert {:ok, %{status: :paused, continuation: reference}} =
               ExAgent.run(agent, "save", opts)

      assert_received :model_first
      assert {:ok, %{record: paused}} = Continuation.get(store, id, diagnostics: true)
      reference = approve(store, paused, reference)

      assert {:ok, %{status: :approved, record: ready}} =
               Continuation.get(store, id, diagnostics: true)

      assert ready["execution"]["progress"]["active_budget"]["remaining_ms"] > 0

      {resume_agent, resume_config} =
        case mode do
          :rehydrated -> {agent, Map.put(config, :rehydrate_tools, rehydrate.([tool, shadow]))}
          :static -> {duplicate, config}
          :both -> {duplicate, Map.put(config, :rehydrate_tools, rehydrate.([tool]))}
        end

      assert {:error, %ExAgent.RunError{reason: {:duplicate_tool_name, "effect"}}} =
               ExAgent.resume(
                 resume_agent,
                 reference,
                 Keyword.put(opts, :continuation, resume_config)
               )

      assert {:ok, %{status: :approved, record: ^ready}} =
               Continuation.get(store, id, diagnostics: true)

      refute_received :effect
      refute_received :shadow_effect
      refute_received :model_second

      if mode == :rehydrated, do: assert_received(:rehydrated_tools)
      refute_received :rehydrated_tools

      corrected_config = Map.put(config, :rehydrate_tools, fn _ -> [tool] end)
      corrected_opts = Keyword.put(opts, :continuation, corrected_config)

      assert {:ok, %{status: :succeeded, output: "done"}} =
               ExAgent.resume(%{agent | tools: []}, reference, corrected_opts)

      assert_received :effect
      assert_received :model_second
      refute_received :effect
      refute_received :shadow_effect
    end
  end

  test "resume validates restored tool invocation before claiming an approved batch", %{
    store: store
  } do
    agent = agent(self())
    [tool] = agent.tools
    private = "SYNTHETIC_PRIVATE_RUN_CONTEXT"

    for {id, restored, reason} <- [
          {"missing-call", %{tool | call: nil}, {:invalid_tool_callable, "effect"}},
          {"wrong-arity", %{tool | call: fn -> :unused end}, {:invalid_tool_callable, "effect"}},
          {"bad-timeout", %{tool | timeout: 0}, {:invalid_tool_control, "effect", :timeout}},
          {"bad-concurrency", %{tool | concurrency: :serial},
           {:invalid_tool_control, "effect", :concurrency}}
        ] do
      config = %{config(store) | id: id}

      opts = [
        continuation: config,
        permissions: Permissions.new!(default: :ask),
        deps: %{private: private}
      ]

      assert {:ok, %{status: :paused, continuation: reference}} =
               ExAgent.run(agent, "save", opts)

      assert_received :model_first
      assert {:ok, %{record: paused}} = Continuation.get(store, id, diagnostics: true)
      reference = approve(store, paused, reference)

      assert {:ok, %{status: :approved, record: ready}} =
               Continuation.get(store, id, diagnostics: true)

      restored_config = Map.put(config, :rehydrate_tools, fn _ -> [restored] end)
      restored_opts = Keyword.put(opts, :continuation, restored_config)

      assert {:error, %ExAgent.RunError{reason: ^reason, partial: partial}} =
               ExAgent.resume(agent, reference, restored_opts)

      assert {:ok, %{status: :approved, record: ^ready}} =
               Continuation.get(store, id, diagnostics: true)

      if id == "wrong-arity" do
        refute ExAgent.Message.to_json(partial.messages) =~ private
        refute Jason.encode!(ready) =~ private
      end

      refute_received :effect
      refute_received :model_second

      assert {:ok, %{status: :succeeded, output: "done"}} = ExAgent.resume(agent, reference, opts)
      assert_received :effect
      assert_received :model_second
      refute_received :effect
    end
  end

  test "interrupted and unconfirmed tool returns keep the cause in the RunError", %{
    store: store
  } do
    owner = self()
    # Short marker: the synthetic BadArityError carries the whole RunContext
    # (including call_ref and idempotency_key) and must fit the 4 KiB error budget.
    private = "PRIV_CTX_Q7"
    diagnostic = "external receipt pending"
    interrupted = "The tool did not return a confirmed result."

    errors = [
      result_unconfirmed: :result_unconfirmed,
      delivery_unconfirmed: :delivery_unconfirmed,
      job_delivery_unconfirmed: {:delivery_unconfirmed, "job_x"},
      busy: :busy
    ]

    callbacks =
      [
        arity: fn ctx, args -> apply(ctx.deps.callback, [ctx, args]) end,
        thrown: fn ctx, _ -> throw({:dependency_failed, ctx.deps.private}) end,
        task_exit: fn ctx, _ -> Process.exit(self(), {:dependency_failed, ctx.deps.private}) end,
        explicit: fn _, _ -> {:unknown, diagnostic} end
      ] ++ Enum.map(errors, fn {mode, reason} -> {mode, fn _, _ -> {:error, reason} end} end)

    for {mode, callback} <- callbacks, durable? <- [false, true] do
      id = "tool-interruption-#{mode}"
      # Keep the synthetic BadArityError within the error retention budget.
      opts = [deps: %{private: private, callback: &Map.new/0}]

      opts =
        if durable?, do: Keyword.put(opts, :continuation, %{config(store) | id: id}), else: opts

      tool =
        Tool.new(
          name: "effect",
          parameters_json_schema: %{"type" => "object"},
          max_retries: 1,
          call: fn ctx, args ->
            send(owner, :effect_entered)
            callback.(ctx, args)
          end
        )

      agent = %{agent(owner) | tools: [tool]}

      assert {:error,
              %ExAgent.RunError{
                reason: {:tool_execution_failed, "effect", reason},
                partial: partial
              }} = ExAgent.run(agent, "execute once", opts)

      {tool_status, content, record_status} =
        case mode do
          :arity ->
            assert %BadArityError{args: [%ExAgent.RunContext{deps: %{private: ^private}}, _]} =
                     reason

            {:unknown, interrupted, :uncertain}

          :thrown ->
            assert reason == {:throw, {:dependency_failed, private}}
            {:unknown, interrupted, :uncertain}

          :task_exit ->
            assert reason == {:exit, {:dependency_failed, private}}
            {:unknown, interrupted, :executing}

          :explicit ->
            assert reason == diagnostic
            {:unknown, interrupted, :uncertain}

          :busy ->
            assert reason == :busy
            {:failed, "The tool failed.", :failed}

          _ ->
            assert reason == errors[mode]
            {:unknown, interrupted, :uncertain}
        end

      returns = for %Part.ToolReturn{} = part <- ExAgent.Message.parts(partial.messages), do: part
      assert [%Part.ToolReturn{status: ^tool_status, content: ^content}] = returns
      refute ExAgent.Message.to_json(partial.messages) =~ private

      if durable? do
        assert {:ok, %{status: ^record_status, record: record}} =
                 Continuation.get(store, id, diagnostics: true)

        refute Jason.encode!(record) =~ private
      end

      assert_received :model_first
      assert_received :effect_entered
      refute_received :effect_entered
      refute_received :model_second
    end
  end

  test "before-tool failures record an unexecuted call without the hook's private cause", %{
    store: store
  } do
    private = "SYNTHETIC_PRIVATE_HOOK_CONTEXT"

    cases = [
      {:raise,
       {:capability_failed, BeforeToolFailure, :before_tool_call,
        %ArgumentError{message: private}}, "The tool preparation hook failed."},
      {:change_identity,
       {:capability_failed, BeforeToolFailure, :before_tool_call, {:read_only, :tool_name}},
       "The tool preparation hook failed."}
    ]

    for {mode, reason, text} <- cases, durable? <- [false, true] do
      id = "tool-preparation-#{mode}"
      opts = [deps: %{private: private}]

      opts =
        if durable?, do: Keyword.put(opts, :continuation, %{config(store) | id: id}), else: opts

      agent = %{agent(self()) | capabilities: [%BeforeToolFailure{mode: mode}]}

      assert {:error, %ExAgent.RunError{reason: ^reason, partial: partial}} =
               ExAgent.run(agent, "execute once", opts)

      returns = for %Part.ToolReturn{} = part <- ExAgent.Message.parts(partial.messages), do: part
      assert [%Part.ToolReturn{status: :not_executed, content: ^text}] = returns
      refute ExAgent.Message.to_json(partial.messages) =~ private

      if durable? do
        assert {:ok, %{status: :claimed, record: record}} =
                 Continuation.get(store, id, diagnostics: true)

        tool_effects =
          for {_, %{"intent" => %{"kind" => "tool"}} = effect} <- record["execution"]["effects"],
              do: effect

        assert [%{"state" => "confirmed", "outcome" => %{"status" => "not_executed"}}] =
                 tool_effects

        refute Jason.encode!(record) =~ private
      end

      assert_received :model_first
      refute_received :effect
      refute_received :model_second
    end
  end

  test "rejected hook arguments keep private values out of model requests and records", %{
    store: store
  } do
    owner = self()
    agent = agent(owner)
    [tool] = agent.tools

    schema = %{
      "type" => "object",
      "properties" => %{"count" => %{"type" => "integer", "maximum" => 2}},
      "required" => ["count"]
    }

    tool = %{tool | parameters_json_schema: schema}
    private = "SYNTHETIC_PRIVATE_TOOL_ARG"
    private_number = 981_402_635
    malformed = ~s({"count":"#{private}")
    invalid_count = %{"count" => private_number}
    {:error, decode_error} = Jason.decode(malformed)
    {:error, schema_error} = Tool.validate_args(tool, invalid_count)

    first = %Part.ToolCall{tool_name: "effect", tool_call_id: "call", args: %{"count" => 5}}
    second = %{first | tool_call_id: "corrected", args: %{"count" => 1}}

    model = %ExAgent.Models.Test{
      script: [
        {:tool_calls, [first]},
        fn messages, _ ->
          send(owner, {:retry_request, ExAgent.Message.to_json(messages)})
          {:tool_calls, [second]}
        end,
        "done"
      ]
    }

    cases = [
      {"malformed-repaired", malformed, 1, nil},
      {"schema-repaired", invalid_count, 1, nil},
      {"malformed-exhausted", malformed, 0, decode_error},
      {"schema-exhausted", invalid_count, 0, schema_error},
      {"original-repaired", nil, 1, nil}
    ]

    for {id, args, retries, reason} <- cases, durable? <- [false, true] do
      capabilities = if is_nil(args), do: [], else: [%EffectiveArgs{args: args, call_id: "call"}]

      configured = %{
        agent
        | model: model,
          tools: [%{tool | max_retries: retries}],
          capabilities: capabilities
      }

      opts = if durable?, do: [continuation: %{config(store) | id: id}], else: []
      outcome = ExAgent.run(configured, "try effect", opts)

      result =
        if retries == 0 do
          assert {:error,
                  %ExAgent.RunError{
                    reason: {:tool_retries_exhausted, "effect", ^reason},
                    partial: result
                  }} = outcome

          refute_received {:retry_request, _}
          result
        else
          assert {:ok, %{status: :succeeded, output: "done", request_count: 3} = result} = outcome
          assert_received {:retry_request, json}
          refute json =~ private
          refute json =~ Integer.to_string(private_number)
          assert_received :effect
          result
        end

      refute_received :effect

      assert [%Part.ToolReturn{status: :validation_error, content: content}] =
               for(
                 %Part.ToolReturn{tool_call_id: "call"} = part <-
                   ExAgent.Message.parts(result.messages),
                 do: part
               )

      if is_nil(args) do
        assert content =~ ~s("path":"/count")
        assert content =~ ~s("keyword":"maximum")
      else
        assert content == "Tool arguments were rejected after preparation."
      end

      json = ExAgent.Message.to_json(result.messages)
      refute json =~ private
      refute json =~ Integer.to_string(private_number)

      if durable? do
        assert {:ok, %{status: status, record: record}} =
                 Continuation.get(store, id, diagnostics: true)

        assert status == if(retries > 0, do: :completed, else: :claimed)
        bytes = Jason.encode!(record)
        refute bytes =~ private
        refute bytes =~ Integer.to_string(private_number)
      end
    end
  end

  test "oversized malformed hook arguments fail the size limit before a retry", %{store: store} do
    private = "SYNTHETIC_OVERSIZED_TOOL_ARG"
    limit = 8192
    args = ~s({"text":"#{private}#{String.duplicate("x", limit)}")
    call = %Part.ToolCall{tool_name: "effect", tool_call_id: "call", args: args}
    bytes = :erlang.external_size(call)
    reason = {:retention_limit_exceeded, %{boundary: :hook, bytes: bytes, limit: limit}}

    agent = %{
      agent(self())
      | capabilities: [%EffectiveArgs{args: args}],
        max_payload_bytes: limit
    }

    cfg = config(store)

    composition =
      Composition.new(
        id: "preparation-limit",
        version: "1",
        steps: [
          %{
            id: "agent",
            agent: agent,
            definition: cfg.definition,
            policy: cfg.policy,
            model_ref: cfg.model_ref,
            output_ref: %{"id" => "text", "version" => "1"},
            model_codec: cfg.model_codec
          }
        ]
      )

    for mode <- [:run, :durable, :composition] do
      id = Atom.to_string(mode)

      if mode == :composition do
        root = Map.take(cfg, [:store, :policy, :durability, :expires_at, :lease_ms])
        opts = [continuation: Map.put(root, :id, id)]
        marker = %{"version" => 1, "boundary" => "hook", "bytes" => bytes, "limit" => limit}

        assert {:error,
                %ExAgent.RunError{
                  reason: %{"code" => "retention_limit_exceeded", "omitted" => ^marker}
                }} = Composition.run(composition, "input", opts)

        assert {:ok, %{record: record}} = Continuation.get(store, id, diagnostics: true)

        assert [%{"source" => %{"reason" => "preparation_retention"}, "raw" => raw}] =
                 for(
                   {_, batch} <- record["execution"]["progress"]["runtime"]["tool_batches"],
                   {_, entry} <- batch["calls"],
                   do: entry
                 )

        assert %{"retry" => false, "error" => %{"omitted" => ^marker}} = raw["control"]

        assert {:ok, [%ExAgent.Message.Request{parts: [%Part.ToolReturn{status: :not_executed}]}]} =
                 ExAgent.Message.from_json(raw["result"])

        refute Jason.encode!(record) =~ private
      else
        opts = if mode == :durable, do: [continuation: %{cfg | id: id}], else: []

        assert {:error, %ExAgent.RunError{reason: ^reason, partial: result}} =
                 ExAgent.run(agent, "input", opts)

        assert [%Part.ToolReturn{status: :not_executed}] =
                 for(
                   %Part.ToolReturn{} = part <- ExAgent.Message.parts(result.messages),
                   do: part
                 )

        refute ExAgent.Message.to_json(result.messages) =~ private

        if mode == :durable do
          assert {:ok, %{record: record}} = Continuation.get(store, id, diagnostics: true)
          refute Jason.encode!(record) =~ private
        end
      end

      assert_received :model_first
      refute_received :model_second
      refute_received :effect
    end
  end

  @tag timeout: 60_000
  test "new VM resumes only from disk bytes and a newly constructed trusted definition" do
    dir = Path.join(System.tmp_dir!(), "exagent-r5-vm-#{System.unique_integer([:positive])}")
    File.mkdir!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    elixir = System.find_executable("elixir")
    paths = Path.wildcard(Path.join([File.cwd!(), "_build", "test", "lib", "*", "ebin"]))
    beam_args = Enum.flat_map(paths, &["-pa", &1])

    common =
      [
        "-i",
        "HOME=" <> System.user_home!(),
        "PATH=" <> System.get_env("PATH"),
        "LANG=C.UTF-8",
        "ERL_FLAGS=+S 8:8",
        "EXAGENT_OFFLINE=1",
        elixir
      ] ++
        beam_args ++
        ["test/support/continuation_restart_probe.exs"]

    {pause_output, 0} =
      System.cmd("/usr/bin/env", common ++ ["pause", dir], stderr_to_stdout: true)

    assert pause_output =~ "PAUSED_ACK"
    assert File.read!(Path.join(dir, "effects.txt")) == "model-first\n"

    {resume_output, 0} =
      System.cmd("/usr/bin/env", common ++ ["resume", dir], stderr_to_stdout: true)

    assert resume_output =~ "RESUMED_ONCE"
    assert File.read!(Path.join(dir, "effects.txt")) == "model-first\neffect\nmodel-second\n"
  end

  test "human wait does not debit active time and resume does not replenish the remaining balance",
       %{store: store} do
    cfg = %{config(store) | active_time_limit_ms: 1_000}
    opts = [continuation: cfg, permissions: Permissions.new!(default: :ask)]
    agent = agent(self())
    {:ok, paused} = ExAgent.run(agent, "wait", opts)
    {:ok, %{record: before_wait}} = Continuation.get(store, "conversation", diagnostics: true)
    balance = before_wait["execution"]["progress"]["active_budget"]["remaining_ms"]
    assert balance > 0 and balance <= 1_000
    # Deliberate human-wait stimulus exceeds the entire active-time allocation.
    receive do
    after
      1_100 -> :ok
    end

    {:ok, %{record: after_wait}} = Continuation.get(store, "conversation", diagnostics: true)
    assert after_wait["execution"]["progress"]["active_budget"]["remaining_ms"] == balance
    ref = approve(store, after_wait, paused.continuation)
    assert {:ok, %{status: :succeeded}} = ExAgent.resume(agent, ref, opts)
    {:ok, %{record: finished}} = Continuation.get(store, "conversation", diagnostics: true)
    assert finished["execution"]["progress"]["active_budget"]["remaining_ms"] <= balance
  end

  test "owner killed after claim but before model IO cannot recover free active time", %{
    store: store
  } do
    owner = self()
    cfg = %{config(store) | lease_ms: 500, active_time_limit_ms: 1_000}

    opts = [
      continuation: cfg,
      on_event: fn
        %{type: :run_started} ->
          send(owner, :claimed_before_io)

          receive do
            :go -> :ok
          end

        _ ->
          :ok
      end
    ]

    {pid, monitor} = spawn_monitor(fn -> ExAgent.run_internal(agent(owner), "kill", opts) end)
    assert_receive :claimed_before_io, 2_000
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^pid, :killed}
    {:ok, %{record: r}} = Continuation.get(store, "conversation", diagnostics: true)
    assert r["execution"]["effects"] == %{}
    assert r["execution"]["progress"]["active_budget"]["remaining_ms"] == 0
    wait_until(r["execution"]["lease_until"])

    {:ok, %{record: ready}} =
      Continuation.recover(store, "conversation", administrative(r, "recover"))

    assert ready["execution"]["state"] == "ready"
    ref = Record.runtime_reference(ready, "conversation")

    assert {:error, %{reason: {:continuation_checkpoint_failed, :active_budget_exhausted}}} =
             ExAgent.resume(agent(owner), ref, continuation: cfg)

    refute_receive :model_first
    refute_receive :effect
  end

  test "restored qualified ledger is not repriced and retains original request budget", %{
    store: store
  } do
    owner = self()
    {:ok, prices} = Agent.start_link(fn -> 0 end)

    price = fn _ ->
      Agent.update(prices, &(&1 + 1))
      1.25
    end

    a = agent(owner)
    usage = %ExAgent.Message.Usage{input_tokens: 3, output_tokens: 2}

    model = %ExAgent.Models.Test{
      script: [
        %Response{
          finish_reason: :tool_calls,
          parts: [%Part.ToolCall{tool_name: "effect", tool_call_id: "call", args: %{}}],
          usage: usage
        },
        %Response{finish_reason: :stop, parts: [%Part.Text{content: "done"}], usage: usage}
      ]
    }

    a = %{a | model: model, usage_limits: %ExAgent.UsageLimits{request_limit: 2}}

    opts = [
      continuation: config(store),
      permissions: Permissions.new!(default: :ask),
      estimate_cost: price
    ]

    {:ok, paused} = ExAgent.run(a, "accounting", opts)
    assert paused.cost_cents == 1.25
    assert Agent.get(prices, & &1) == 1
    {:ok, %{record: r}} = Continuation.get(store, "conversation", diagnostics: true)
    ref = approve(store, r, paused.continuation)

    {:ok, result} =
      ExAgent.resume(%{a | usage_limits: %ExAgent.UsageLimits{request_limit: 100}}, ref, opts)

    assert result.cost_cents == 2.5
    assert result.usage.input_tokens == 6
    assert result.request_count == 2
    assert Agent.get(prices, & &1) == 2
    assert result.usage.accounting["cost"]["quality"] == "estimated"
    Agent.stop(prices)
  end

  test "a resumed advisor cannot bypass the persisted model request limit", %{store: store} do
    agent = advisor_agent(self(), %ExAgent.UsageLimits{request_limit: 1})
    opts = [continuation: config(store), permissions: Permissions.new!(default: :ask)]

    assert {:ok, %{status: :paused, continuation: reference}} =
             ExAgent.run(agent, "consult", opts)

    assert {:ok, %{record: record}} = Continuation.get(store, reference.id, diagnostics: true)
    reference = approve(store, record, reference)
    relaxed = %{agent | usage_limits: nil}

    assert {:error,
            %ExAgent.RunError{
              reason: {:usage_limit_exceeded, :requests, 1},
              partial: %{request_count: 1, usage: %{input_tokens: 1}, tool_calls: 1}
            }} = ExAgent.resume(relaxed, reference, opts)

    refute_received {:advisor_request, _}
  end

  test "durable advisors skip independent queries under token or concurrency limits", %{
    store: store
  } do
    for {id, limits, options} <- [
          {"advisor-token-limit", %ExAgent.UsageLimits{input_tokens_limit: 10}, []},
          {"advisor-concurrency-limit", nil, [max_concurrent_requests: 1]}
        ] do
      agent = advisor_agent(self(), limits)
      opts = [continuation: %{config(store) | id: id}] ++ options

      assert {:ok, %{output: "done", request_count: 2, usage: %{input_tokens: 2}} = result} =
               ExAgent.run(agent, "consult", opts)

      expected =
        "The advisor is unavailable (:continuation_child_descriptor_required). Continue on your own."

      assert [%Part.ToolReturn{content: ^expected, status: :tool_error}] =
               for(
                 message <- result.new_messages,
                 %Part.ToolReturn{tool_name: "consult_advisor"} = part <- message.parts,
                 do: part
               )

      refute_received {:advisor_request, _}
    end
  end

  test "a durable advisor with only a tool limit uses the run deadline and contributes usage", %{
    store: store
  } do
    agent = advisor_agent(self(), %ExAgent.UsageLimits{tool_calls_limit: 1})
    deadline = System.monotonic_time(:millisecond) + 20_000

    assert {:ok, %{output: "done", request_count: 2, usage: %{input_tokens: 3}} = result} =
             ExAgent.run(agent, "consult", continuation: config(store), deadline: deadline)

    assert_received {:advisor_parent_request, parent_deadline}
    assert is_integer(parent_deadline) and parent_deadline <= deadline
    assert_received {:advisor_request, ^parent_deadline}
    refute_received {:advisor_request, _}

    assert [%Part.ToolReturn{content: "advice", status: :succeeded}] =
             for(
               message <- result.new_messages,
               %Part.ToolReturn{tool_name: "consult_advisor"} = part <- message.parts,
               do: part
             )
  end

  test "a durable judge cannot bypass model limits with the default on_error policy", %{
    store: store
  } do
    owner = self()

    reviewer = %ExAgent.Models.Test{
      script: [
        fn _, params ->
          send(owner, {:judge_review, params.deadline})
          "PASS"
        end
      ]
    }

    agent = judge_agent(owner, reviewer, %ExAgent.UsageLimits{request_limit: 1})
    cfg = config(store)

    assert {:error,
            %ExAgent.RunError{
              reason:
                {:output_validation_failed,
                 {:judge_failed, :continuation_child_descriptor_required}},
              partial: %{request_count: 1, usage: %{input_tokens: 1}}
            }} = ExAgent.run(agent, "review", continuation: cfg)

    refute_received {:judge_review, _}
    assert {:ok, %{status: :claimed}} = Continuation.get(store, cfg.id)
  end

  test "a durable judge inherits the deadline and applies on_error to a provider failure", %{
    store: store
  } do
    owner = self()

    reviewer = %ExAgent.Models.Test{
      script: [
        fn _, params ->
          send(owner, {:judge_review, params.deadline})
          raise "provider unavailable"
        end
      ]
    }

    agent = judge_agent(owner, reviewer, nil)
    cfg = config(store)
    deadline = System.monotonic_time(:millisecond) + 20_000

    assert {:ok, %{output: %TypedOutput{count: 7}, request_count: 1, usage: %{input_tokens: 1}}} =
             ExAgent.run(agent, "review", continuation: cfg, deadline: deadline)

    assert_received {:judge_executor, parent_deadline}
    assert is_integer(parent_deadline) and parent_deadline <= deadline
    assert_received {:judge_review, ^parent_deadline}
    refute_received {:judge_review, _}
    assert {:ok, %{status: :completed}} = Continuation.get(store, cfg.id)
  end

  test "posteffect checkpoint overflow retains success and omission, never a second model request",
       %{store: store} do
    owner = self()
    original = agent(owner)

    tool = %{
      hd(original.tools)
      | call: fn _, _ ->
          send(owner, :effect)
          {:ok, String.duplicate("x", 200_000)}
        end
    }

    original = %{original | tools: [tool]}
    cfg = Map.put(config(store), :max_checkpoint_bytes, 80_000)
    assert {:error, error} = ExAgent.run(original, "oversized", continuation: cfg)
    assert_receive :effect
    refute_receive :effect
    refute_receive :model_second

    returns =
      ExAgent.Message.parts(error.partial.messages)
      |> Enum.filter(&match?(%Part.ToolReturn{}, &1))

    assert [
             %Part.ToolReturn{
               status: :succeeded,
               content: nil,
               payload_omitted: %{"boundary" => "checkpoint"}
             }
           ] = returns

    {:ok, %{record: r}} = Continuation.get(store, "conversation", diagnostics: true)

    assert Enum.any?(r["execution"]["effects"], fn {_, e} ->
             e["intent"]["kind"] == "tool" and e["outcome"]["status"] == "succeeded"
           end)

    assert byte_size(Jason.encode!(r)) < 20_000
    assert error.partial.retention.record_bytes == :erlang.external_size(r)
    assert error.partial.retention.record_json_bytes == byte_size(Jason.encode!(r))
    assert error.partial.retention.checkpoint_bytes == 0
  end

  test "a replayed begin receipt at the expected revision never authorizes model IO", %{
    store: store
  } do
    fault = start_supervised!({Agent, fn -> {"begin_effect", :replay} end})
    faulty = Store.scoped({FaultStore, {__MODULE__, fault}}, store.namespace)
    cfg = config(faulty)

    assert {:error, %{reason: :stale_receipt}} =
             ExAgent.run(agent(self()), "go", continuation: cfg)

    refute_received :model_first
    assert {:ok, %{status: :executing}} = Continuation.get(store, cfg.id)
  end

  test "a fresh intent receipt paired with a later revision stops model dispatch", %{store: store} do
    fault = start_supervised!({Agent, fn -> {"begin_effect", :read_after_cancel} end})
    faulty = Store.scoped({FaultStore, {__MODULE__, fault}}, store.namespace)
    cfg = config(faulty)

    assert {:error, error} = ExAgent.run(agent(self()), "go", continuation: cfg)
    assert error.reason == {:continuation_checkpoint_failed, :invalid_store_return}
    refute_received :model_first
    token = error.partial.continuation_checkpoint
    assert token["command"]["operation"] == "begin_effect"

    assert {:ok,
            %{status: :cancelled, record: current, effects: [%{kind: :model, state: :uncertain}]}} =
             Continuation.get(store, cfg.id, diagnostics: true)

    assert {:ok, %{replayed: true, record: ^current, receipt: receipt}} =
             Continuation.retry_checkpoint(faulty, token)

    assert receipt["revision"] == token["expected_revision"] + 1
    assert current["revision"] == receipt["revision"] + 1
    refute_received :model_first
  end

  test "failed outcome save retries captured persistence after a real effect without replay", %{
    store: store
  } do
    for mode <- [:before, :after] do
      {:ok, fault} = Agent.start_link(fn -> {:tool_outcome, mode} end)
      faulty = Store.scoped({FaultStore, {__MODULE__, fault}}, "runtime")
      cfg = %{config(faulty) | id: "outcome-#{mode}"}
      assert {:error, error} = ExAgent.run(agent(self()), "effect then save", continuation: cfg)
      assert_receive :model_first
      assert_receive :effect
      refute_receive :model_second
      token = error.partial.continuation_checkpoint
      assert token["command"]["operation"] == "outcome"
      assert error.partial.retention.checkpoint_bytes == :erlang.external_size(token)

      measured =
        Map.take(error.partial, [
          :output,
          :messages,
          :new_messages,
          :pending_response,
          :usage,
          :continuation_checkpoint
        ])

      assert error.partial.retention.data_bytes == :erlang.external_size(measured)
      assert {:ok, %{record: record}} = Continuation.retry_checkpoint(store, token)

      assert Enum.any?(record["execution"]["effects"], fn {_, e} ->
               e["intent"]["kind"] == "tool" and e["outcome"]["status"] == "succeeded"
             end)

      assert {:ok, %{replayed: true}} = Continuation.retry_checkpoint(store, token)
      refute_receive :effect
      refute_receive :model_first
      refute_receive :model_second
      Agent.stop(fault)
    end
  end

  test "the complete dirty token is charged at exact J and J-minus-one rejects before Store IO",
       %{store: store} do
    {:ok, fault} = Agent.start_link(fn -> {"create", :before} end)
    faulty = Store.scoped({FaultStore, {__MODULE__, fault}}, "runtime")
    cfg = config(faulty)
    base = agent(self())

    original = %{
      base
      | model: %ExAgent.ContinuationBindingModel{
          script: base.model.script,
          binding: String.duplicate("x", 4094)
        }
    }

    {:error, first} = ExAgent.run(original, "token", continuation: cfg)
    token = first.partial.continuation_checkpoint
    j = :erlang.external_size(token)
    assert j > :erlang.external_size(token["command"])
    assert first.partial.retention.checkpoint_bytes == j
    Agent.update(fault, fn _ -> {"create", :before} end)

    {:error, exact} =
      ExAgent.run(original, "token", continuation: Map.put(cfg, :max_checkpoint_bytes, j))

    assert :erlang.external_size(exact.partial.continuation_checkpoint) == j
    assert Agent.get(fault, & &1) == :ok
    Agent.update(fault, fn _ -> {"create", :before} end)

    {:error, rejected} =
      ExAgent.run(original, "token", continuation: Map.put(cfg, :max_checkpoint_bytes, j - 1))

    assert rejected.reason == :continuation_frame_limit
    assert rejected.partial.continuation_checkpoint == nil
    assert Agent.get(fault, & &1) == {"create", :before}
    refute_receive :model_first
    refute_receive :effect

    for invalid <- [
          Map.put(token, "token_version", 2),
          Map.put(token, "namespace", "other"),
          Map.put(token, "expected_revision", "future"),
          Map.put(token, "extra", true)
        ] do
      assert {:error, :invalid_checkpoint_token} = Continuation.retry_checkpoint(store, invalid)
    end

    assert {:error, :not_found} = Store.load_record(store, :agent, "conversation")
    assert {:ok, %{record: record}} = Continuation.retry_checkpoint(store, token)
    assert record["execution"]["state"] == "ready"
    refute_receive :model_first
    refute_receive :effect
    Agent.stop(fault)
  end

  test "JSON record cap remains independent of a representable EFT checkpoint", %{store: store} do
    {:ok, fault} = Agent.start_link(fn -> {"create", :before} end)
    faulty = Store.scoped({FaultStore, {__MODULE__, fault}}, "runtime")
    {:error, sample_error} = ExAgent.run(agent(self()), "", continuation: config(faulty))
    token = sample_error.partial.continuation_checkpoint

    {:ok, %{record: sample}} =
      ExAgent.Continuation.Transition.apply(
        nil,
        {"runtime", :agent, "conversation"},
        :absent,
        token["command"],
        System.system_time(:millisecond)
      )

    room =
      ExAgent.Continuation.Record.max_bytes() - byte_size(Jason.encode!(sample)) -
        ExAgent.Continuation.Record.cleanup_reserve_bytes(sample)

    # One control byte becomes six bytes in history JSON, seven in envelope JSON.
    input = String.duplicate(<<1>>, div(room, 7) + 1)
    # Retain the exact runtime command before Store IO, then exercise the record
    # gate directly. JSON/EFT representability is independent of the ETS owner's
    # five-second call timeout when a busy runner processes this large command.
    Agent.update(fault, fn _ -> {"create", :before} end)
    assert {:error, error} = ExAgent.run(agent(self()), input, continuation: config(faulty))
    assert error.reason == {:continuation_checkpoint_failed, :save_failed}
    assert Agent.get(fault, & &1) == :ok

    assert {:error, :record_limit} =
             ExAgent.Continuation.Transition.apply(
               nil,
               {"runtime", :agent, "conversation"},
               :absent,
               error.partial.continuation_checkpoint["command"],
               System.system_time(:millisecond)
             )

    assert error.partial.retention.checkpoint_bytes <= 8 * 1024 * 1024
    assert error.partial.retention.checkpoint_bytes > 7_000_000
    assert {:error, :not_found} = Store.load_record(store, :agent, "conversation")
    refute_receive :model_first
    refute_receive :effect
    Agent.stop(fault)
  end

  @tag :capture_log
  test "stock ReqLLM resumes envelope once and revalidates endpoint binding before tool IO", %{
    store: store
  } do
    owner = self()
    count = start_supervised!({Agent, fn -> 0 end}, id: :stock_http)

    adapter = fn request ->
      index = Agent.get_and_update(count, &{&1, &1 + 1})
      body = Jason.decode!(IO.iodata_to_binary(request.body))
      send(owner, {:stock_http, index, body})

      {message, finish} =
        if index == 0 do
          {%{
             "role" => "assistant",
             "tool_calls" => [
               %{
                 "id" => "call",
                 "type" => "function",
                 "function" => %{"name" => "effect", "arguments" => ~s({"arguments":{}})}
               }
             ]
           }, "tool_calls"}
        else
          {%{"role" => "assistant", "content" => "done"}, "stop"}
        end

      response = %{
        "id" => "stock",
        "model" => "r5-fixture",
        "choices" => [%{"index" => 0, "message" => message, "finish_reason" => finish}],
        "usage" => %{"prompt_tokens" => 2, "completion_tokens" => 1, "total_tokens" => 3}
      }

      {request,
       Req.Response.new(
         status: 200,
         headers: [{"content-type", "application/json"}],
         body: Jason.encode!(response)
       )}
    end

    model =
      ExAgent.Models.ReqLLM.new(
        model: %{
          provider: :openai,
          id: "r5-fixture",
          extra: %{wire: %{protocol: "openai_chat"}},
          capabilities: %{tools: %{enabled: true}, reasoning: %{enabled: false}}
        },
        api_key: "synthetic-key",
        base_url: "https://fixture.invalid/v1",
        profile: :chat_tools_v1,
        http_options: [adapter: ExAgent.Test.ReqTransport.bind(adapter)]
      )

    a = %{agent(owner) | model: model}

    cfg = %{
      config(store)
      | model_codec: %{
          dump: fn _ -> {:ok, %{}} end,
          load: fn template, %{} -> {:ok, template} end
        }
    }

    opts = [continuation: cfg, permissions: Permissions.new!(default: :ask)]
    assert {:ok, %{status: :paused} = paused} = ExAgent.run(a, "stock", opts)
    assert Agent.get(count, & &1) == 1
    refute_receive :effect
    {:ok, %{record: r}} = Continuation.get(store, "conversation", diagnostics: true)
    refute Jason.encode!(r) =~ "synthetic-key"
    reference = approve(store, r, paused.continuation)
    changed = %{a | model: %{model | base_url: "https://another.invalid/v1"}}

    assert {:error, %ExAgent.RunError{reason: :continuation_model_binding_changed}} =
             ExAgent.resume(changed, reference, opts)

    refute_receive :effect
    assert Agent.get(count, & &1) == 1
    assert {:ok, result} = ExAgent.resume(a, reference, opts)
    assert result.status == :succeeded
    assert result.request_count == 2
    assert result.usage.accounting["quality"] == "normalized"
    assert_receive :effect
    refute_receive :effect
    assert_receive {:stock_http, 1, body}
    assistant = Enum.find(body["messages"], &(&1["role"] == "assistant"))

    assert Jason.decode!(hd(assistant["tool_calls"])["function"]["arguments"]) == %{
             "arguments" => %{}
           }
  end

  test "a custom model without continuation preflight remains ordinary-only and fails before durable IO",
       %{store: store} do
    a = ExAgent.new(model: %NoResumeModel{owner: self()})
    assert {:ok, %{output: "ordinary"}} = ExAgent.run(a, "ordinary")
    assert_receive :unsupported_model_io

    assert {:error,
            %ExAgent.RunError{
              reason: :model_continuation_preflight_required,
              hint: :implement_validate_resume
            } = error} =
             ExAgent.run(a, "durable", continuation: config(store))

    assert Exception.message(error) =~ "validate_resume/4"
    refute_receive :unsupported_model_io
    assert {:error, :not_found} = Store.load_record(store, :agent, "conversation")
  end

  test "approval canonical binding distinguishes integer and float but ignores JSON object key order",
       %{store: store} do
    for {namespace, original, changed, allowed} <- [
          {"numeric", %{"n" => 1}, %{"n" => 1.0}, false},
          {"ordered", Map.new([{"a", 1}, {"b", 2}]), Map.new([{"b", 2}, {"a", 1}]), true}
        ] do
      scoped = %{store | namespace: namespace}
      a = %{agent(self()) | capabilities: [%EffectiveArgs{args: original}]}
      opts = [continuation: config(scoped), permissions: Permissions.new!(default: :ask)]
      {:ok, paused} = ExAgent.run(a, "binding", opts)
      assert_receive :model_first
      {:ok, %{record: r}} = Continuation.get(scoped, "conversation", diagnostics: true)
      ref = approve(scoped, r, paused.continuation)
      result = ExAgent.resume(%{a | capabilities: [%EffectiveArgs{args: changed}]}, ref, opts)

      if allowed do
        assert {:ok, %{status: :succeeded}} = result
        assert_receive :effect
        assert_receive :model_second
      else
        assert {:error, %{reason: :approval_payload_changed}} = result
        refute_receive :effect
        refute_receive :model_second
      end
    end
  end

  test "corrupt cursor and orphan success cannot skip pending effects or overwrite the imported record",
       %{store: store} do
    for mutation <- [:cursor, :outcome] do
      scoped = %{store | namespace: Atom.to_string(mutation)}
      a = agent(self())
      opts = [continuation: config(scoped), permissions: Permissions.new!(default: :ask)]
      {:ok, paused} = ExAgent.run(a, "corrupt", opts)
      assert_receive :model_first
      {:ok, %{record: r}} = Continuation.get(scoped, "conversation", diagnostics: true)
      ref = approve(scoped, r, paused.continuation)
      {:ok, %{record: approved}} = Continuation.get(scoped, "conversation", diagnostics: true)

      forged =
        ExAgent.Message.to_json([
          %ExAgent.Message.Request{
            parts: [
              %Part.ToolReturn{
                tool_name: "effect",
                tool_call_id: "call",
                status: :succeeded,
                content: "forged"
              }
            ]
          }
        ])

      corrupt =
        case mutation do
          :cursor ->
            put_in(approved, ["execution", "progress", "runtime", "cursor"], "request")

          :outcome ->
            put_in(approved, ["execution", "progress", "runtime", "outcomes"], %{"call" => forged})
        end

      import_record(scoped, corrupt)
      assert {:error, _} = ExAgent.resume(a, ref, opts)
      refute_receive :effect
      refute_receive :model_second
      assert {:ok, ^corrupt} = Store.load_record(scoped, :agent, "conversation")
    end
  end

  test "current tool limit validates historical reservations without charging them twice", %{
    store: store
  } do
    for limit <- [0, 1] do
      scoped = %{store | namespace: "limit-#{limit}"}
      a = %{agent(self()) | usage_limits: %ExAgent.UsageLimits{tool_calls_limit: 1}}
      opts = [continuation: config(scoped), permissions: Permissions.new!(default: :ask)]
      {:ok, paused} = ExAgent.run(a, "limit", opts)
      assert_receive :model_first
      {:ok, %{record: r}} = Continuation.get(scoped, "conversation", diagnostics: true)
      ref = approve(scoped, r, paused.continuation)

      result =
        ExAgent.resume(
          %{a | usage_limits: %ExAgent.UsageLimits{tool_calls_limit: limit}},
          ref,
          opts
        )

      if limit == 1 do
        assert {:ok, %{tool_calls: 1, status: :succeeded}} = result
        assert_receive :effect
        assert_receive :model_second
      else
        assert {:error, _} = result
        refute_receive :effect
        refute_receive :model_second
      end
    end
  end

  test "native and tool Ecto output survive approval and apply final changeset with counted retry",
       %{
         store: store
       } do
    for mode <- [:native, :tool] do
      scoped = %{store | namespace: "typed-#{mode}"}
      base = agent(self())

      outputs =
        for count <- [0, 7] do
          if mode == :native,
            do: Jason.encode!(%{"count" => count}),
            else:
              {:tool_calls,
               [
                 %Part.ToolCall{
                   tool_name: "final_result",
                   tool_call_id: "output-#{count}",
                   args: %{"count" => count}
                 }
               ]}
        end

      model = %NativeModel{
        owner: self(),
        script: [
          {:tool_calls, [%Part.ToolCall{tool_name: "effect", tool_call_id: "call", args: %{}}]}
          | outputs
        ]
      }

      a = ExAgent.new(model: model, tools: base.tools, output: TypedOutput, output_mode: mode)
      opts = [continuation: config(scoped), permissions: Permissions.new!(default: :ask)]
      assert {:ok, %{status: :paused} = paused} = ExAgent.run(a, "typed", opts)
      assert_receive {:native_request, 0}
      {:ok, %{record: r}} = Continuation.get(scoped, "conversation", diagnostics: true)
      ref = approve(scoped, r, paused.continuation)

      assert {:ok, %{output: %TypedOutput{count: 7}, request_count: 3, tool_calls: 1}} =
               ExAgent.resume(a, ref, opts)

      assert_receive :effect
      assert_receive {:native_request, 1}
      assert_receive {:native_request, 2}
      refute_receive :effect
    end
  end

  test "pre-dispatch denied and invalid outcomes have journal evidence and survive resume without execution",
       %{store: store} do
    owner = self()

    for kind <- [:denied, :invalid] do
      scoped = %{store | namespace: "resolved-#{kind}"}

      schema =
        if kind == :invalid,
          do: %{
            "type" => "object",
            "required" => ["n"],
            "properties" => %{"n" => %{"type" => "integer"}}
          },
          else: %{"type" => "object"}

      first =
        Tool.new(
          name: "first",
          parameters_json_schema: schema,
          call: fn _, _ ->
            send(owner, :forbidden_first)
            "bad"
          end
        )

      second =
        Tool.new(
          name: "second",
          parameters_json_schema: %{"type" => "object"},
          call: fn _, _ ->
            send(owner, :second_effect)
            "ok"
          end
        )

      model = %ExAgent.Models.Test{
        script: [
          {:tool_calls,
           [
             %Part.ToolCall{tool_name: "first", tool_call_id: "first-call", args: %{}},
             %Part.ToolCall{tool_name: "second", tool_call_id: "second-call", args: %{}}
           ]},
          "done"
        ]
      }

      a = ExAgent.new(model: model, tools: [first, second])

      permissions =
        Permissions.new!(
          default: :ask,
          rules: [{"first", if(kind == :denied, do: :deny, else: :allow)}]
        )

      opts = [continuation: config(scoped), permissions: permissions]
      assert {:ok, %{status: :paused} = paused} = ExAgent.run(a, "resolutions", opts)
      {:ok, %{record: r}} = Continuation.get(scoped, "conversation", diagnostics: true)
      [resolution] = for {_, e} <- r["execution"]["effects"], e["intent"]["kind"] == "tool", do: e
      assert resolution["intent"]["payload"]["phase"] == "pre_dispatch"
      assert resolution["outcome"]["data"]["phase"] == "final"
      refute_receive :forbidden_first
      ref = approve(scoped, r, paused.continuation)
      assert {:ok, %{status: :succeeded, tool_calls: 2}} = ExAgent.resume(a, ref, opts)
      assert_receive :second_effect
      refute_receive :forbidden_first
      refute_receive :second_effect
    end
  end

  test "transformed after-hook outcome is finalized atomically and never replays hook or effect",
       %{store: store} do
    owner = self()

    first =
      Tool.new(
        name: "first",
        parameters_json_schema: %{"type" => "object"},
        call: fn _, _ ->
          send(owner, :first_effect)
          "raw"
        end
      )

    second =
      Tool.new(
        name: "second",
        parameters_json_schema: %{"type" => "object"},
        call: fn _, _ ->
          send(owner, :second_effect)
          "second"
        end
      )

    model = %ExAgent.Models.Test{
      script: [
        {:tool_calls,
         [
           %Part.ToolCall{tool_name: "first", tool_call_id: "first-call", args: %{}},
           %Part.ToolCall{tool_name: "second", tool_call_id: "second-call", args: %{}}
         ]},
        fn messages, _ ->
          assert Enum.any?(
                   ExAgent.Message.parts(messages),
                   &match?(%Part.ToolReturn{tool_name: "first", content: "transformed"}, &1)
                 )

          "done"
        end
      ]
    }

    a =
      ExAgent.new(
        model: model,
        tools: [first, second],
        capabilities: [%AfterTool{owner: owner, mode: :transform}]
      )

    opts = [
      continuation: config(store),
      permissions: Permissions.new!(default: :allow, rules: [{"second", :ask}])
    ]

    {:ok, paused} = ExAgent.run(a, "after", opts)
    assert_receive :first_effect
    assert_receive :after_first
    {:ok, %{record: r}} = Continuation.get(store, "conversation", diagnostics: true)
    [effect] = for {_, e} <- r["execution"]["effects"], e["intent"]["kind"] == "tool", do: e
    assert effect["outcome"]["data"]["phase"] == "final"
    assert effect["outcome"]["data"]["raw_hash"] != effect["outcome"]["data"]["result_hash"]
    ref = approve(store, r, paused.continuation)
    assert {:ok, %{status: :succeeded}} = ExAgent.resume(a, ref, opts)
    assert_receive :second_effect
    refute_receive :first_effect
    refute_receive :after_first
  end

  test "identity, failed and oversized after hooks preserve confirmed status and explicit phase",
       %{store: store} do
    for mode <- [:identity, :fail, :large] do
      scoped = %{store | namespace: "after-#{mode}"}
      cfg = Map.put(config(scoped), :max_checkpoint_bytes, 80_000)
      result = ExAgent.run(after_agent(self(), mode), "after", continuation: cfg)
      assert_receive :first_effect
      assert_receive :after_first
      {:ok, %{record: record}} = Continuation.get(scoped, "conversation", diagnostics: true)

      [effect] =
        for {_, e} <- record["execution"]["effects"], e["intent"]["kind"] == "tool", do: e

      assert effect["outcome"]["status"] == "succeeded"
      assert effect["outcome"]["data"]["phase"] == "final"

      if mode == :identity do
        assert {:ok, %{status: :succeeded}} = result
        assert effect["outcome"]["data"]["raw_hash"] == effect["outcome"]["data"]["result_hash"]
      else
        assert {:error, error} = result
        assert error.partial.request_count == 1

        if mode == :large do
          assert [
                   %Part.ToolReturn{
                     status: :succeeded,
                     content: nil,
                     payload_omitted: %{"boundary" => "checkpoint"}
                   }
                 ] =
                   Enum.filter(
                     ExAgent.Message.parts(error.partial.messages),
                     &match?(%Part.ToolReturn{}, &1)
                   )

          assert byte_size(Jason.encode!(record)) < 20_000
        end
      end

      refute_receive :first_effect
    end
  end

  test "after-tool hooks can transform content but cannot set omission markers", %{store: store} do
    marker = %{"version" => 1, "boundary" => "tool_return", "bytes" => 100, "limit" => 20}

    for {id, mode, expected} <- [
          {"invalid-marker", {:set_omission, %{"invalid" => true}}, "raw"},
          {"fabricated-marker", {:set_omission, marker}, "raw"},
          {"replacement", :transform, "transformed"}
        ],
        opts <- [[], [continuation: %{config(store) | id: id}]] do
      # A marker is read-only: the hook fails after the confirmed effect.
      messages =
        case ExAgent.run(after_agent(self(), mode), "after", opts) do
          {:ok, %{request_count: 2, tool_calls: 1, messages: messages}} when mode == :transform ->
            messages

          {:error, %{reason: reason, partial: %{request_count: 1, tool_calls: 1} = partial}} ->
            assert reason ==
                     {:capability_failed, AfterTool, :after_tool_call,
                      {:read_only, :payload_omitted}}

            partial.messages
        end

      assert [%Part.ToolReturn{status: :succeeded, content: ^expected, payload_omitted: nil}] =
               for(%Part.ToolReturn{} = part <- ExAgent.Message.parts(messages), do: part)

      assert {:ok, _} = messages |> ExAgent.Message.to_json() |> ExAgent.Message.from_json()

      if opts != [] do
        assert {:ok, %{record: record}} = Continuation.get(store, id, diagnostics: true)

        assert [%{"state" => "confirmed", "outcome" => %{"status" => "succeeded"}}] =
                 for(
                   effect <- Map.values(record["execution"]["effects"]),
                   effect["intent"]["kind"] == "tool",
                   do: effect
                 )
      end

      assert_received :first_effect
      assert_received :after_first
      refute_received :first_effect
    end
  end

  test "owner death between raw ACK and final hook retains raw data without replaying effect or hook",
       %{store: store} do
    owner = self()
    a = after_agent(owner, :block)
    cfg = %{config(store) | active_time_limit_ms: nil, lease_ms: 500}
    {pid, monitor} = spawn_monitor(fn -> ExAgent.run(a, "raw", continuation: cfg) end)
    assert_receive :first_effect
    assert_receive :after_first
    {:ok, %{record: raw}} = Continuation.get(store, "conversation", diagnostics: true)
    [effect] = for {_, e} <- raw["execution"]["effects"], e["intent"]["kind"] == "tool", do: e
    assert effect["outcome"]["data"]["phase"] == "raw"
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^pid, :killed}
    wait_until(raw["execution"]["lease_until"])

    {:ok, %{record: recovered}} =
      Continuation.recover(store, "conversation", administrative(raw, "recover-raw"))

    reference = Record.runtime_reference(recovered, "conversation")

    assert {:ok, %{status: :succeeded, tool_calls: 1, request_count: 2}} =
             ExAgent.resume(a, reference, continuation: cfg)

    refute_receive :first_effect
    refute_receive :after_first
  end

  test "lost finalization ACK retries data only and resumes from final content without a hook replay",
       %{store: store} do
    {:ok, fault} = Agent.start_link(fn -> {"finalize_call", :after} end)
    faulty = Store.scoped({FaultStore, {__MODULE__, fault}}, "runtime")
    a = after_agent(self(), :transform)
    cfg = %{config(faulty) | active_time_limit_ms: nil, lease_ms: 500}
    assert {:error, error} = ExAgent.run(a, "final ACK", continuation: cfg)
    assert_receive :first_effect
    assert_receive :after_first
    assert error.partial.continuation_checkpoint["command"]["operation"] == "finalize_call"

    assert {:ok, %{record: committed, replayed: true}} =
             Continuation.retry_checkpoint(store, error.partial.continuation_checkpoint)

    wait_until(committed["execution"]["lease_until"])

    {:ok, %{record: recovered}} =
      Continuation.recover(store, "conversation", administrative(committed, "recover-final"))

    reference = Record.runtime_reference(recovered, "conversation")

    assert {:ok, result} = ExAgent.resume(a, reference, continuation: cfg)

    assert Enum.any?(
             ExAgent.Message.parts(result.messages),
             &match?(%Part.ToolReturn{content: "transformed"}, &1)
           )

    refute_receive :first_effect
    refute_receive :after_first
    Agent.stop(fault)
  end

  defp after_agent(owner, mode) do
    tool =
      Tool.new(
        name: "first",
        parameters_json_schema: %{"type" => "object"},
        call: fn _, _ ->
          send(owner, :first_effect)
          "raw"
        end
      )

    model = %ExAgent.Models.Test{
      script: [
        {:tool_calls,
         [%Part.ToolCall{tool_name: "first", tool_call_id: "first-call", args: %{}}]},
        "done"
      ]
    }

    ExAgent.new(model: model, tools: [tool], capabilities: [%AfterTool{owner: owner, mode: mode}])
  end

  defp import_record(store, record) do
    key = {store.namespace, :agent, "conversation"}
    {:ok, bytes} = ExAgent.Continuation.Record.encode(record, key)
    {:ok, physical} = ExAgent.Continuation.Record.key(key)
    :ets.insert(__MODULE__, {physical, bytes})
  end

  defp drain_binding_calls(count \\ 0) do
    receive do
      :binding_called -> drain_binding_calls(count + 1)
    after
      0 -> count
    end
  end

  defp administrative(record, operation),
    do: [
      record_id: record["record_id"],
      revision: record["revision"],
      operation_id: operation,
      actor: :host,
      authorize: fn :host, _, _ -> {:ok, "operator"} end,
      diagnostics: true
    ]

  defp wait_until(time) do
    receive do
    after
      max(time - System.system_time(:millisecond), 0) -> :ok
    end
  end

  defp agent(owner) do
    tool =
      Tool.new(
        name: "effect",
        parameters_json_schema: %{"type" => "object"},
        call: fn _, _ ->
          send(owner, :effect)
          {:ok, "saved"}
        end
      )

    model = %ExAgent.Models.Test{
      script: [
        fn _, _ ->
          send(owner, :model_first)

          %Response{
            finish_reason: :tool_calls,
            parts: [%Part.ToolCall{tool_name: "effect", tool_call_id: "call", args: %{}}]
          }
        end,
        fn _, _ ->
          send(owner, :model_second)
          "done"
        end
      ]
    }

    ExAgent.new(model: model, tools: [tool])
  end

  defp advisor_agent(owner, limits) do
    advisor_model = %ExAgent.Models.Test{
      usage: %ExAgent.Message.Usage{input_tokens: 1, output_tokens: 1},
      script: [
        fn _, params ->
          send(owner, {:advisor_request, params.deadline})
          "advice"
        end
      ]
    }

    advisor = Tool.Advisor.new(model: advisor_model)

    call = %Part.ToolCall{
      tool_name: advisor.name,
      tool_call_id: "consult",
      args: %{question: "q"}
    }

    model = %ExAgent.Models.Test{
      usage: %ExAgent.Message.Usage{input_tokens: 1, output_tokens: 1},
      script: [
        fn _, params ->
          send(owner, {:advisor_parent_request, params.deadline})
          {:tool_calls, [call]}
        end,
        "done"
      ]
    }

    ExAgent.new(model: model, tools: [advisor], usage_limits: limits)
  end

  defp judge_agent(owner, reviewer, limits) do
    check = ExAgent.Judge.output_validator(model: reviewer, criteria: "Includes the count.")

    call = %Part.ToolCall{
      tool_name: "final_result",
      tool_call_id: "answer",
      args: %{"count" => 7}
    }

    model = %ExAgent.Models.Test{
      usage: %ExAgent.Message.Usage{input_tokens: 1, output_tokens: 1},
      script: [
        fn _, params ->
          send(owner, {:judge_executor, params.deadline})
          {:tool_calls, [call]}
        end
      ]
    }

    ExAgent.new(
      model: model,
      output: TypedOutput,
      output_mode: :tool,
      output_validators: [check],
      usage_limits: limits
    )
  end

  defp config(store),
    do: %{
      store: store,
      id: "conversation",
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

  defp approve(store, record, reference) do
    [{id, approval}] = Map.to_list(record["execution"]["progress"]["approvals"])

    {:ok, %{record: approved}} =
      ExAgent.Test.Review.decide(store, reference.id, :approve,
        record_id: record["record_id"],
        revision: record["revision"],
        operation_id: "approve",
        approval_id: id,
        payload_hash: approval["payload_hash"],
        actor: :trusted,
        authorize: fn :trusted, :approve, _ -> {:ok, "human"} end
      )

    %{reference | revision: approved["revision"]}
  end
end
