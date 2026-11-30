defmodule ExAgent.Server.Fork do
  @moduledoc false

  alias ExAgent.{CallTimeout, Options, Retention, RuntimeIdentity, Server, ServerCall, Store}
  alias ExAgent.Compaction.Projection
  alias ExAgent.Continuation.{Deferral, GuardrailEvidence, Record, Retry, Storage}
  alias ExAgent.Message.{Part, Request, Response, Usage}
  alias ExAgent.Retention.{Inventory, Subject}
  alias ExAgent.Run.Config
  alias ExAgent.Server.{Lifecycle, Snapshot, State}
  alias ExAgent.Server.Request, as: TurnRequest
  alias ExAgent.Store.Scope

  @regenerate_options [
    :destination,
    at: :last_user,
    prompt: nil,
    run_options: [],
    admit: nil,
    timeout: CallTimeout.default()
  ]
  @moduledoc validated_option_keys: @regenerate_options

  def regenerate(server, opts, allowed_run_options) do
    opts = Options.validate!(opts, "Server.regenerate", @regenerate_options, [:destination])

    {manager, new_id} =
      case opts[:destination] do
        {manager, id} when is_atom(manager) and not is_nil(manager) -> {manager, id}
        _ -> Options.invalid!("Server.regenerate", :destination, "{manager, new_id}")
      end

    Options.check!(
      Record.text?(new_id),
      "Server.regenerate",
      :destination,
      "a manager and a destination ID of 1–512 UTF-8 bytes"
    )

    timeout = CallTimeout.validate!(opts[:timeout])
    at = opts[:at]

    Options.check!(
      at == :last_user or Record.text?(at),
      "Server.regenerate",
      :at,
      "a root run ID or :last_user"
    )

    admit = opts[:admit]

    Options.check!(
      is_nil(admit) or is_function(admit, 2),
      "Server.regenerate",
      :admit,
      "a binary function"
    )

    run = TurnRequest.options!(opts[:run_options], allowed_run_options)

    with :ok <- TurnRequest.valid_request_id(run[:request_id]),
         :ok <- validate_replacement(opts[:prompt]),
         :ok <- ExAgent.Conversations.admission_open(manager),
         {:ok, {branch, original, store, generation}} <-
           regeneration_branch(server, new_id, {:before, at}, timeout, run) do
      key = {branch.namespace, new_id}
      prompt = opts[:prompt] || original

      result =
        with {:ok, _} <- ExAgent.Message.Part.User.normalize_content(prompt),
             :ok <- admit_branch(admit, key, prompt) do
          case ExAgent.Conversations.call(
                 manager,
                 key,
                 fn pid ->
                   case ServerCall.read(pid, {:fork_store, store, key}, timeout) do
                     :ok -> submit_turn(pid, prompt, run)
                     {:error, _} = error -> error
                   end
                 end,
                 create: false,
                 timeout: timeout
               ) do
            {:error, reason}
            when reason in [:unavailable, :not_found, :destination_store_mismatch] ->
              {:discard, reason}

            result ->
              result
          end
        else
          {:error, reason} -> {:discard, reason}
        end

      case result do
        {:ok, receipt} ->
          {:ok, Map.put(receipt, :branch, branch)}

        {:discard, reason} ->
          finish_discard(discard(store, new_id, generation), branch, reason)

        {:discard, pid, reason} ->
          cleanup =
            case ServerCall.call(
                   pid,
                   {:discard_rejected_fork, store, key, generation},
                   timeout,
                   :result_unconfirmed
                 ) do
              {:error, :unavailable} -> discard(store, new_id, generation)
              reply -> reply
            end

          finish_discard(cleanup, branch, reason)

        {:error, reason} ->
          {:error, {:branch_created, branch, reason}}
      end
    end
  end

  defp submit_turn(pid, prompt, run) do
    case Server.send_message(pid, prompt, Keyword.put(run, :queue, false)) do
      {:error, {:unsupported, feature} = reason}
      when feature in [:output_override_unguarded, :continuation_output_override] ->
        {:discard, pid, reason}

      result ->
        result
    end
  rescue
    error in ArgumentError ->
      message =
        String.replace_prefix(
          Exception.message(error),
          TurnRequest.turn_label(:send_if_idle) <> ":",
          TurnRequest.turn_label(:regenerate) <> ":"
        )

      {:discard, pid, {:raise, %{error | message: message}, __STACKTRACE__}}
  end

  defp finish_discard(:ok, _branch, {:raise, error, stacktrace}), do: reraise(error, stacktrace)
  defp finish_discard(:ok, _branch, reason), do: {:error, reason}

  defp finish_discard({:error, _}, branch, {:raise, error, _}),
    do: {:error, {:branch_created, branch, error}}

  defp finish_discard({:error, _}, branch, reason),
    do: {:error, {:branch_created, branch, reason}}

  defp regeneration_branch({%Scope{}, _} = source, new_id, cut, timeout, _run),
    do: ExAgent.Conversations.branch(source, new_id, cut, timeout)

  defp regeneration_branch(server, new_id, cut, timeout, run) do
    if Config.output_override?(run),
      do:
        TurnRequest.call!(
          server,
          {:fork_history, new_id, cut, run},
          timeout,
          :result_unconfirmed
        ),
      else: ExAgent.Conversations.branch(server, new_id, cut, timeout)
  end

  defp validate_replacement(nil), do: :ok

  defp validate_replacement(prompt) do
    with {:ok, _} <- ExAgent.Message.Part.User.normalize_content(prompt), do: :ok
  end

  defp admit_branch(nil, _, _), do: :ok

  defp admit_branch(fun, key, prompt) do
    case fun.(key, prompt) do
      :ok -> :ok
      {:error, _} = error -> error
      _ -> {:error, :admission_policy}
    end
  end

  def regeneration_target(state) do
    cut = {:before, :last_user}

    result =
      with :ok <- source_ready(state, cut),
           {:ok, snapshot, messages, execution} <- load_source(state.store, state.agent_id),
           {:ok, turn, _before, _through, prompt} <-
             settled_turn(messages, cut, snapshot, execution) do
        {:ok, %{turn_ref: turn.id, prompt: prompt}}
      else
        {:error, :not_found} -> {:error, :turn_not_found}
        error -> error
      end

    {:reply, result, state}
  end

  def fork_history(state, new_id, cut) do
    result =
      with :ok <- source_ready(state, cut),
           {:ok, {receipt, prompt, generation}} <-
             create(state.store, state.agent_id, new_id, cut) do
        {:ok, {receipt, prompt, state.store, generation}}
      end

    {:reply, result, state}
  end

  defp source_ready(state, cut) do
    cond do
      Lifecycle.conversation_draining?(state) ->
        {:error, :unavailable}

      state.checkpoint_error || state.continuation_checkpoint ->
        {:error, :checkpoint_pending}

      state.current && cut in [{:before, :last_user}, {:before, state.current.run_id}] ->
        {:error, :busy}

      true ->
        :ok
    end
  end

  def check_store(state, store, key), do: {:reply, validate_destination(state, store, key), state}

  defp validate_destination(state, store, key) do
    if key == {state.namespace, state.agent_id} and
         Retention.Subject.same_store?(state.store, store),
       do: :ok,
       else: {:error, :destination_store_mismatch}
  end

  def discard_rejected(state, store, {_, id} = key, generation) do
    with :ok <- validate_destination(state, store, key),
         :ok <- discard(state, id, generation) do
      {:stop, {:shutdown, :regeneration_rejected}, :ok, state}
    else
      {:error, _} = error -> {:reply, error, state}
    end
  end

  def create(%Scope{store: {module, config}, namespace: namespace}, origin, destination, cut)
      when module in [Store.ETS, Store.Postgres] do
    with :ok <- RuntimeIdentity.validate(namespace, origin),
         :ok <- RuntimeIdentity.validate(namespace, destination),
         true <- origin != destination or {:error, :destination_exists},
         [] <- ExAgent.Runtime.Index.retention_owners(:agent, namespace, destination) do
      Store.protect(
        fn ->
          module.retention_subject(config, {namespace, :agent, origin}, {:fork, destination, cut})
        end,
        :load
      )
    else
      [_ | _] -> {:error, :destination_exists}
      error -> error
    end
  end

  def create(_, _, _, _), do: {:error, :unsupported_store_capability}

  # The rejected destination can discard its own unused seed in a single
  # GenServer call. The Store checks the generation, revision, admissions
  # and remaining inventory references.
  def discard(
        %State{
          agent_id: id,
          status: :idle,
          revision: 1,
          seq: 0,
          checkpoint_error: nil,
          continuation_checkpoint: nil,
          attachments: attachments
        } =
          state,
        id,
        generation
      )
      when map_size(attachments) == 0,
      do: discard(state.store, id, generation, self())

  def discard(%State{}, _, _), do: {:error, :fork_in_use}
  def discard(store, id, generation), do: discard(store, id, generation, nil)

  defp discard(store, id, generation, owner) do
    case Store.scope_parts(store) do
      {:ok, scoped, {module, _}, namespace} when module in [Store.ETS, Store.Postgres] ->
        discard_seed(scoped, namespace, id, generation, owner)

      _ ->
        {:error, :unsupported_store_capability}
    end
  end

  defp discard_seed(store, namespace, id, generation, owner) do
    with :ok <- RuntimeIdentity.validate(namespace, id),
         [] <-
           Enum.reject(
             ExAgent.Runtime.Index.retention_owners(:agent, namespace, id),
             &(&1 == owner)
           ),
         {:ok, :sealed} <- Subject.access(store, id, {:discard_fork, generation}) do
      :ok
    else
      [_ | _] -> {:error, :fork_in_use}
      error -> error
    end
  end

  # A seed can be discarded only while an independent copy of every inherited
  # inventory entry is still present in its retention family.
  def check_unused_seed(bytes, key, {_, id} = physical, documents, read) do
    case Subject.read(bytes, key, id) do
      {:ok, %Snapshot{revision: 1, metadata: %{"forked_from" => _}} = snapshot} ->
        remaining = Enum.reject(documents, &(elem(&1, 1) == physical))
        retained_references(Inventory.entries(snapshot), remaining, read)

      {:ok, _} ->
        {:error, :fork_in_use}

      {:error, _} = error ->
        error
    end
  end

  defp retained_references([], _, _), do: :ok
  defp retained_references(_, [], _), do: {:error, :fork_retained_references}

  defp retained_references(entries, [{key, {_, id} = physical} | rest], read) do
    with {:ok, bytes} <- read.(physical),
         {:ok, retained} <- Subject.read_inventory(bytes, key, id) do
      retained = MapSet.new(retained)
      missing = Enum.reject(entries, &MapSet.member?(retained, &1))
      retained_references(missing, rest, read)
    end
  end

  defp load_source(store, id) do
    with {:ok, scoped, {module, _}, namespace} when module in [Store.ETS, Store.Postgres] <-
           Store.scope_parts(store),
         %{continuation: :atomic} <- Store.capabilities(scoped),
         :ok <- Subject.open?(scoped, id) do
      case Store.load_record(scoped, :agent, id) do
        {:ok, record} ->
          with {:ok, {snapshot, history}} <-
                 Record.snapshot_with_history(record["snapshot"], {namespace, :agent, id}),
               do: record_source(record, snapshot, history)

        {:error, :legacy_snapshot} ->
          with {:ok, snapshot} <- Store.load_agent_snapshot(scoped, id),
               do: source(snapshot, nil)

        error ->
          error
      end
    else
      {:error, _} = error -> error
      _ -> {:error, :unsupported_store_capability}
    end
  end

  # The Store calls this under the subject boundary, using its confirmed document.
  def build(bytes, {namespace, :agent, origin} = key, physical, destination, cut) do
    with {:ok, source} when not is_nil(source) <- Subject.read(bytes, key, physical),
         {:ok, snapshot, messages, execution} <- source(source, key),
         {:ok, turn, before, through, prompt} <- settled_turn(messages, cut, snapshot, execution),
         history = if(match?({:after, _}, cut), do: through, else: before),
         {history, rows} <- retire_reasoning(history, snapshot.accepted_rows || []),
         :ok <- Retention.check(history, Record.max_bytes(), :history) do
      lineage = %{"id" => origin, "turn_ref" => turn.id}

      seed =
        Snapshot.new(
          agent_id: destination,
          history: history,
          usage: Usage.sum([]),
          metadata: %{"forked_from" => lineage},
          output_guarded: snapshot.output_guarded,
          accepted_rows: if(rows != [], do: rows),
          revision: 1
        )

      {:ok, seed, %{namespace: namespace, id: destination, forked_from: lineage}, prompt}
    else
      {:ok, nil} when elem(cut, 0) == :before -> {:error, :turn_not_found}
      {:ok, nil} -> {:error, :not_found}
      error -> error
    end
  end

  defp source(%Record.Checked{record: record, history: history}, key) do
    with {:ok, snapshot} <- Record.snapshot(record["snapshot"], key),
         do: record_source(record, snapshot, history)
  end

  defp source(%Snapshot{} = snapshot, _key) do
    with {:ok, history} <- Snapshot.messages(snapshot), do: {:ok, snapshot, history, nil}
  end

  defp record_source(record, snapshot, history) do
    history =
      if GuardrailEvidence.unreviewed_reconciled_response?(record),
        do: Enum.drop(history, -1),
        else: history

    {:ok, snapshot, history, record["execution"]}
  end

  defp settled_turn(messages, cut, snapshot, execution) do
    with {:ok, turn, before, through} <- select(messages, cut),
         :ok <- closed(through, before, turn, snapshot, execution),
         {:ok, prompt} <- prompt(turn.input, cut) do
      {:ok, turn, before, through, prompt}
    end
  end

  defp select(messages, cut) do
    starts = turn_starts(messages)
    selected = choose_turn(starts, cut)

    case selected do
      %{id: id} = turn when is_binary(id) ->
        {before, rest} = Enum.split(messages, turn.start)
        {:ok, turn, before, before ++ Enum.take(rest, turn.stop - turn.start)}

      _ ->
        {:error, :turn_not_found}
    end
  end

  defp turn_starts(messages) do
    {turns, count} =
      messages
      |> Enum.with_index()
      |> Enum.reduce({[], 0}, fn {message, pos}, {turns, _} ->
        {start_turn(message, pos, turns), pos + 1}
      end)

    {turns, _} =
      Enum.map_reduce(turns, count, fn turn, stop ->
        {Map.put(turn, :stop, stop), turn.start}
      end)

    turns
  end

  defp start_turn(%Request{run_id: id, parts: parts}, pos, turns) do
    case Enum.find(parts, &Part.turn_input?/1) do
      nil -> turns
      _ when is_binary(id) and turns != [] and hd(turns).id == id -> turns
      input -> [%{id: id, start: pos, input: input} | turns]
    end
  end

  defp start_turn(_, _, turns), do: turns

  defp choose_turn(turns, {:before, :last_user}),
    do: Enum.find(turns, &is_struct(&1.input, Part.User))

  defp choose_turn(turns, {_, id}) do
    case Enum.filter(turns, &(&1.id == id)) do
      [turn] -> turn
      _ -> nil
    end
  end

  defp closed(history, before, turn, snapshot, execution) do
    with :ok <- closed_effects(history, turn, execution),
         :ok <- closed_returns(history, before, execution),
         true <- Retention.executable?(history) or {:error, :omitted_payload_history},
         {:ok, _} <- Projection.groups(history) do
      terminal? =
        List.last(history) |> match_response?() or
          Enum.any?(snapshot.accepted_rows || [], fn [position, _] ->
            position == turn.stop - 1
          end) or
          (execution != nil and execution["run_id"] == turn.id and
             execution["state"] == "completed")

      if terminal?, do: :ok, else: {:error, :turn_not_closed}
    else
      {:error, reason} when reason in [:unresolved_tool_calls, :invalid_message_sequence] ->
        {:error, :open_effects}

      error ->
        error
    end
  end

  defp closed_returns(history, before, execution) do
    # Earlier failed turns in a snapshot have no journal that can replay or
    # reconcile their historical returns. The selected turn must still be settled.
    unknown_scope = if is_nil(execution), do: Enum.drop(history, length(before)), else: history

    if Enum.any?(history, &return_status?(&1, :deferred)) or
         Enum.any?(unknown_scope, &return_status?(&1, :unknown)),
       do: {:error, :open_effects},
       else: :ok
  end

  defp return_status?(%Request{parts: parts}, status),
    do: Enum.any?(parts, &match?(%Part.ToolReturn{status: ^status}, &1))

  defp return_status?(_, _), do: false

  defp match_response?(%Response{payload_omitted: nil, finish_reason: finish} = response)
       when finish in [:stop, nil],
       do: not Response.commentary_only?(response)

  defp match_response?(_), do: false

  defp closed_effects(_history, _turn, nil), do: :ok

  defp closed_effects(history, turn, execution) do
    run = execution["run_id"]

    includes_run? =
      turn.id == run or Enum.any?(history, &match?(%Request{run_id: ^run}, &1))

    if includes_run? and
         (execution["state"] in ~w(claimed pending ready uncertain) or
            Record.unresolved?(execution) or Deferral.open(execution) != [] or
            Retry.retention_blocked?(execution)),
       do: {:error, :open_effects},
       else: :ok
  end

  defp prompt(_, {:after, _}), do: {:ok, nil}
  defp prompt(%Part.User{content: content}, {:before, _}), do: {:ok, content}
  defp prompt(_, _), do: {:error, :not_a_user_turn}

  defp retire_reasoning(history, rows) do
    accepted = Map.new(rows, fn [pos, text] -> {pos, text} end)

    {messages, final_rows, _} =
      history
      |> Enum.with_index()
      |> Enum.reduce({[], [], 0}, fn {message, pos}, {messages, rows, count} ->
        projected = Projection.retire_reasoning(message)
        text = Map.get(accepted, pos)

        if match?(%Response{parts: []}, projected) and projected != message and is_nil(text) do
          {messages, rows, count}
        else
          rows = if is_binary(text), do: [[count, text] | rows], else: rows
          {[projected | messages], rows, count + 1}
        end
      end)

    {Enum.reverse(messages), Enum.reverse(final_rows)}
  end

  def lineage(metadata, %{"forked_from" => forked_from}),
    do: Map.put(metadata || %{}, "forked_from", forked_from)

  def lineage(metadata, _), do: metadata

  # A standalone fork snapshot is a seed for the destination's first C7 run.
  # The same CAS that creates the journal replaces the seed.
  def load_seed(store, id) do
    with {:ok, %{fork?: true}} <- Subject.access(store, id, :status),
         {:ok, snapshot} <- Store.load_agent_snapshot(store, id) do
      {:ok, snapshot}
    else
      {:ok, _} -> {:error, :legacy_snapshot}
      error -> error
    end
  end

  def seed_fence(snapshot) do
    {:ok, digest} =
      snapshot |> Record.snapshot_data() |> Map.delete("saved_at") |> Record.digest()

    {:fork_seed, digest}
  end

  def confirm_seed(store, id, expected) do
    with {:ok, seed} <- load_seed(store, id) do
      if seed_fence(seed) == expected, do: {:seed, seed}, else: {:error, :superseded}
    else
      {:error, :not_found} -> {:error, :superseded}
      {:error, :atomic_record_required} -> {:error, :superseded}
      error -> error
    end
  end

  def seed_payload(payload, {:fork_seed, digest}), do: Map.put(payload, "fork_seed", digest)
  def seed_payload(payload, _), do: payload

  def transition_record(bytes, {namespace, :agent, id} = key, expected, command, fork?) do
    seed? = Map.has_key?(command["payload"], "fork_seed")

    case Storage.checked_record(bytes, key) do
      {:error, :legacy_snapshot} when fork? and expected == :absent ->
        with {:ok, physical} <- RuntimeIdentity.key(namespace, :agent, id),
             {:ok, snapshot} <- Storage.snapshot(bytes, :agent, physical),
             {:fork_seed, digest} <- seed_fence(%{snapshot | agent_id: id}),
             true <-
               command["operation"] in ~w(create create_cancelled) and
                 command["payload"]["fork_seed"] == digest do
          {:ok, {:fork_seed, digest}}
        else
          false -> {:error, :conflict}
          error -> error
        end

      {:ok, nil} when seed? ->
        {:error, :conflict}

      result ->
        result
    end
  end
end
