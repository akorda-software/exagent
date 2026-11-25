defmodule ExAgent.DurableHookResumeTest do
  # Frame10/11 journal the effective arguments at preparation: a resumed call
  # that was prepared or awaiting approval does not run `before_tool_call` again.
  use ExUnit.Case, async: false

  alias ExAgent.Coordination.{Composition, Flow}
  alias ExAgent.Message.Part
  alias ExAgent.{Permissions, SequenceApprovalFixture, Store, Tool}

  defmodule Deny do
    use ExAgent.Capability
    defstruct []

    def before_tool_call(_cap, _call, _ctx), do: {:skip, {:deny, "Denied by capability."}}
  end

  defmodule Observer do
    use ExAgent.Capability
    defstruct [:owner]
    def after_run(%{owner: owner}, terminal), do: send(owner, {:closed_leaf, terminal})
  end

  setup do
    start_supervised!({Store.ETS, table: __MODULE__})
    %{store: Store.scoped({Store.ETS, __MODULE__}, "hook-resume")}
  end

  defp definition(module, owner, capabilities) do
    echo =
      Tool.new(
        name: "echo",
        takes_ctx: false,
        parameters_json_schema: %{"type" => "object"},
        call: fn _ ->
          send(owner, :effect)
          "ok"
        end
      )

    answer = fn messages, _ ->
      send(
        owner,
        {:returns, for(%Part.ToolReturn{} = r <- ExAgent.Message.parts(messages), do: r.status)}
      )

      "done"
    end

    step = %{
      id: "A",
      agent:
        ExAgent.new(
          model: %ExAgent.Models.Test{
            script: [
              {:tool_calls, [%Part.ToolCall{tool_name: "echo", tool_call_id: "c1", args: %{}}]},
              answer
            ]
          },
          tools: [echo],
          capabilities: capabilities
        ),
      definition: %{id: "leaf", version: "1"},
      policy: %{id: "policy", version: "1"},
      model_ref: %{id: "model", version: "1"},
      output_ref: %{id: "output", version: "1"},
      model_codec: %{
        dump: fn m -> {:ok, %{"index" => m.index}} end,
        load: fn m, %{"index" => i} -> {:ok, %{m | index: i}} end
      }
    }

    kind = if module == Flow, do: :parallel, else: :sequence
    module.new(kind: kind, id: "hooks", version: "1", steps: [step])
  end

  for module <- [Composition, Flow] do
    @tag workflow: module
    test "#{inspect(module)} runs an approved call with its journaled arguments",
         %{store: store, workflow: module} do
      owner = self()

      opts = [
        continuation: %{
          store: store,
          id: "run",
          policy: %{"id" => "policy", "version" => "1"},
          durability: :ephemeral,
          expires_at: nil,
          lease_ms: 60_000
        },
        step_options: %{"A" => [permissions: Permissions.new!(rules: [{"echo", :ask}])]}
      ]

      observer = %Observer{owner: owner}

      assert {:ok, %{status: :paused}} =
               module.run(definition(module, owner, [observer]), "go", opts)

      assert_received {:closed_leaf, %ExAgent.Result{status: :paused, run_id: leaf_id}}
      refute_received :effect

      {:ok, record} = Store.load_record(store, :agent, "run")
      [{id, _}] = Map.to_list(record["execution"]["progress"]["approvals"])
      {:ok, %{record: decided}} = SequenceApprovalFixture.decide(store, record, id)

      # A capability added after the pause does not reopen the journaled call.
      assert {:ok, %{status: :succeeded}} =
               module.resume(
                 definition(module, owner, [%Deny{}, observer]),
                 SequenceApprovalFixture.reference(decided),
                 opts
               )

      assert_received :effect
      assert_received {:closed_leaf, %ExAgent.Result{status: :succeeded, run_id: ^leaf_id}}
      refute_received {:closed_leaf, _}
      assert_received {:returns, [:succeeded]}
    end
  end
end
