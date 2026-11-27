defmodule ExAgent.Continuation.Frame.Approvals do
  @moduledoc false

  alias ExAgent.{Message, Permissions, Retention}
  alias ExAgent.Continuation.{Approval, Authority, ToolEvidence}
  alias ExAgent.Continuation.Frame.Tree

  def batch_bindings10?(record, batch) do
    data = Tree.request_data10(record, batch["run_id"], batch["request_id"])

    # An unoffered name has one budget per batch: zero if 2.x opened it, the
    # default tool budget otherwise.
    unknown =
      for {name, limit} <- batch["limits"],
          is_nil(data["tool_descriptors"][name]),
          uniq: true,
          do: limit["max_retries"]

    Enum.all?(batch["limits"], fn {name, limit} ->
      d = data["tool_descriptors"][name]

      limit["schema_hash"] === data["tools"][name] and
        (is_nil(d) or limit["max_retries"] === d["max_retries"])
    end) and
      Enum.any?(
        [[], [0], [ExAgent.Continuation.ToolEvidence.unknown_tool_retries()]],
        &(&1 === unknown)
      ) and
      Enum.all?(batch["calls"], fn {id, c} ->
        limit =
          record["execution"]["progress"]["runtime"]["children"][batch["run_id"]]["frame"][
            "tool_return_bytes"
          ]

        true =
          Enum.all?([c["result"], c["raw"]["result"]], &(is_nil(&1) or byte_size(&1) <= limit))

        true =
          Enum.all?([c["result"], c["raw"]["result"]], fn bytes ->
            if is_nil(bytes),
              do: true,
              else:
                match?(
                  {:ok, [%Message.Request{parts: [%Message.Part.ToolReturn{usage: nil}]}]},
                  Message.from_json(bytes)
                )
          end)

        if is_nil(c["binding"]) do
          true
        else
          b = c["binding"]
          d = data["tool_descriptors"][b["tool_name"]]

          is_map(d) and d["kind"] == "function" and d["requires_deferral"] != true and
            (c["source"]["kind"] not in ~w(effect child) or
               authorized10?(
                 record,
                 batch["run_id"],
                 batch["request_id"],
                 id,
                 b,
                 &recorded_edit?/4
               )) and
            ExAgent.Tool.validate_args(
              %ExAgent.Tool{
                name: b["tool_name"],
                parameters_json_schema: d["definition"]["parameters"]
              },
              b["args"]
            ) == {:ok, b["args"]}
        end
      end)
  end

  def permission10(record, run, request, %{"tool_name" => name, "args" => args}) do
    matches = Enum.map(policies10(record, run), &Permissions.match_rule(&1, name, args))
    descriptor = Tree.request_data10(record, run, request)["tool_descriptors"][name]
    Permissions.intersect(matches, descriptor["requires_approval"] == true)
  end

  def authorized10?(record, run, request, id, binding),
    do: authorized10?(record, run, request, id, binding, &Permissions.permits_edit?/4)

  defp authorized10?(record, run, request, id, binding, permits_edit?) do
    case permission10(record, run, request, binding) do
      {:allow, _} ->
        true

      {:deny, _} ->
        false

      {:ask, _} ->
        key = Tree.journal_id(run, request, "approval", id)
        approval = record["execution"]["progress"]["approvals"][key]

        Approval.approved?(approval) and
          Map.take(approval, ~w(tool_name args schema_hash)) ===
            Map.take(binding, ~w(tool_name args schema_hash)) and
          (not Approval.edited?(approval) or
             Enum.all?(policies10(record, run), fn permissions ->
               permits_edit?.(
                 permissions,
                 binding["tool_name"],
                 binding["args"],
                 Approval.approved_args(approval)
               )
             end))
    end
  end

  defp recorded_edit?(permissions, name, original, edited) do
    if Permissions.comparators?(permissions) do
      Permissions.permits_edit?(permissions, name, original, edited)
    else
      legacy_recorded_edit?(permissions, name, original, edited)
    end
  end

  # A certified dispatch already persisted on an older reader may have
  # crossed two ask rules. Keep the historical evidence readable.
  defp legacy_recorded_edit?(permissions, name, original, edited) do
    case Permissions.decide(permissions, name, edited) do
      :allow -> true
      :ask -> Permissions.decide(permissions, name, original) == :ask
      :deny -> false
    end
  end

  defp policies10(record, run) do
    record["execution"]["progress"]["runtime"]["authority"][run]["policies"]
    |> Enum.map(&Authority.policy_load/1)
  end

  # Frame 3 stores the local policy on each node. Frame 10/11 certify the
  # effective intersection on the leaf's authority record.
  defp approval_policies(%{"record_version" => 2} = record, run), do: policies10(record, run)

  defp approval_policies(record, run) do
    root = record["execution"]["progress"]["runtime"]
    approval_policies3(root, run)
  end

  defp approval_policies3(%{"run_id" => run} = root, run),
    do: [Authority.policy_load(root["permissions"])]

  defp approval_policies3(root, run) do
    child = root["children"][run]

    [
      Authority.policy_load(child["frame"]["permissions"])
      | approval_policies3(root, child["parent_run_id"])
    ]
  end

  def check_approval_edit(
        %{"execution" => %{"progress" => %{"runtime" => %{"frame_version" => version}}}} =
          record,
        approval,
        args
      )
      when version in [3, 10, 11] do
    name = approval["tool_name"]
    original = approval["args"]

    Enum.reduce_while(approval_policies(record, approval["run_id"]), :ok, fn policy, :ok ->
      {action, rule} = match = Permissions.match_rule(policy, name, args)

      if action != :deny and match === Permissions.match_rule(policy, name, original) do
        {:cont, :ok}
      else
        {:halt, {:error, {:permission_rule_changed, %{permission_rule: rule}}}}
      end
    end)
  end

  def check_approval_edit(_record, _approval, _args), do: :ok

  # The batch and the approval keep the original prepared binding. Only the
  # dispatch intent and the callable take the separately approved arguments.
  def reviewed_args10(record, run, request, id) do
    if approvals = record["execution"]["progress"]["approvals"] do
      approval = approvals[Tree.journal_id(run, request, "approval", id)]
      if Approval.edited?(approval), do: Approval.approved_args(approval)
    end
  end

  def dispatch_binding10(record, run, request, id, binding) do
    case reviewed_args10(record, run, request, id) do
      nil -> binding
      args -> %{binding | "args" => args}
    end
  end

  def plan_limits10(
        record,
        %{"tool_name" => "write_todos", "run_id" => run, "call_id" => call} = a
      ) do
    Enum.find_value(record["execution"]["progress"]["runtime"]["tool_batches"], fn {_, batch} ->
      request = batch["request_id"]

      if batch["run_id"] == run and Tree.journal_id(run, request, "approval", call) == a["id"] do
        case Tree.request_data10(record, run, request)["plan_projection"]["policy"] do
          %{"allow_edit" => true} = policy -> policy
          _ -> nil
        end
      end
    end)
  end

  def plan_limits10(_, _), do: nil

  def valid_plan_edit10?(record, approval, %{"items" => items} = args) when map_size(args) == 1 do
    with %{"max_items" => n, "max_bytes" => b} <- plan_limits10(record, approval) do
      limit =
        Tree.node(record["execution"]["progress"]["runtime"], approval["run_id"])["limits"][
          "max_payload_bytes"
        ]

      ExAgent.Plan.valid?(%ExAgent.Plan{max_items: n, max_bytes: b}, items) and
        is_integer(limit) and Retention.bytes(args) <= limit
    else
      _ -> false
    end
  end

  def valid_plan_edit10?(_, _, _), do: false

  def approvals10?(record) do
    root = record["execution"]["progress"]["runtime"]
    approvals = Map.get(record["execution"]["progress"], "approvals", %{})

    Enum.all?(approvals, fn {id, a} ->
      a["requested_revision"] <= record["revision"] and
        (not Approval.edited?(a) or valid_plan_edit10?(record, a, Approval.approved_args(a))) and
        Enum.any?(record["receipts"], fn {_, receipt} ->
          receipt["operation"] == "pause" and receipt["revision"] == a["requested_revision"]
        end) and
        Enum.any?(root["tool_batches"], fn {_, batch} ->
          c = batch["calls"][a["call_id"]]

          approval_binding?(record, batch, id, a) and c["binding"]["args"] === a["args"] and
            (is_nil(a["permission_rule"]) or
               permission10(record, batch["run_id"], batch["request_id"], c["binding"]) ===
                 {:ask, a["permission_rule"]}) and
            (c["state"] in ~w(approval blocked) or ExAgent.Continuation.Approval.approved?(a) or
               (ExAgent.Continuation.Approval.denied?(a) and c["state"] == "settled" and
                  c["source"]["reason"] == "reviewer_denied"))
        end)
    end) and
      (record["execution"]["state"] != "pending" or
         Enum.all?(root["tool_batches"], fn {_, b} ->
           Enum.all?(b["calls"], fn {id, c} ->
             c["state"] != "approval" or
               Map.has_key?(
                 approvals,
                 Tree.journal_id(b["run_id"], b["request_id"], "approval", id)
               )
           end)
         end))
  end

  defp approval_binding?(record, batch, id, approval) do
    root = record["execution"]["progress"]["runtime"]
    child = root["children"][batch["run_id"]]

    approval["run_id"] == batch["run_id"] and
      id == Tree.journal_id(batch["run_id"], batch["request_id"], "approval", approval["call_id"]) and
      approval["definition"] === child["definition"] and
      approval["policy"] === child["policy"] and
      is_binary(approval["schema_hash"]) and
      approval["schema_hash"] === child["frame"]["selected_tools"][approval["tool_name"]] and
      approval["schema_hash"] === batch["limits"][approval["tool_name"]]["schema_hash"] and
      Enum.any?(ToolEvidence.calls(record, batch), fn call ->
        call.tool_call_id == approval["call_id"] and call.tool_name == approval["tool_name"]
      end)
  end
end
