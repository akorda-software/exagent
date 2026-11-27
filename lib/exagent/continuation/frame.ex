defmodule ExAgent.Continuation.Frame do
  @moduledoc false

  alias ExAgent.Continuation.Frame.{
    Approvals,
    Delegation,
    Inventory,
    Node,
    Position,
    Tree,
    Workflow,
    WorkflowEvidence
  }

  def validate(frame, previous \\ nil)

  def validate(%{"frame_version" => version} = frame, previous) when version in [10, 11],
    do: Workflow.validate(frame, previous)

  def validate(frame, _), do: Node.validate(frame)

  def validate_child_binding(
        %{
          "execution" => %{
            "progress" => %{"runtime" => %{"frame_version" => durable_version} = root}
          }
        } = record,
        id
      )
      when durable_version in [10, 11] do
    if Map.has_key?(root["children"], id),
      do: WorkflowEvidence.certify(record),
      else: {:error, :invalid_composition_node}
  end

  defdelegate validate_child_binding(record, id), to: Delegation

  defdelegate capture(state, config, cursor, children \\ %{}, previous_tools \\ %{}), to: Node
  defdelegate restore(state, record, config), to: Node
  defdelegate restore_composition_node(state, record, config, id), to: Node
  defdelegate aborted(model, run_id, config), to: Node
  defdelegate valid_abort?(frame), to: Node
  defdelegate validate_binding(frame, model), to: Node
  defdelegate load_bound_model(template, frame, config), to: Node
  defdelegate dump_model(model, config), to: Node
  defdelegate model_from_record(agent_or_template, record, config), to: Node

  defdelegate capture_structural(run, config), to: Workflow

  def active_step_id(%{"frame_version" => 10} = frame),
    do: Workflow.active_step_id(frame)

  @doc false
  defdelegate branch_descriptor11(root, id), to: Workflow

  @doc false
  defdelegate branch_id11(root, id), to: Workflow

  @doc false
  defdelegate terminal_branches11?(root), to: Workflow

  defdelegate structural_evidence(record, previous, histories), to: WorkflowEvidence, as: :certify

  @doc false
  defdelegate host_closable11?(record), to: WorkflowEvidence

  @doc false
  defdelegate branch_closable11?(record, branch), to: WorkflowEvidence

  @doc false
  defdelegate branch_drained?(record, branch), to: WorkflowEvidence

  @doc false
  defdelegate recovered_flow_drain11?(execution), to: WorkflowEvidence

  @doc false
  defdelegate call_fatal_closable10?(record), to: WorkflowEvidence

  @doc false
  defdelegate commentary_response10?(root, run, request, response), to: WorkflowEvidence

  def permission10(record, run, request, %{"tool_name" => _, "args" => _} = binding),
    do: Approvals.permission10(record, run, request, binding)

  defdelegate authorized10?(record, run, request, id, binding), to: Approvals
  defdelegate check_approval_edit(record, approval, args), to: Approvals
  defdelegate reviewed_args10(record, run, request, id), to: Approvals
  defdelegate dispatch_binding10(record, run, request, id, binding), to: Approvals
  defdelegate plan_limits10(record, approval), to: Approvals
  defdelegate valid_plan_edit10?(record, approval, args), to: Approvals

  defdelegate node(frame, run_id), to: Tree
  defdelegate put_node(frame, run_id, node), to: Tree
  defdelegate child_for(frame, run_id, request_id, call_id), to: Tree
  defdelegate with_scope(frame, scope), to: Tree
  defdelegate child_record(record, id), to: Tree
  defdelegate graph_evidence(record), to: Tree
  defdelegate usage10(scope, id), to: Tree
  defdelegate request_data10(record, run, request), to: Tree

  def restore_scope(scope, %{"scope" => %{"scope_version" => 2}} = frame),
    do: Tree.restore_scope(scope, frame)

  def export_scope(scope, %{"scope" => %{"scope_version" => 2}} = frame),
    do: Tree.export_scope(scope, frame)

  defdelegate node_transition(previous, current, id), to: Delegation

  defdelegate put_outcome(frame, run_id, part), to: Position
  defdelegate put_outcome(frame, part), to: Position
  defdelegate outcomes(frame), to: Position
  defdelegate outcome(frame, id), to: Position
  defdelegate outcome_evidence(frame, id), to: Position

  @doc false
  defdelegate open_batch?(messages), to: Position

  defdelegate inventory(tools, previous \\ %{}), to: Inventory
  defdelegate output_fingerprint(params), to: Inventory
  defdelegate output_descriptor(params), to: Inventory
  defdelegate validate_output(frame, params), to: Inventory
  defdelegate fingerprint(tool, previous \\ nil), to: Inventory
  defdelegate fingerprint_matches?(tool, hash), to: Inventory
  defdelegate fingerprint_data(tool, previous \\ nil), to: Inventory
  defdelegate delegation_tool(tools, call, config), to: Inventory
end
