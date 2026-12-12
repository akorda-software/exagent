defmodule ExAgent.Run.Composition do
  @moduledoc false
  # Entry points for `Coordination.Composition`/`Flow`: durable step runs and
  # structural restore of Frame10/11 trees.

  alias ExAgent.ExecutionScope
  alias ExAgent.Coordination.Flow
  alias ExAgent.Run
  alias ExAgent.Run.{Lifecycle, Restore, ToolExecution}

  def restore_composition_step(writer, root, record, config, step, status, :structural_tree, opts) do
    with {:ok, deadline} <- ExAgent.Continuation.Writer.attempt_deadline(writer),
         :ok <- ExAgent.Continuation.CompositionRestore.check_deadline(deadline) do
      prepare_composition_tree(writer, root, record, config, step, status, opts, deadline)
    end
  end

  def restore_composition_step(_, _, _, _, _, _, _, _),
    do: {:error, :unsupported_composition_boundary}

  defp prepare_composition_tree(
         writer,
         root,
         %{
           "execution" => %{"progress" => %{"runtime" => %{"frame_version" => 10} = frame}}
         } = record,
         config,
         step,
         status,
         opts,
         deadline
       ) do
    alias ExAgent.Continuation.{CompositionRestore, Writer}

    ids =
      frame["children"]
      |> Enum.filter(fn {_, n} -> n["status"] in ~w(suspended running) end)
      |> Enum.map(&elem(&1, 0))
      |> Enum.sort_by(&structural_restore_depth(frame, &1))

    prepared =
      Enum.reduce_while(ids, {:ok, %{}}, fn id, {:ok, nodes} ->
        with :ok <- check_attempt(writer, deadline),
             {:ok, agent, prompt, node_opts, leaf_config, parent} <-
               structural_restore_host(id, frame, nodes, root, step, config, opts),
             {:ok, node} <-
               structural_restore_node(
                 id,
                 agent,
                 prompt,
                 node_opts,
                 leaf_config,
                 parent,
                 record,
                 writer,
                 deadline
               ) do
          {:cont, {:ok, Map.put(nodes, id, node)}}
        else
          error -> {:halt, error}
        end
      end)

    with {:ok, nodes} <- prepared,
         :ok <- check_attempt(writer, deadline),
         :ok <- ExecutionScope.restore_composition_tree(root, frame),
         :ok <- check_attempt(writer, deadline),
         :ok <- Writer.restore_nodes10(writer, root, nodes),
         :ok <- check_attempt(writer, deadline) do
      node = nodes[status.run_id]
      Lifecycle.run_retained(node.state, node.options)
    end
  end

  defp prepare_composition_tree(_, _, _, _, _, _, _, _),
    do: {:error, :invalid_composition_restore}

  defp structural_restore_depth(frame, id) do
    if id == frame["run_id"],
      do: 0,
      else: 1 + structural_restore_depth(frame, frame["children"][id]["parent_run_id"])
  end

  def prepare_flow_restore(
        writer,
        root,
        %{"execution" => %{"progress" => %{"runtime" => %{"frame_version" => 11} = frame}}} =
          record,
        config,
        definition,
        opts
      ) do
    alias ExAgent.Continuation.{CompositionRestore, Writer}

    ids =
      frame["children"]
      |> Enum.filter(fn {_, n} -> n["status"] in ~w(suspended running) end)
      |> Enum.map(&elem(&1, 0))
      |> Enum.sort_by(&structural_restore_depth(frame, &1))

    with :ok <- CompositionRestore.flow_admission(record, opts),
         {:ok, deadline} <- Writer.attempt_deadline(writer),
         :ok <- CompositionRestore.check_deadline(deadline),
         {:ok, nodes} <-
           Enum.reduce_while(ids, {:ok, %{}}, fn id, {:ok, nodes} ->
             branch = ExAgent.Continuation.Frame.branch_id11(frame, id)
             step = Flow.branch_step(definition, branch)
             leaf_opts = Flow.branch_options(frame["binding"], branch, opts)

             with true <- not is_nil(step),
                  :ok <- CompositionRestore.flow_admission(record, opts),
                  :ok <- check_attempt(writer, deadline),
                  {:ok, agent, prompt, node_opts, leaf_config, parent} <-
                    structural_restore_host(id, frame, nodes, root, step, config, leaf_opts),
                  {:ok, node} <-
                    structural_restore_node(
                      id,
                      agent,
                      prompt,
                      node_opts,
                      leaf_config,
                      parent,
                      record,
                      writer,
                      deadline
                    ) do
               {:cont, {:ok, Map.put(nodes, id, node)}}
             else
               false -> {:halt, {:error, :invalid_composition_restore}}
               error -> {:halt, error}
             end
           end),
         :ok <- CompositionRestore.flow_admission(record, opts),
         :ok <- check_attempt(writer, deadline),
         :ok <- ExecutionScope.restore_composition_tree(root, frame),
         :ok <- CompositionRestore.flow_admission(record, opts),
         :ok <- Writer.restore_nodes10(writer, root, nodes) do
      branches =
        for {id, node} <- nodes,
            frame["children"][id]["link"]["kind"] == "step",
            into: %{},
            do: {frame["children"][id]["link"]["step_id"], node}

      {:ok, branches}
    end
  end

  def prepare_flow_restore(_, _, _, _, _, _), do: {:error, :invalid_composition_restore}

  def run_flow_restored(node, opts) do
    Lifecycle.run_retained(
      node.state,
      Keyword.merge(node.options, Keyword.take(opts, [:observability, :trace_context]))
    )
  end

  defp structural_restore_host(id, frame, nodes, root, step, config, opts) do
    node = frame["children"][id]

    case node["link"]["kind"] do
      "step" ->
        if node["link"]["step_id"] == step.id do
          leaf_config =
            Map.merge(config, Map.take(step, [:definition, :policy, :model_ref, :model_codec]))

          path = ExAgent.Fixture.step_path(frame["binding"], step.id)
          opts = Keyword.put(opts, :fixture_step_path, path)

          {:ok, step.agent, node["link"]["input"], opts, leaf_config, root}
        else
          {:error, :invalid_composition_restore}
        end

      "delegate" ->
        parent = nodes[node["parent_run_id"]].state
        tool = parent.prepared_tools[node["link"]["tool_name"]]

        with {:ok, agent, prompt, child_opts, child_config} <-
               ToolExecution.resolve_delegate(
                 parent,
                 tool.delegation,
                 Run.build_context(parent),
                 node["link"]["args"]
               ),
             true <-
               Enum.all?(
                 [:definition, :policy, :model_ref],
                 &(child_config[&1] === node[Atom.to_string(&1)])
               ) do
          {:ok, agent, prompt, Restore.child_options(parent, child_opts),
           Map.merge(config, child_config), parent.execution_scope}
        else
          {:error, _} = error -> error
          _ -> {:error, :continuation_definition_changed}
        end
    end
  end

  defp structural_restore_node(id, agent, prompt, opts, config, parent, record, writer, deadline) do
    alias ExAgent.Continuation.{Authority, Frame}
    root = record["execution"]["progress"]["runtime"]

    opts =
      Authority.intersect(
        root["authority"][id],
        root["children"][id]["frame"]["limits"]["usage"],
        Keyword.put(opts, :usage_limits, agent.usage_limits)
      )

    opts =
      opts
      |> Keyword.put(:logical_deadline, opts[:deadline])
      |> Keyword.put(:deadline, Authority.minimum(opts[:deadline], deadline))

    with :ok <- check_attempt(writer, opts[:deadline]),
         initial <-
           Run.init_state(
             agent,
             prompt,
             Keyword.drop(opts, [:run_id, :continuation, :execution_scope, :message_history])
           ),
         :ok <- check_attempt(writer, opts[:deadline]),
         {:ok, state, leaf, floor} <- Frame.restore_composition_node(initial, record, config, id),
         state = %{state | continuation_frame: leaf, continuation_version: root["frame_version"]},
         :ok <- check_attempt(writer, opts[:deadline]),
         :ok <- Restore.continuation_model_preflight(state),
         :ok <- Run.retention_input(state),
         :ok <- check_attempt(writer, opts[:deadline]),
         opts =
           opts
           |> Keyword.put(:usage_limits, state.usage_limits)
           |> Keyword.put(:rate_limiter, state.agent.rate_limiter)
           |> Keyword.put(:spend_budget, state.agent.spend_budget)
           |> Keyword.update(:permission_floors, [floor], &(&1 ++ [floor])),
         {:ok, scope} <- ExecutionScope.join(parent, id, state.model, opts) do
      state = %{
        state
        | execution_scope: scope,
          namespace: config.store.namespace,
          continuation: writer,
          root_run_id: root["run_id"],
          parent_run_id: root["children"][id]["parent_run_id"],
          attempt_id: record["execution"]["attempt_id"]
      }

      {:ok, %{state: state, options: opts, config: config}}
    end
  end

  def run_composition_step(writer, definition, step_id, opts) do
    alias ExAgent.Continuation.Writer

    case Writer.step_descriptor(writer, definition, step_id, opts[:deadline]) do
      {:ok, descriptor} ->
        try do
          opts =
            opts
            |> Keyword.put(:logical_deadline, opts[:deadline])
            |> Keyword.drop([
              :run_id,
              :execution_scope,
              :continuation,
              :message_history,
              :parent_context
            ])
            |> Keyword.put(:parent_context, descriptor.parent)
            |> Keyword.update(:deadline, descriptor.deadline, fn value ->
              ExAgent.Continuation.Authority.minimum(value, descriptor.deadline)
            end)

          state = Run.init_state(descriptor.step.agent, descriptor.input, opts)

          with :ok <- check_attempt(writer, opts[:deadline]),
               :ok <- Restore.continuation_model_preflight(state),
               :ok <- Run.retention_input(state),
               :ok <- check_attempt(writer, opts[:deadline]),
               {:ok, state} <-
                 Writer.attach_step(
                   writer,
                   descriptor.ticket,
                   state,
                   Keyword.put(opts, :usage_limits, state.usage_limits)
                 ) do
            Lifecycle.run_retained(state, opts)
          end
        after
          # Only this owner's still-unattached reservation can be released.
          # attach consumes it before attempting CAS, including uncertain ACKs.
          Writer.release_step(writer, descriptor.ticket)
        end

      {:completed, output} ->
        {:ok, %{status: :succeeded, output: output}}

      error ->
        error
    end
  end

  defp check_attempt(writer, deadline) do
    with :ok <- ExAgent.Continuation.CompositionRestore.check_deadline(deadline),
         do: ExAgent.Continuation.Writer.check_lease(writer)
  end
end
