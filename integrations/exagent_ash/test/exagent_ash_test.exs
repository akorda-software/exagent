defmodule ExAgentAshTest do
  use ExUnit.Case, async: true

  alias ExAgent.{Continuation, Models.Test, RunContext, Store, Tool}
  alias ExAgent.Message.Part.{ToolCall, ToolReturn}

  defmodule Domain do
    use Ash.Domain, otp_app: :exagent_ash, validate_config_inclusion?: false

    resources do
      resource(ExAgentAshTest.Note)
    end
  end

  defmodule Note do
    use Ash.Resource,
      domain: Domain,
      data_layer: Ash.DataLayer.Ets,
      authorizers: [Ash.Policy.Authorizer]

    attributes do
      uuid_primary_key(:id)

      attribute(:title, :string,
        public?: true,
        allow_nil?: false,
        constraints: [min_length: 2, length_count: :codepoints]
      )

      attribute(:internal, :string, default: "internal-value")
      attribute(:secret, :string, public?: true, sensitive?: true, default: "secret-value")
      attribute(:account, :string, allow_nil?: false)
      attribute(:dispatch_key, :string)
    end

    multitenancy do
      strategy(:attribute)
      attribute(:account)
    end

    policies do
      policy always() do
        authorize_if(actor_attribute_equals(:role, :editor))
      end
    end

    actions do
      defaults([:read, :destroy])

      read :by_title do
        get?(true)
        argument(:title, :string, allow_nil?: false, description: "Exact title")
        filter(expr(title == ^arg(:title)))
      end

      read :paged do
        pagination(keyset?: true, required?: true, default_limit: 1)
      end

      read :by_dispatch do
        get?(true)
        argument(:key, :string, allow_nil?: false)
        filter(expr(dispatch_key == ^arg(:key)))
      end

      create :create do
        accept([:title])

        validate(fn changeset, _ ->
          if Ash.Changeset.get_attribute(changeset, :title) == "Reserved",
            do: {:error, field: :title, message: "private validation detail"},
            else: :ok
        end)
      end

      create :record_write do
        accept([:title, :dispatch_key])
      end

      update :rename do
        accept([:title])
      end

      action :announce, :map do
        argument(:labels, {:array, :string}, allow_nil?: false, constraints: [min_length: 1])

        argument(:format, :atom,
          allow_nil?: false,
          constraints: [one_of: [:brief, :full]],
          default: :brief
        )

        argument(:private_flag, :boolean, public?: false, default: false)

        run(fn input, context ->
          {:ok,
           %{
             "labels" => input.arguments.labels,
             "format" => Atom.to_string(input.arguments.format),
             "tenant" => context.tenant,
             "role" => Atom.to_string(context.actor.role)
           }}
        end)
      end

      action :uncertain do
        run(fn _input, context ->
          if observer = context.actor[:observer], do: send(observer, :ash_write)
          {:error, "sensitive service diagnostic"}
        end)
      end

      action :forbidden_after_dispatch do
        run(fn _input, context ->
          send(context.actor.observer, :ash_write)
          {:error, Ash.Error.Forbidden.DomainRequiresAuthorization.exception(domain: Domain)}
        end)
      end

      action :lose_ack do
        run(fn input, context ->
          dispatch_key = get_in(input.context, [:exagent, :idempotency_key])

          if observer = context.actor[:observer],
            do: send(observer, {:ash_dispatch, dispatch_key})

          with key when is_binary(key) <- dispatch_key do
            opts = [actor: context.actor, tenant: context.tenant, authorize?: true]

            __MODULE__
            |> Ash.Changeset.for_create(:record_write, %{title: "Saved", dispatch_key: key}, opts)
            |> Ash.create!(opts)
          end

          {:error, "lost receipt"}
        end)
      end

      read :internal_read do
        public?(false)
      end
    end
  end

  test "offers public domain actions and approves writes by default" do
    tools = ExAgentAsh.tools(Domain)
    assert Enum.any?(tools, &match?(%{name: "note_by_title", effect: :read}, &1))
    assert Enum.any?(tools, &match?(%{name: "note_destroy", effect: :write}, &1))
    refute Enum.any?(tools, &(&1.name == "note_internal_read"))
    assert Enum.all?(tools, &(&1.requires_approval == (&1.effect == :write)))

    assert [%{name: "find", requires_approval: true}, %{requires_approval: false}] =
             ExAgentAsh.tools(
               [
                 {Note, :by_title, name: "find", requires_approval: true},
                 {Note, :create}
               ],
               requires_approval: false
             )

    assert_raise ArgumentError, ~r/public Ash action/, fn ->
      ExAgentAsh.tools([{Note, :internal_read}])
    end

    assert_raise ArgumentError, ~r/unique names/, fn ->
      ExAgentAsh.tools([{Note, :create}, {Note, :create}])
    end

    assert_raise ArgumentError, ~r/expected.*boolean/, fn ->
      ExAgentAsh.tools([], requires_approval: nil)
    end
  end

  test "derives closed schemas from public arguments, accepted attributes and identity" do
    read = ExAgentAsh.from_action(Note, :by_title)
    assert read.name == "note_by_title"
    assert read.effect == :read

    assert read.parameters_json_schema["properties"]["input"]["properties"]["title"][
             "description"
           ] ==
             "Exact title"

    assert {:ok, _} = Tool.validate_args(read, %{"input" => %{"title" => "Example"}})
    assert {:error, _} = Tool.validate_args(read, %{"input" => %{}})

    assert {:error, _} =
             Tool.validate_args(read, %{"actor" => "other", "input" => %{"title" => "Example"}})

    create = ExAgentAsh.from_action(Note, :create, requires_approval: true)
    assert create.effect == :write
    assert create.requires_approval
    assert {:ok, _} = Tool.validate_args(create, %{"input" => %{"title" => "Valid"}})
    assert {:error, _} = Tool.validate_args(create, %{"input" => %{"title" => "X"}})

    assert {:error, _} =
             Tool.validate_args(create, %{
               "input" => %{"title" => "Valid", "internal" => "hidden"}
             })

    update = ExAgentAsh.from_action(Note, :rename)
    assert update.parameters_json_schema["required"] == ["primary_key"]
    assert {:error, _} = Tool.validate_args(update, %{"id" => Ash.UUID.generate()})

    generic = ExAgentAsh.from_action(Note, :announce)
    assert generic.effect == :write
    refute generic.requires_approval
    assert {:ok, _} = Tool.validate_args(generic, %{"input" => %{"labels" => ["one"]}})
    assert {:error, _} = Tool.validate_args(generic, %{"input" => %{"labels" => []}})

    assert {:error, _} =
             Tool.validate_args(generic, %{"input" => %{"labels" => ["one"], "format" => "other"}})

    assert {:error, _} =
             Tool.validate_args(generic, %{
               "input" => %{"labels" => ["one"], "private_flag" => true}
             })

    assert_raise ArgumentError, fn -> ExAgentAsh.from_action(Note, :absent) end
    assert_raise ArgumentError, fn -> ExAgentAsh.from_action(Note, :internal_read) end
  end

  test "run invokes a real Ash action with the host's actor, tenant and omitted defaults" do
    tool = ExAgentAsh.from_action(Note, :announce)

    call = %ToolCall{
      tool_name: tool.name,
      tool_call_id: "announce",
      args: %{"input" => %{"labels" => ["one"]}}
    }

    agent = ExAgent.new(model: %Test{script: [{:tool_calls, [call]}, "Done"]}, tools: [tool])

    assert {:ok, result} =
             ExAgent.run(agent, "Announce", deps: %{actor: %{role: :editor}, tenant: "room"})

    assert [%ToolReturn{content: content}] =
             for(%{parts: parts} <- result.new_messages, %ToolReturn{} = part <- parts, do: part)

    assert content == %{
             "labels" => ["one"],
             "format" => "brief",
             "tenant" => "room",
             "role" => "editor"
           }

    assert {:error, :ash_context_missing} = tool.call.(%RunContext{}, %{})
  end

  test "CRUD uses checked primary keys in the same tenant and projects only public safe data" do
    tenant = "tenant-#{System.unique_integer([:positive])}"
    ctx = ctx(tenant)
    other = ctx("other-#{tenant}")
    denied = %RunContext{deps: %{actor: %{role: :visitor}, tenant: tenant}}
    create = ExAgentAsh.from_action(Note, :create)
    lookup = ExAgentAsh.from_action(Note, :by_title)
    page = ExAgentAsh.from_action(Note, :paged)
    update = ExAgentAsh.from_action(Note, :rename)
    destroy = ExAgentAsh.from_action(Note, :destroy)

    assert {:ok, %{"id" => id, "title" => "Original"} = record} =
             create.call.(ctx, %{"input" => %{"title" => "Original"}})

    assert Map.keys(record) |> Enum.sort() == ["id", "title"]
    assert {:ok, ^record} = lookup.call.(ctx, %{input: %{title: "Original"}})
    assert {:ok, nil} = lookup.call.(other, %{"input" => %{"title" => "Original"}})
    assert {:tool_error, _} = lookup.call.(denied, %{"input" => %{"title" => "Original"}})

    assert {:ok, _} = create.call.(ctx, %{"input" => %{"title" => "Second"}})
    assert {:ok, %{"results" => [%{"id" => _}], "more" => true}} = page.call.(ctx, %{})

    target = %{"primary_key" => %{"id" => id}}
    rename = Map.put(target, "input", %{"title" => "Renamed"})
    assert {:tool_error, _} = update.call.(other, rename)
    assert {:ok, %{"id" => ^id, "title" => "Renamed"}} = update.call.(ctx, rename)
    assert {:ok, %{"destroyed" => true}} = destroy.call.(ctx, target)
    assert {:ok, nil} = lookup.call.(ctx, %{"input" => %{"title" => "Renamed"}})
  end

  test "generic errors after dispatch leave a write uncertain without exposing Ash errors" do
    tool = ExAgentAsh.from_action(Note, :uncertain)
    assert {:unknown, :ash_action_failed} = tool.call.(ctx("room"), %{})
  end

  test "a pre-dispatch validation failure settles an approved write as a tool error" do
    tenant = "invalid-#{System.unique_integer([:positive])}"
    [tool] = ExAgentAsh.tools([{Note, :create}])
    args = %{"input" => %{"title" => "Reserved"}}
    assert {:ok, _} = Tool.validate_args(tool, args)

    call = %ToolCall{tool_name: tool.name, tool_call_id: "create", args: args}
    agent = ExAgent.new(model: %Test{script: [{:tool_calls, [call]}, "Done"]}, tools: [tool])
    store = Store.scoped(:ets, tenant)
    cfg = config(store, "invalid-write")
    deps = %{actor: %{role: :editor}, tenant: tenant}
    opts = [deps: deps, continuation: cfg]

    assert {:ok, %{status: :paused}} = ExAgent.run(agent, "Write", opts)
    assert {:ok, [request]} = Continuation.pending(store, cfg.id)

    assert {:ok, %{continuation: ready}} =
             Continuation.decide(store, request, :approve,
               actor: :reviewer,
               authorize: fn :reviewer, :approve, _ -> {:ok, "reviewer"} end
             )

    assert {:ok, %{output: "Done", messages: messages}} = ExAgent.resume(agent, ready, opts)

    assert [%ToolReturn{status: :tool_error, content: content}] =
             for(%ToolReturn{} = part <- ExAgent.Message.parts(messages), do: part)

    assert content == "Ash rejected the action input. Check the arguments and try again."
    assert {:ok, %{status: :completed, retryable_effects: []}} = Continuation.get(store, cfg.id)
    assert [] == Ash.read!(Note, tenant: tenant, actor: deps.actor)
  end

  test "only the pre-dispatch policy denial confirms that a write did not run" do
    [tool] = ExAgentAsh.tools([{Note, :forbidden_after_dispatch}])
    deps = %{actor: %{role: :editor, observer: self()}, tenant: "room"}
    ctx = %RunContext{deps: deps}
    denied = %RunContext{deps: %{actor: nil, tenant: "room", authorize?: false}}

    assert {:tool_error, "Ash did not authorize this action."} = tool.call.(denied, %{})
    refute_received :ash_write

    assert {:unknown, :ash_action_failed} = tool.call.(ctx, %{})
    assert_received :ash_write
  end

  test "invalid configuration identifies the option without disclosing its value" do
    error =
      assert_raise ArgumentError, fn ->
        ExAgentAsh.from_action(Note, :create, reconcile: "private-option-value")
      end

    assert Exception.message(error) =~ ":reconcile"
    refute Exception.message(error) =~ "private-option-value"
  end

  test "a C7 write can reconcile a lost Ash receipt by its original key in the same tenant" do
    tenant = "reconcile-#{System.unique_integer([:positive])}"
    actor = %{role: :editor, observer: self()}

    reconciler = fn tenant ->
      fn key ->
        opts = [actor: actor, tenant: tenant, authorize?: true]
        query = Ash.Query.for_read(Note, :by_dispatch, %{key: key}, opts)

        case Ash.read_one(query, opts) do
          {:ok, %Note{title: title}} -> {:confirmed, %{"status" => "succeeded", "data" => title}}
          _ -> :unknown
        end
      end
    end

    tool = ExAgentAsh.from_action(Note, :lose_ack, reconcile: reconciler.(tenant))
    call = %ToolCall{tool_name: tool.name, tool_call_id: "write", args: %{}}
    agent = ExAgent.new(model: %Test{script: [{:tool_calls, [call]}, "Done"]}, tools: [tool])
    store = Store.scoped(:ets, tenant)
    id = "reconcile"
    config = config(store, id)
    deps = %{actor: actor, tenant: tenant}

    assert {:error, _} = ExAgent.run(agent, "Write", deps: deps, continuation: config)
    assert_received {:ash_dispatch, key}
    assert is_binary(key)

    assert {:ok, %{status: :uncertain, record_id: record, revision: revision, effects: effects}} =
             Continuation.get(store, id)

    assert %{effect_id: effect, idempotency_key: ^key} =
             Enum.find(effects, &(&1.effect == :write))

    opts = [
      actor: "operator",
      authorize: fn "operator", :reconcile_tool, _ -> {:ok, "operator"} end,
      record_id: record,
      revision: revision,
      operation_id: "read-receipt"
    ]

    assert {:error, :no_reconciler} =
             Continuation.reconcile_tool(
               store,
               id,
               effect,
               [tool: ExAgentAsh.from_action(Note, :lose_ack)] ++ opts
             )

    other_tool =
      ExAgentAsh.from_action(Note, :lose_ack, reconcile: reconciler.("other-#{tenant}"))

    assert {:error, :execution_uncertain} =
             Continuation.reconcile_tool(store, id, effect, [tool: other_tool] ++ opts)

    assert {:ok, %{status: :ready, continuation: ready}} =
             Continuation.reconcile_tool(store, id, effect, [tool: tool] ++ opts)

    assert {:ok, %{output: "Done"}} =
             ExAgent.resume(agent, ready, continuation: config, deps: deps)

    refute_received {:ash_dispatch, _}
  end

  test "a durable run records an uncertain Ash write and refuses a read-only retry" do
    tool = ExAgentAsh.from_action(Note, :uncertain)
    call = %ToolCall{tool_name: tool.name, tool_call_id: "write", args: %{}}
    agent = ExAgent.new(model: %Test{script: [{:tool_calls, [call]}, "Done"]}, tools: [tool])
    store = Store.scoped(:ets, "ash-integration")
    id = "write-#{System.unique_integer([:positive, :monotonic])}"
    config = config(store, id)

    deps = %{actor: %{role: :editor, observer: self()}, tenant: "room"}
    assert {:error, _} = ExAgent.run(agent, "Write", deps: deps, continuation: config)
    assert_received :ash_write

    assert {:ok, info} = Continuation.get(store, id, diagnostics: true)
    assert %{status: :uncertain, retryable_effects: [binding], effects: effects} = info
    assert Enum.any?(effects, &(&1.effect == :write and &1.status == :unknown))

    assert {:error, :invalid_effect_retry} =
             Continuation.retry_effect(store, id, binding,
               actor: "operator",
               authorize: fn actor, _, _ -> {:ok, actor} end,
               record_id: info.record_id,
               revision: info.revision,
               operation_id: "read-only-retry"
             )

    refute_received :ash_write
  end

  defp config(store, id) do
    ref = %{"id" => "ash-integration", "version" => "1"}

    %{
      store: store,
      id: id,
      definition: ref,
      policy: ref,
      model_ref: ref,
      model_codec: %{
        dump: fn model -> {:ok, %{"index" => model.index}} end,
        load: fn model, %{"index" => index} -> {:ok, %{model | index: index}} end
      },
      durability: :ephemeral,
      expires_at: nil,
      lease_ms: 30_000
    }
  end

  defp ctx(tenant), do: %RunContext{deps: %{actor: %{role: :editor}, tenant: tenant}}
end
