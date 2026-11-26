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

      create :create do
        accept([:title])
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

      read :internal_read do
        public?(false)
      end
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

  test "a durable run records an uncertain Ash write and refuses a read-only retry" do
    tool = ExAgentAsh.from_action(Note, :uncertain)
    call = %ToolCall{tool_name: tool.name, tool_call_id: "write", args: %{}}
    agent = ExAgent.new(model: %Test{script: [{:tool_calls, [call]}, "Done"]}, tools: [tool])
    store = Store.scoped(:ets, "ash-integration")
    id = "write-#{System.unique_integer([:positive, :monotonic])}"
    ref = %{"id" => "ash-integration", "version" => "1"}

    config = %{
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

  defp ctx(tenant), do: %RunContext{deps: %{actor: %{role: :editor}, tenant: tenant}}
end
