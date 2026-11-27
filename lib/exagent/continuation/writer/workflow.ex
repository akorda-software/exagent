defmodule ExAgent.Continuation.Writer.Workflow do
  @moduledoc false

  alias ExAgent.{ExecutionScope, Retention}
  alias ExAgent.Continuation.{Authority, Frame, Lease, Record, Retry}

  alias ExAgent.Continuation.Writer.{Checkpoints, Config, Delegation, Owner, Structural}
  alias ExAgent.Coordination.Flow

  # Data-only restore inspection. It intentionally does not reconstruct Scope
  # authority or turn an in-flight model intent into permission to repeat IO.
  def step_status(record, config, step_id) do
    with {:ok, %{kind: :composition} = config} <- Config.config(config),
         :ok <- Record.validate(record, {config.store.namespace, :agent, config.id}),
         frame = record["execution"]["progress"]["runtime"],
         :ok <-
           ExAgent.Coordination.Composition.validate_binding(config.composition, frame["binding"]),
         true <- record["execution"]["policy"] === config.policy,
         step when not is_nil(step) <- Enum.find(config.composition.steps, &(&1.id === step_id)),
         true <- step.id === step_id do
      case frame do
        %{"cursor" => "empty"} ->
          {:ok, %{status: :empty}}

        %{"frame_version" => 10, "children" => children} ->
          {id, child} = Enum.find(children, fn {_, c} -> c["link"]["step_id"] === step_id end)

          status =
            cond do
              child["status"] == "completed" -> :completed
              child["frame"]["run_step"] == 0 -> :input_confirmed
              true -> :running
            end

          {:ok,
           %{
             status: status,
             run_id: id,
             input: child["link"]["input"],
             output: child["result"],
             output_omitted: child["result_omitted"],
             frame: child["frame"],
             snapshot: child["snapshot"]
           }}
      end
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_composition_step}
    end
  end

  def flow_checkpoint(s, operation, data) do
    root = Structural.root10(s)

    with true <- root["frame_version"] == 11 and s.record["execution"]["state"] == "claimed",
         nil <- s.checkpoint.pending,
         :ok <- ExecutionScope.check(s.scope),
         :ok <- check_step_deadline(s),
         true <- s.workers == %{} do
      {reply, next} =
        case operation do
          "flow_drain" ->
            cond do
              Frame.call_fatal_closable10?(s.record) ->
                Structural.write10(s, "finish", %{"elapsed_ms" => Checkpoints.elapsed(s)})

              root["frontier"]["reason"] == "approval" ->
                Structural.write_pause10(s)

              Frame.terminal_branches11?(root) ->
                {:ok, s}

              true ->
                {{:error, :continuation_uncertain}, s}
            end

          op when op in ~w(flow_merge flow_host_failed) ->
            Structural.write10(s, operation, Map.put(data, "elapsed_ms", Checkpoints.elapsed(s)))

          _ ->
            Structural.write10(s, operation, data)
        end

      reply =
        if reply == :ok and operation in ~w(flow_select_begin flow_merge_begin),
          do: check_step_deadline(next),
          else: reply

      {:reply, reply, next}
    else
      {:error, _} = error -> {:reply, error, s}
      _ -> {:reply, {:error, :invalid_flow_checkpoint}, s}
    end
  end

  def flow_branch_done(s, id) do
    root = Structural.root10(s)

    node =
      Enum.find_value(root["children"], fn {_, n} -> if n["link"]["step_id"] == id, do: n end)

    with true <- root["frame_version"] == 11 and s.record["execution"]["state"] == "claimed",
         nil <- s.checkpoint.pending,
         :ok <- Owner.drained10(s, "branch:" <> id) do
      {reply, next} =
        cond do
          node["status"] in ~w(completed suspended failed cancelled) ->
            {:ok, s}

          is_nil(node) and id in root["flow"]["selected"] and
            root["frontier"]["state"] == "draining" and
            root["frontier"]["reason"] == "approval" and
              Frame.branch_drained?(s.record, id) ->
            # This selected worker reached DOWN without attaching a node or
            # admitting an effect. Its branch remains not_started for resume.
            {:ok, s}

          Frame.branch_closable11?(s.record, id) ->
            Structural.write10(s, "flow_branch_done", %{"branch_id" => id})

          root["frontier"]["reason"] == "fatal" and Frame.branch_drained?(s.record, id) ->
            # A sibling need not invent its own fatal. Keep its exact raw/source;
            # the root owner will close only after every branch DOWN and the
            # global original-record certificate proves all effects are known.
            {:ok, s}

          true ->
            {{:error, :continuation_uncertain}, s}
        end

      {:reply, reply, next}
    else
      {:error, _} = error -> {:reply, error, s}
      _ -> {:reply, {:error, :invalid_flow_branch}, s}
    end
  end

  def branch_descriptor(s, definition, step_id, owner) do
    root = Structural.root10(s)

    registered =
      Enum.any?(s.workers, fn {{_, id, _, _, role}, worker} ->
        role == :branch and id == "branch:" <> step_id and worker.pid == owner and not worker.down
      end)

    with nil <- s.checkpoint.pending,
         :ok <- ExAgent.Coordination.Composition.validate_binding(definition, root["binding"]),
         true <- registered and step_id in root["flow"]["selected"],
         true <- root["frontier"]["state"] == "open" and root["flow"]["phase"] == "running",
         false <- Enum.any?(root["children"], fn {_, n} -> n["link"]["step_id"] == step_id end),
         false <- Enum.any?(s.flow_tickets, fn {_, t} -> t.step.id == step_id end),
         :ok <- ExecutionScope.check(s.scope),
         :ok <- step_capacity(s),
         :ok <- step_journal_capacity(s.record),
         :ok <- check_step_deadline(s),
         {step_index, _, input} <- Frame.branch_descriptor11(root, step_id),
         step when is_map(step) <- Flow.branch_step(definition, step_id) do
      ticket = make_ref()

      descriptor = %{
        ticket: ticket,
        owner: owner,
        monitor: Process.monitor(owner),
        step: step,
        index: step_index,
        revision: s.record["revision"],
        input: input,
        deadline: step_deadline(s),
        parent: %{
          run_id: s.scope.run_id,
          root_run_id: s.scope.root_run_id,
          execution_scope: s.scope
        }
      }

      {:reply, {:ok, descriptor},
       %{s | flow_tickets: Map.put(s.flow_tickets, ticket, descriptor)}}
    else
      {:error, _} = error -> {:reply, error, s}
      _ -> {:reply, {:error, :flow_branch_unavailable}, s}
    end
  end

  def step_descriptor(s, definition, step_id, owner) do
    with nil <- s.checkpoint.pending,
         nil <- s.step_ticket,
         :ok <-
           ExAgent.Coordination.Composition.validate_binding(
             definition,
             s.record["execution"]["progress"]["runtime"]["binding"]
           ),
         frame = s.record["execution"]["progress"]["runtime"],
         index = length(step_nodes(frame)),
         step when not is_nil(step) <-
           Enum.at(
             ExAgent.Coordination.Composition.steps(definition),
             if(frame["cursor"] == "completed", do: index - 1, else: index)
           ),
         true <- step.id === step_id do
      frame = s.record["execution"]["progress"]["runtime"]

      case {frame["cursor"], s.record["execution"]["state"]} do
        {cursor, "claimed"} when cursor in ["empty", "between_steps"] ->
          with :ok <- ExecutionScope.check(s.scope),
               :ok <- step_capacity(s),
               :ok <- step_journal_capacity(s.record),
               :ok <- check_step_deadline(s),
               true <- Enum.all?(frame["children"], fn {_, c} -> is_nil(c["result_omitted"]) end),
               {:ok, input} <- retained_step_input(step, frame, s),
               :ok <- check_step_deadline(s) do
            ticket = make_ref()

            descriptor = %{
              ticket: ticket,
              owner: owner,
              monitor: Process.monitor(owner),
              step: step,
              index: index,
              revision: s.record["revision"],
              input: input,
              deadline: step_deadline(s),
              parent: %{
                run_id: s.scope.run_id,
                root_run_id: s.scope.root_run_id,
                execution_scope: s.scope
              }
            }

            {:reply, {:ok, descriptor}, %{s | step_ticket: descriptor}}
          else
            {:error, reason} -> {:reply, {:error, Retention.reason(reason)}, s}
            _ -> {:reply, {:error, :omitted_payload_history}, s}
          end

        {"completed", "completed"} ->
          child = Enum.max_by(Map.values(frame["children"]), & &1["link"]["index"])

          reply =
            if child["result_omitted"],
              do: {:error, :omitted_payload_history},
              else: {:completed, child["result"]}

          {:reply, reply, s}

        _ ->
          {:reply, {:error, :composition_step_in_progress}, s}
      end
    else
      {:error, _} = error -> {:reply, error, s}
      _ -> {:reply, {:error, :composition_step_unavailable}, s}
    end
  end

  def release_step(s, ticket, owner) do
    case s.flow_tickets[ticket] || s.step_ticket do
      %{ticket: ^ticket, owner: ^owner, monitor: monitor}
      when is_nil(s.checkpoint.pending) ->
        Process.demonitor(monitor, [:flush])
        {:reply, :ok, %{s | step_ticket: nil, flow_tickets: Map.delete(s.flow_tickets, ticket)}}

      _ ->
        {:reply, {:error, :invalid_composition_step_ticket}, s}
    end
  end

  def attach_step_ticket(s, ticket, run, options, owner) do
    flow? = Structural.root10(s)["frame_version"] == 11
    s = if flow?, do: %{s | step_ticket: s.flow_tickets[ticket]}, else: s

    with %{
           ticket: ^ticket,
           owner: ^owner,
           step: step,
           input: input,
           revision: revision,
           index: index
         } <- s.step_ticket,
         nil <- s.checkpoint.pending,
         true <- flow? or revision === s.record["revision"],
         true <-
           flow? or index === length(step_nodes(s.record["execution"]["progress"]["runtime"])),
         true <- run.agent === step.agent and run.prompt === input,
         true <-
           if(flow?,
             do:
               Structural.root10(s)["frontier"]["state"] == "open" and
                 Structural.root10(s)["cursor"] == "running",
             else: Structural.root10(s)["cursor"] in ["empty", "between_steps"]
           ),
         {:ok, run, options} <- Delegation.restrict_node10(s, s.scope.run_id, run, options),
         path = ExAgent.Fixture.step_path(Structural.root10(s)["binding"], step.id),
         {:ok, scope} <-
           Delegation.join_run(
             s.scope,
             run,
             Keyword.put(options, :fixture_step_path, path),
             owner
           ) do
      case attach_step(
             %{s | flow_tickets: Map.delete(s.flow_tickets, ticket)},
             run,
             options,
             step,
             input,
             scope
           ) do
        {:reply, {:error, _}, %{checkpoint: %{pending: nil}} = next} = reply
        when not is_map_key(next.nodes, run.run_id) ->
          :ok = ExecutionScope.discard_empty_child(s.scope, scope)
          reply

        reply ->
          reply
      end
    else
      {:error, _} = error -> {:reply, error, s}
      _ -> {:reply, {:error, :invalid_composition_step}, s}
    end
  end

  # The new empty leaf reserves three receipts plus its input receipt. Keep the
  # completed-prefix reserve intact; payload-dependent byte checks follow mapping.
  defp step_journal_capacity(record) do
    execution = record["execution"]

    if map_size(execution["effects"]) + Retry.pending_slots(execution) < 256 and
         map_size(record["receipts"]) + Record.receipt_reserve(execution) + 4 <= 1024,
       do: :ok,
       else: {:error, :record_limit}
  end

  defp check_step_deadline(s) do
    with :ok <- ExAgent.Continuation.CompositionRestore.check_deadline(step_deadline(s)),
         do: Lease.check(s.lease)
  end

  defp retained_step_input(step, frame, s) do
    with {:ok, input} <- mapped_step_input(step, frame),
         {:ok, input} <- ExAgent.Tool.JSON.normalize(input),
         :ok <- Retention.check(input, Checkpoints.checkpoint_limit(s), :checkpoint) do
      {:ok, input}
    else
      {:error, {:callback_failed, _, _}} = error -> error
      {:error, {:retention_limit_exceeded, _}} = error -> error
      _ -> {:error, {:callback_failed, :mapping, :invalid_json}}
    end
  end

  defp step_capacity(s) do
    if s.record["execution"]["progress"]["runtime"]["cursor"] == "empty" do
      :ok
    else
      successor_capacity(s)
    end
  end

  defp successor_capacity(s) do
    with {:ok, authority} <- ExecutionScope.authority(s.scope),
         {:ok, total} <- ExecutionScope.snapshot(s.scope) do
      limits = ExAgent.Continuation.Authority.limits_load(authority["usage"])

      ExAgent.UsageLimits.check_ledger_request(limits, total.usage, total.request_count)
    end
  end

  defp mapped_step_input(step, frame) do
    children = Enum.sort_by(step_nodes(frame), & &1["link"]["index"])
    outputs = Map.new(children, &{&1["link"]["step_id"], &1["result"]})

    if Map.has_key?(step, :input),
      do: ExAgent.Coordination.Callback.invoke(:mapping, step.input, [frame["input"], outputs]),
      else: {:ok, if(children == [], do: frame["input"], else: List.last(children)["result"])}
  end

  defp step_deadline(s) do
    Authority.minimum(s.scope.deadline, s.attempt_deadline)
  end

  defp attach_step(s, run, options, step, input, scope) do
    with run = %{
           run
           | execution_scope: scope,
             namespace: s.config.store.namespace,
             parent_run_id: s.scope.run_id,
             root_run_id: s.scope.root_run_id,
             continuation: self(),
             continuation_version: s.record["execution"]["progress"]["runtime"]["frame_version"],
             attempt_id: s.record["execution"]["attempt_id"]
         },
         config =
           Map.merge(s.config, Map.take(step, [:definition, :policy, :model_ref, :model_codec])),
         {:ok, frame} <- Frame.capture(run, config, "request"),
         {:ok, authority} <- ExecutionScope.authority(scope),
         {:ok, _} <- ExecutionScope.export_tree(s.scope) do
      child = %{
        "parent_run_id" => s.scope.run_id,
        "link" => %{
          "kind" => "step",
          "step_id" => step.id,
          "index" => s.step_ticket.index,
          "input" => input
        },
        "definition" => step.definition,
        "policy" => step.policy,
        "model_ref" => step.model_ref,
        "output_ref" => step.output_ref,
        "frame" => frame,
        "snapshot" => Checkpoints.capture_snapshot(run, s),
        "status" => "running",
        "result" => nil,
        "result_omitted" => nil
      }

      payload =
        Structural.worker10(s, %{
          "node_id" => run.run_id,
          "node" => Map.put(child, "error", nil),
          "authority" => Map.delete(authority, "usage")
        })

      case Checkpoints.command_capacity(s, "step_input", payload) do
        :ok ->
          Process.demonitor(s.step_ticket.monitor, [:flush])

          s = %{
            s
            | nodes:
                Map.put(s.nodes, run.run_id, %{state: run, config: config, options: options}),
              step_ticket: nil
          }

          {reply, s} = Checkpoints.write(s, "step_input", payload)

          reply =
            case reply do
              {:ok, %{replayed: false}} -> {:ok, run}
              {:ok, _} -> {:error, :stale_receipt}
              error -> error
            end

          {:reply, reply, s}

        error ->
          Process.demonitor(s.step_ticket.monitor, [:flush])
          {:reply, error, %{s | step_ticket: nil}}
      end
    else
      {:error, _} = error -> {:reply, error, s}
      _ -> {:reply, {:error, :invalid_composition_step}, s}
    end
  end

  defp step_nodes(frame),
    do: frame["children"] |> Map.values() |> Enum.filter(&(&1["link"]["kind"] == "step"))
end
