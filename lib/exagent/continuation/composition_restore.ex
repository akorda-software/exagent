defmodule ExAgent.Continuation.CompositionRestore do
  @moduledoc false
  alias ExAgent.Continuation.{Authority, Record, Writer}

  def flow_preflight(definition, reference, config, opts) do
    with :ok <- public_reference(reference),
         true <- reference.id == config.id,
         {:ok, record} <- ExAgent.Store.load_record(config.store, :agent, config.id),
         true <-
           record["record_id"] == reference.record_id and record["revision"] == reference.revision and
             record["execution"]["run_id"] == reference.run_id,
         :ok <- Record.validate(record, {config.store.namespace, :agent, config.id}),
         root = record["execution"]["progress"]["runtime"],
         true <- root["frame_version"] == 11,
         :ok <- ExAgent.Coordination.Composition.validate_binding(definition, root["binding"]),
         true <- record["execution"]["policy"] === config.policy,
         :ok <- checked(readiness(record), record, config),
         terminal = record["execution"]["state"] in ~w(completed failed cancelled expired),
         :ok <-
           if(
             terminal or
               (record["execution"]["state"] == "ready" and
                  root["flow"]["phase"] in ~w(idle running) and
                  not Record.unresolved?(record["execution"])),
             do: :ok,
             else: {:error, :unsupported_composition_boundary}
           ),
         true <-
           terminal or
             Enum.all?(Map.get(record["execution"]["progress"], "approvals", %{}), fn {_, a} ->
               ExAgent.Continuation.Approval.decided?(a)
             end),
         true <-
           terminal or
             Enum.all?(root["children"], fn {_, n} ->
               n["status"] not in ~w(running suspended) or n["link"]["kind"] == "step" or
                 Enum.any?(opts[:delegate_definitions] || [], fn entry ->
                   Enum.all?(
                     [:definition, :policy, :model_ref],
                     &(entry[&1] === n[Atom.to_string(&1)])
                   )
                 end)
             end),
         :ok <-
           if(terminal,
             do: :ok,
             else: flow_time(record, opts)
           ),
         config =
           Map.put(
             config,
             :max_checkpoint_bytes,
             Authority.minimum(
               config[:max_checkpoint_bytes],
               root["authority"][root["run_id"]]["checkpoint_limit"]
             )
           ),
         :ok <- read_limit(record, config) do
      {:ok, record, config}
    else
      {:error, _, _, _} = error -> error
      {:error, _} = error -> error
      _ -> {:error, :continuation_conflict}
    end
  rescue
    _ -> {:error, :invalid_composition_restore}
  end

  @doc false
  def flow_admission(record, opts) do
    with :ok <- flow_time(record, opts) do
      execution = record["execution"]
      now = System.system_time(:millisecond)

      cond do
        is_integer(execution["lease_until"]) and execution["lease_until"] <= now ->
          {:error, :lease_expired}

        Enum.any?(
          ~w(deadline_at expires_at),
          &(is_integer(execution[&1]) and execution[&1] <= now)
        ) ->
          {:error, :expired}

        true ->
          :ok
      end
    end
  end

  defp flow_time(record, opts) do
    root = record["execution"]["progress"]["runtime"]

    active =
      Enum.filter(root["flow"]["selected"], fn id ->
        node =
          Enum.find_value(root["children"], fn {_, n} -> if n["link"]["step_id"] == id, do: n end)

        is_nil(node) or node["status"] in ~w(running suspended)
      end)

    with :ok <- logical_time(record, :structural_tree, root_options: opts[:root_options]) do
      Enum.reduce_while(active, :ok, fn id, :ok ->
        leaf = Map.get(opts[:step_options] || %{}, id, [])

        case logical_time(record, :structural_tree, leaf) do
          :ok -> {:cont, :ok}
          error -> {:halt, error}
        end
      end)
    end
  end

  def sequence_preflight(definition, reference, config, opts) do
    with :ok <- public_reference(reference),
         true <- reference.id == config.id,
         {:ok, record} <- ExAgent.Store.load_record(config.store, :agent, config.id),
         true <-
           record["record_id"] == reference.record_id and
             record["revision"] == reference.revision and
             record["execution"]["run_id"] == reference.run_id,
         :ok <- Record.validate(record, {config.store.namespace, :agent, config.id}),
         frame = record["execution"]["progress"]["runtime"],
         :ok <- ExAgent.Coordination.Composition.validate_binding(definition, frame["binding"]),
         true <- record["execution"]["policy"] === config.policy,
         :ok <- checked(readiness(record), record, config),
         {:ok, boundary} <- checked(structural_boundary(record), record, config),
         :ok <- checked(structural_catalog(record, boundary, opts), record, config),
         step_count = Enum.count(frame["children"], fn {_, c} -> c["link"]["kind"] == "step" end),
         index =
           if(frame["cursor"] == "running",
             do: step_count - 1,
             else: min(step_count, length(definition.steps) - 1)
           ),
         step = Enum.at(definition.steps, index),
         leaf_opts = Map.get(Keyword.get(opts, :step_options, %{}), step.id, []),
         :ok <-
           checked(
             logical_time(
               record,
               boundary,
               Keyword.put(leaf_opts, :root_options, opts[:root_options])
             ),
             record,
             config
           ),
         root = frame["authority"][frame["run_id"]],
         config =
           Map.put(
             config,
             :max_checkpoint_bytes,
             Authority.minimum(config[:max_checkpoint_bytes], root["checkpoint_limit"])
           ),
         :ok <- checked(read_limit(record, config), record, config) do
      status =
        if boundary == :structural_tree and frame["cursor"] == "running" do
          {:ok, status} = Writer.step_status(record, config, step.id)
          status
        else
          nil
        end

      {:ok, boundary, record, config, step, status}
    else
      {:error, _, _, _} = error -> error
      {:error, _} = error -> error
      _ -> {:error, :continuation_conflict}
    end
  rescue
    _ -> {:error, :invalid_composition_restore}
  end

  defp checked({:error, reason}, record, config), do: {:error, reason, record, config}
  defp checked(result, _, _), do: result

  # A successful CAS is not permission to consume a late ACK after the attempt's
  # time bounds. Keep the confirmed claim, but reject before any host callback.
  def admission(record, boundary, step, opts) do
    leaf_opts = Map.get(Keyword.get(opts, :step_options, %{}), step.id, [])

    with :ok <-
           logical_time(
             record,
             boundary,
             Keyword.put(leaf_opts, :root_options, opts[:root_options])
           ) do
      execution = record["execution"]
      now = System.system_time(:millisecond)

      cond do
        is_integer(execution["lease_until"]) and execution["lease_until"] <= now ->
          {:error, :lease_expired}

        Enum.any?(
          ~w(deadline_at expires_at),
          &(is_integer(execution[&1]) and execution[&1] <= now)
        ) ->
          {:error, :expired}

        true ->
          :ok
      end
    end
  end

  defp read_limit(record, config) do
    if byte_size(Jason.encode!(record)) <= config.max_checkpoint_bytes,
      do: :ok,
      else: {:error, :checkpoint_limit}
  end

  defp public_reference(ref) when is_map(ref) and not is_struct(ref) do
    keys = [:version, :id, :record_id, :revision, :run_id]

    if Enum.sort(Map.keys(ref)) in [Enum.sort(keys), Enum.sort([:attempt_id | keys])] and
         ref.version === 1 and is_integer(ref.revision) and ref.revision > 0 and
         Enum.all?([ref.id, ref.record_id, ref.run_id], &Record.text?/1) and
         (is_nil(ref[:attempt_id]) or Record.text?(ref.attempt_id)),
       do: :ok,
       else: {:error, :continuation_conflict}
  end

  defp public_reference(_), do: {:error, :continuation_conflict}

  defp readiness(%{"execution" => %{"state" => state}})
       when state in ~w(claimed pending uncertain),
       do: {:error, {:continuation_not_ready, ExAgent.Continuation.stored_status(state)}}

  defp readiness(_), do: :ok

  defp structural_boundary(%{
         "execution" => %{
           "state" => state,
           "progress" => %{"runtime" => %{"frame_version" => 10}}
         }
       })
       when state in ~w(failed cancelled expired),
       do: {:ok, ExAgent.Continuation.stored_status(state)}

  defp structural_boundary(%{
         "execution" => %{
           "state" => "completed",
           "progress" => %{"runtime" => %{"frame_version" => 10, "cursor" => "completed"}}
         }
       }),
       do: {:ok, :completed}

  defp structural_boundary(%{
         "execution" =>
           %{
             "state" => "ready",
             "progress" => %{"runtime" => %{"frame_version" => 10, "cursor" => cursor} = root}
           } = execution
       })
       when cursor in ~w(empty between_steps) do
    if root["frontier"]["state"] == "open" and is_nil(root["frontier"]["fatal"]) and
         Map.get(execution["progress"], "approvals", %{}) == %{} and
         not Record.unresolved?(execution) and
         Enum.all?(root["children"], fn {_, node} ->
           node["status"] == "completed" and is_nil(node["result_omitted"])
         end),
       do: {:ok, :between_steps},
       else: {:error, :unsupported_composition_boundary}
  end

  defp structural_boundary(%{
         "execution" => %{"progress" => %{"runtime" => %{"frame_version" => 10} = root}} = e
       }) do
    approvals = Map.get(e["progress"], "approvals", %{})

    paused? =
      root["frontier"] == %{
        "state" => "quiescent",
        "reason" => "approval",
        "fatal" => nil,
        "epoch" => root["frontier"]["epoch"]
      }

    open? = root["frontier"]["state"] == "open" and is_nil(root["frontier"]["fatal"])

    if e["state"] == "ready" and root["cursor"] == "running" and (paused? or open?) and
         not Record.unresolved?(e) and (not paused? or approvals != %{}) and
         Enum.all?(approvals, fn {_, a} -> ExAgent.Continuation.Approval.decided?(a) end) and
         Enum.all?(root["children"], fn {_, n} ->
           n["status"] in ~w(completed suspended running)
         end) do
      {:ok, :structural_tree}
    else
      {:error, :unsupported_composition_boundary}
    end
  end

  # Sequence restore reads only the published Composition Frame10 grammar.
  defp structural_boundary(_), do: {:error, :composition_authority_missing}

  defp structural_catalog(record, :structural_tree, opts) do
    catalog = Keyword.get(opts, :delegate_definitions, [])

    present =
      Enum.all?(record["execution"]["progress"]["runtime"]["children"], fn {_, node} ->
        node["status"] == "completed" or node["link"]["kind"] == "step" or
          Enum.any?(catalog, fn entry ->
            Enum.all?(
              [:definition, :policy, :model_ref],
              &(entry[&1] === node[Atom.to_string(&1)])
            )
          end)
      end)

    if present, do: :ok, else: {:error, :continuation_delegation_definition_missing}
  end

  defp structural_catalog(_, _, _), do: :ok

  defp logical_time(_, state, _) when state in [:completed, :failed, :cancelled, :expired],
    do: :ok

  defp logical_time(record, _, opts) do
    frame = record["execution"]["progress"]["runtime"]
    utc = System.system_time(:millisecond)
    now = System.monotonic_time(:millisecond)

    expired =
      Enum.any?(frame["authority"], fn {id, a} ->
        relevant =
          id == frame["run_id"] or frame["children"][id]["status"] in ~w(running suspended)

        relevant and is_integer(a["deadline_at"]) and a["deadline_at"] <= utc
      end)

    current = [opts[:deadline], (opts[:root_options] || [])[:deadline]]

    if expired or Enum.any?(current, &(is_integer(&1) and &1 <= now)),
      do: {:error, :deadline_exceeded},
      else: :ok
  end

  def check_deadline(deadline) do
    if is_integer(deadline) and System.monotonic_time(:millisecond) >= deadline,
      do: {:error, :deadline_exceeded},
      else: :ok
  end

  # Called once at the fresh claim ACK, sharing Writer's elapsed/refund origin.
  def attempt_deadline(record, started_at) do
    e = record["execution"]
    now = System.monotonic_time(:millisecond)
    utc = System.system_time(:millisecond)
    budget = e["progress"]["active_budget"]["reserved_ms"]

    times =
      for k <- ~w(lease_until deadline_at expires_at), is_integer(e[k]), do: now + e[k] - utc

    Enum.min(times ++ if(is_integer(budget), do: [started_at + budget], else: []))
  end
end
