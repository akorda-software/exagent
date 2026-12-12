defmodule ExAgent.Coordination.Flow do
  import Kernel, except: [binding: 1]

  @moduledoc stability: :candidate
  @moduledoc """
  A bounded, trusted host router or fan-out/fan-in.

  **Stability — Candidate.**

  A router's versioned `:select` callback returns `{:ok, id}` for one declared branch or `{:error, reason}`. A
  parallel flow admits every declared branch, with at most `:max_concurrency`
  live branch workers. Router and parallel branches receive the root input.
  A map flow runs a single versioned branch template for each item of the
  manifest passed to `run/3`. All branches may delegate through ordinary agent
  tools. Portable outcomes follow definition order for static branches and
  manifest order for map branches.

  `:failure_policy` is `:fail_fast` or `:collect`. Collect includes confirmed
  failures in the ordered outcomes; uncertain IO always blocks continuation.
  A versioned optional `:merge` callback receives the ordered portable outcomes.
  Without one, that list is the result. Selection and merge are admitted and
  checkpointed host phases: a crash after admission requires explicit recovery
  and never replays an uncertain callback.

  For a confirmed failure of selection or merge, `RunError.partial.error_phase`
  is `:select` or `:merge`. Restore preparation failures use `:prepare`.
  A failed branch returns its own live reason, as a sequence step does.
  A terminal resume reads the phase and portable error from the record.

  Selection and merge are pure trusted host callbacks. They run in separate
  tasks under the root and attempt deadlines. Pass data explicitly. A timeout
  after admission leaves the host phase unresolved. Put external effects in
  agent tools, where intent/outcome and approval are journaled. Their explicit
  versions identify the host code; change a version when its behavior changes.

  There are at most 32 branches, concurrency is 1..32 (default 4), and the merged
  result and each branch result have separate portable JSON limits of 65,536
  bytes (`:max_result_bytes` and `:max_branch_result_bytes`, which may be lowered). These
  limits do not guarantee admission of every branch/delegation depth into the
  existing 8 MiB journal. The complete portable definition, including its fingerprint,
  must also fit in 65,536 JSON bytes at construction. Ordinary scope authority
  and checkpoint admission apply.

  ## Options for `new/1`

  | Option | Contract |
  | --- | --- |
  | `:id`, `:version` | Required strings identifying the trusted definition. |
  | `:kind` | Required. Use `:router` to select one branch, `:parallel` to run every branch or `:map` to run a template for each input item. |
  | `:steps` | Router and parallel only. Required list of 1 to 32 steps with distinct IDs, defined as in `ExAgent.Coordination.Composition.new/1` without input mappers. |
  | `:template` | Map only. Required single step descriptor without an input mapper. Its versioned references identify the agent, policy, model and output contract. |
  | `:max_items` | Map only. Maximum manifest length, from 1 to 32. Defaults to 32. |
  | `:select` | Router-only function of the root input. Return `{:ok, step_id}` or `{:error, reason}`. |
  | `:select_version` | Required version string for the router's selector. |
  | `:merge` | Optional function of the ordered branch outcomes. Return `{:ok, json_value}` or `{:error, reason}`. Defaults to returning the list of outcomes. |
  | `:merge_version` | Required version string when supplying `:merge`. |
  | `:max_concurrency` | Maximum live branch workers, from 1 to 32. Defaults to 4. |
  | `:failure_policy` | `:fail_fast` stops admitting branches on a confirmed failure and is the default for routers and parallel flows. `:collect` includes confirmed failures in the ordered outcomes and is the default for map flows. |
  | `:max_result_bytes`, `:max_branch_result_bytes` | JSON byte caps for the merged result and each branch result. Both accept 1 through 65,536 and default to 65,536. |
  """

  alias ExAgent.Continuation.{Authority, CompositionRestore, Record, ToolEvidence, Worker, Writer}
  alias ExAgent.Coordination.{Composition, WorkflowBinding}
  alias ExAgent.Coordination.Flow.Manifest
  alias ExAgent.{ExecutionScope, Retention, RunError}
  alias ExAgent.Observability.OpenTelemetry, as: Observability
  alias ExAgent.Tool.JSON

  @enforce_keys [
    :id,
    :version,
    :kind,
    :steps,
    :max_concurrency,
    :failure_policy,
    :max_result_bytes,
    :max_branch_result_bytes,
    :fingerprint
  ]
  @fields @enforce_keys ++ [:select, :select_version, :merge, :merge_version, :max_items]
  defstruct @fields

  @opaque t :: %__MODULE__{}

  @doc """
  Construct a bounded router, parallel flow or map flow. See the module's options table.
  Invalid definitions raise `ArgumentError`.
  """
  @spec new(keyword()) :: t()
  def new(opts) do
    defaults = [
      max_concurrency: 4,
      max_result_bytes: 65_536,
      max_branch_result_bytes: 65_536
    ]

    opts =
      ExAgent.Options.validate!(
        opts,
        "Flow",
        ~w(id version kind steps template max_items select select_version merge merge_version failure_policy)a ++
          defaults,
        [:id, :version, :kind]
      )

    opts = definition_options(opts)
    definition = struct!(__MODULE__, Keyword.put(opts, :fingerprint, nil))
    {steps, data} = identity(definition)
    %{definition | steps: steps, fingerprint: data["fingerprint"]}
  end

  defp definition_options(opts) do
    if opts[:kind] == :map do
      check!(Keyword.has_key?(opts, :template), "template is required")
      check!(not Keyword.has_key?(opts, :steps), "steps option for a map")
      {template, opts} = Keyword.pop(opts, :template)

      opts
      |> Keyword.put(:steps, [template])
      |> Keyword.put_new(:max_items, Manifest.max_items())
      |> Keyword.put_new(:failure_policy, :collect)
    else
      check!(Keyword.has_key?(opts, :steps), "steps are required")

      check!(
        not Keyword.has_key?(opts, :template),
        "template option for a router or parallel flow"
      )

      check!(
        not Keyword.has_key?(opts, :max_items),
        "max_items option for a router or parallel flow"
      )

      Keyword.put_new(opts, :failure_policy, :fail_fast)
    end
  end

  @doc "Return the portable identity after validating the trusted definition and its fingerprint."
  @spec binding(t()) :: map()
  def binding(%__MODULE__{} = definition) do
    check!(Enum.all?(@fields, &Map.has_key?(definition, &1)), "definition")
    {_, data} = identity(definition)
    check!(definition.fingerprint === data["fingerprint"], "fingerprint")
    data
  end

  def binding(_), do: raise(ArgumentError, "expected a Flow definition")

  @doc "Compare a stored identity with the trusted Flow definition."
  @spec validate_binding(t(), term()) ::
          :ok | {:error, :invalid_composition_binding | :composition_definition_changed}
  def validate_binding(d, stored) do
    current = binding(d)

    with :ok <- validate_stored(stored) do
      if current === stored, do: :ok, else: {:error, :composition_definition_changed}
    end
  end

  defp identity(d) do
    check!(Record.text?(d.id), "id")
    check!(Record.text?(d.version), "version")
    check!(d.kind in [:router, :parallel, :map], "kind")
    check!(is_integer(d.max_concurrency) and d.max_concurrency in 1..32, "max_concurrency")
    check!(d.failure_policy in [:fail_fast, :collect], "failure_policy")
    check!(is_integer(d.max_result_bytes) and d.max_result_bytes in 1..65_536, "max_result_bytes")

    check!(
      is_integer(d.max_branch_result_bytes) and d.max_branch_result_bytes in 1..65_536,
      "max_branch_result_bytes"
    )

    check!(if(d.kind == :router, do: is_function(d.select, 1), else: is_nil(d.select)), "select")

    check!(
      if(d.kind == :router, do: Record.text?(d.select_version), else: is_nil(d.select_version)),
      "select_version"
    )

    check!(is_nil(d.merge) or is_function(d.merge, 1), "merge")

    check!(
      if(d.merge, do: Record.text?(d.merge_version), else: is_nil(d.merge_version)),
      "merge_version"
    )

    if d.kind == :map do
      check!(match?([_], d.steps), "template")
      check!(Manifest.item_limit?(d.max_items), "max_items")
    else
      check!(is_list(d.steps) and length(d.steps) in 1..32, "steps")
      check!(is_nil(d.max_items), "max_items")
    end

    steps =
      Enum.with_index(d.steps, fn step, index ->
        step = Composition.normalize_step!(step, index)
        check!(not Map.has_key?(step, :input), "steps[#{index}].input")
        step
      end)

    check!(length(steps) == MapSet.size(MapSet.new(steps, & &1.id)), "steps.id")

    data = %{
      "kind" => Atom.to_string(d.kind),
      "id" => d.id,
      "version" => d.version,
      "max_concurrency" => d.max_concurrency,
      "failure_policy" => Atom.to_string(d.failure_policy),
      "max_result_bytes" => d.max_result_bytes,
      "max_branch_result_bytes" => d.max_branch_result_bytes,
      "select_version" => d.select_version,
      "merge_version" => d.merge_version
    }

    data =
      if d.kind == :map do
        Map.merge(data, %{
          "flow_definition_version" => 2,
          "template" => Composition.step_binding(hd(steps), 0),
          "max_items" => d.max_items
        })
      else
        Map.merge(data, %{
          "flow_definition_version" => 1,
          "steps" => Enum.map(steps, &Composition.step_binding(&1, 0))
        })
      end

    {:ok, hash} = Record.digest(data)
    data = Map.put(data, "fingerprint", hash)
    check!(WorkflowBinding.within_size_limit?(data), "binding exceeds 65536 bytes")
    {steps, data}
  end

  defp check!(true, _path), do: :ok
  defp check!(false, path), do: raise(ArgumentError, "invalid Flow #{path}")

  @doc false
  defdelegate validate_stored(binding), to: WorkflowBinding, as: :validate_flow

  @doc """
  Execute a flow using the supplied continuation configuration.

  For `:map`, pass an ordered list of `%{id: id, input: value}` items or their
  string-keyed equivalents. IDs are unique UTF-8 strings of 1 to 512 bytes.
  The manifest may be empty and must fit in 65,536 bytes of JSON. Each string
  input becomes the prompt verbatim. Other JSON values become canonical JSON
  text. The Flow commits the manifest when it creates the continuation.
  The result's steps and default output follow the manifest order and use its
  IDs. Set `:step_options` using the template's ID to apply them to every item.
  """
  @spec run(t(), term(), keyword()) ::
          {:ok, ExAgent.Coordination.result()} | {:error, RunError.t()}
  def run(definition, input, opts \\ []) do
    with :ok <- Composition.check_features(definition, :flow),
         identity = binding(definition),
         :ok <- Composition.run_options(definition, opts, :flow),
         {:ok, config} <- Composition.run_config(definition, identity, opts[:continuation]),
         {:ok, input} <- normalize_input(definition, input),
         root_opts = Keyword.get(opts, :root_options, []),
         bound = Writer.bind_run_options(Keyword.put(root_opts, :continuation, config)),
         config = bound[:continuation],
         {:ok, root} <- ExecutionScope.start_structural(new_id(), root_opts) do
      try do
        case Writer.open(%{run_id: root.run_id, execution_scope: root, input: input}, config) do
          {:ok, writer, opened} ->
            try do
              with {:opened, record} when is_map(record) <- {:opened, opened},
                   :ok <- Writer.delegate_definitions(writer, opts[:delegate_definitions] || []) do
                execute(definition, root, writer, config, opts, %{})
              else
                {:opened, {:error, reason}} ->
                  failure(definition, writer, config, reason, nil, :open)

                {:error, reason} ->
                  failure(definition, writer, config, reason, nil, :prepare)
              end
            after
              Writer.stop(writer)
            end

          {:error, reason} ->
            failure(definition, nil, config, reason)
        end
      after
        ExecutionScope.stop(root)
      end
    else
      {:error, reason} -> failure(definition, nil, nil, reason)
    end
  end

  defp normalize_input(%{kind: :map, max_items: limit}, input),
    do: Manifest.normalize(input, limit)

  defp normalize_input(_, input), do: {:ok, input}

  @doc false
  @spec branch_step(t(), String.t()) :: map() | nil
  def branch_step(%__MODULE__{kind: :map, steps: [template]}, id), do: %{template | id: id}
  def branch_step(%__MODULE__{steps: steps}, id), do: Enum.find(steps, &(&1.id === id))

  @doc false
  def branch_options(binding, id, opts),
    do: Map.get(opts[:step_options] || %{}, binding["template"]["id"] || id, [])

  @doc """
  Resume from an exact continuation reference or read a confirmed terminal
  result. Use the `:continuation` returned by a successful recovery or
  reconciliation, or read the current reference with
  `ExAgent.Continuation.get/2`. A stale or invalid reference gives a run error
  with reason `:continuation_conflict`. A matching revision that cannot resume
  gives `{:continuation_not_ready, status}`.
  """
  @spec resume(t(), ExAgent.Continuation.continuation_reference(), keyword()) ::
          {:ok, ExAgent.Coordination.result()} | {:error, RunError.t()}
  def resume(definition, reference, opts \\ []) do
    with :ok <- Composition.check_features(definition, :flow),
         identity = binding(definition),
         :ok <- Composition.run_options(definition, opts, :flow),
         {:ok, config} <- Composition.run_config(definition, identity, opts[:continuation]),
         bound =
           Writer.bind_run_options(Keyword.put(opts[:root_options] || [], :continuation, config)),
         config = bound[:continuation],
         {:ok, record, config} <-
           CompositionRestore.flow_preflight(definition, reference, config, opts) do
      case record["execution"]["state"] do
        "completed" ->
          {:ok, project(definition, record, config)}

        state when state in ~w(failed expired cancelled) ->
          ExAgent.Coordination.Result.terminal(definition, record, config)

        "ready" ->
          resume_claim(definition, record, config, opts)
      end
    else
      {:error, reason, record, config} -> failure(definition, nil, config, reason, record)
      {:error, reason} -> failure(definition, nil, nil, reason)
    end
  end

  defp resume_claim(d, baseline, config, opts) do
    case Writer.claim_composition(baseline, config) do
      {:ok, writer, record} ->
        try do
          with :ok <- CompositionRestore.flow_admission(record, opts) do
            frame = record["execution"]["progress"]["runtime"]
            authority = frame["authority"][frame["run_id"]]

            root_opts =
              Authority.intersect(authority, authority["usage"], opts[:root_options] || [])

            case ExecutionScope.start_structural(frame["run_id"], root_opts) do
              {:ok, root} ->
                try do
                  with :ok <- Writer.bind_composition_scope(writer, root),
                       {:ok, record} <- close_recovered_vetoes(writer, record),
                       :ok <-
                         Writer.delegate_definitions(writer, opts[:delegate_definitions] || []),
                       {:ok, restored} <-
                         safe_restore(writer, root, record, config, d, opts) do
                    execute(
                      d,
                      root,
                      writer,
                      config,
                      opts,
                      restored,
                      baseline["execution"]["pause_trace"]
                    )
                  else
                    {:restore_error, reason} ->
                      failure(d, writer, config, reason, nil, :prepare)

                    {:error, reason} ->
                      failure(d, writer, config, reason, nil, :prepare)
                  end
                after
                  ExecutionScope.stop(root)
                end

              {:error, reason} ->
                failure(d, writer, config, reason)
            end
          else
            {:error, reason} -> failure(d, writer, config, reason)
          end
        after
          Writer.stop(writer)
        end

      {:error, {:composition_claim_failed, error, token}} ->
        reason =
          case error do
            {:error, reason} -> reason
            other -> other
          end

        pending = Writer.record_metadata(baseline, config, token)
        failure(d, nil, config, reason, baseline, :open, pending)

      {:error, reason} ->
        failure(d, nil, config, reason, baseline)
    end
  end

  # A recovered claim has no live workers of the fenced attempt. Close any
  # certified veto before restoring agents, codecs or delegated children.
  defp close_recovered_vetoes(writer, record) do
    flow = record["execution"]["progress"]["runtime"]["flow"]

    case Enum.filter(flow["selected"], &match?(%{"kind" => "output"}, flow["failures"][&1])) do
      [] ->
        {:ok, record}

      vetoes ->
        Enum.reduce_while(vetoes, :ok, fn id, :ok ->
          case Writer.flow_branch_done(writer, id) do
            :ok -> {:cont, :ok}
            {:error, _} = error -> {:halt, error}
          end
        end)
        |> case do
          :ok -> {:ok, Writer.confirmed_record(writer)}
          error -> error
        end
    end
  end

  defp safe_restore(writer, root, record, config, d, opts) do
    case ExAgent.prepare_flow_restore(writer, root, record, config, d, opts) do
      {:error, reason} -> {:restore_error, reason}
      result -> result
    end
  rescue
    e -> {:restore_error, {:composition_step_failed, Retention.reason(e)}}
  catch
    kind, reason -> {:restore_error, {:composition_step_failed, Retention.reason({kind, reason})}}
  end

  defp execute(d, root, writer, config, opts, restored, pause_trace \\ nil) do
    Observability.around(
      Observability.configuration(nil, opts),
      :run,
      Observability.workflow_attributes(%{run_id: root.run_id, root_run_id: root.run_id}, d.id),
      opts[:trace_context],
      pause_trace,
      fn operation ->
        Writer.observe_attempt(writer, operation)

        result =
          with :ok <- select(d, writer),
               {:ok, failed} <- branches(d, root, writer, opts, restored, operation),
               :ok <- Writer.flow_checkpoint(writer, "flow_drain", %{}) do
            record = Writer.confirmed_record(writer)

            if record["execution"]["state"] == "pending" do
              {:ok, project(d, record, config)}
            else
              merge(d, writer, config, failed)
            end
          else
            {:branch_error, id, reason} ->
              case failure(d, writer, config, reason) do
                {:error, %RunError{reason: :cancelled}} = cancelled ->
                  cancelled

                {:error, error} ->
                  {:error,
                   %{
                     error
                     | partial: %{
                         error.partial
                         | error_step_id: error.partial.error_step_id || id
                       }
                   }}
              end

            {:error, reason} ->
              failure(d, writer, config, reason)
          end

        Observability.run_result(operation, result)
        result
      end
    )
  end

  defp select(d, writer) do
    frame = Writer.confirmed_record(writer)["execution"]["progress"]["runtime"]

    if frame["flow"]["phase"] == "idle" do
      with {:ok, result} <- select_result(d, writer, frame["input"]) do
        case result do
          {:ok, selected} ->
            Writer.flow_checkpoint(writer, "flow_select", %{"selected" => selected})

          {:error, reason} ->
            with :ok <-
                   Writer.flow_checkpoint(writer, "flow_host_failed", %{
                     "error" => host_error(reason),
                     "marker" => nil
                   }),
                 do: {:error, reason}
        end
      end
    else
      if frame["flow"]["phase"] in ~w(running completed),
        do: :ok,
        else: {:error, :continuation_uncertain}
    end
  end

  defp select_result(%{kind: :parallel, steps: steps}, writer, _) do
    with :ok <- Writer.flow_checkpoint(writer, "flow_select_begin", %{}),
         do: {:ok, {:ok, Enum.map(steps, & &1.id)}}
  end

  defp select_result(%{select: select, steps: steps}, writer, input) do
    ids = Enum.map(steps, & &1.id)

    Writer.flow_callback(writer, "flow_select_begin", fn ->
      with {:ok, id} <- ExAgent.Coordination.Callback.invoke(:select, select, [input]) do
        if id in ids,
          do: {:ok, [id]},
          else: ExAgent.Coordination.Callback.failure(:select, id, :unknown_step)
      end
    end)
  end

  defp branches(d, root, writer, opts, restored, operation) do
    frame = Writer.confirmed_record(writer)["execution"]["progress"]["runtime"]

    queue =
      Enum.reject(frame["flow"]["selected"], fn id ->
        Enum.any?(frame["children"], fn {_, n} ->
          n["link"]["step_id"] == id and
            (n["status"] in ~w(completed failed cancelled) or
               (frame["frontier"]["state"] == "draining" and
                  frame["frontier"]["reason"] == "approval" and n["status"] == "suspended"))
        end)
      end)

    schedule(queue, %{}, {nil, %{}}, d, root, writer, opts, restored, operation)
  end

  # `error` stops scheduling; `failed` keeps each settled branch's live reason.
  defp schedule(queue, workers, {error, failed}, d, root, writer, opts, restored, operation) do
    frame = Writer.confirmed_record(writer)["execution"]["progress"]["runtime"]

    stop =
      error != nil or
        (frame["frontier"]["reason"] == "approval" and
           not (queue != [] and is_map(restored[hd(queue)]))) or
        (d.failure_policy == :fail_fast and frame["flow"]["failures"] != %{})

    {queue, workers} =
      if not stop and queue != [] and map_size(workers) < d.max_concurrency do
        [id | queue] = queue
        owner = self()

        leaf_opts =
          frame["binding"]
          |> branch_options(id, opts)
          |> Keyword.put(:observability, Observability.configuration(nil, opts))
          |> Keyword.put(:trace_context, Observability.context(operation))

        {pid, monitor} =
          spawn_monitor(fn ->
            run = %{
              continuation_version: 11,
              continuation: writer,
              execution_scope: root,
              run_id: "branch:" <> id,
              model_request_id: nil
            }

            result =
              try do
                Worker.run(run, :branch, nil, fn ->
                  case restored[id] do
                    nil -> ExAgent.run_composition_step(writer, d, id, leaf_opts)
                    node -> ExAgent.run_flow_restored(node, leaf_opts)
                  end
                end)
              rescue
                e -> {:error, Retention.reason(e)}
              catch
                kind, reason -> {:error, Retention.reason({kind, reason})}
              end

            send(owner, {:flow_branch_result, writer, self(), branch_reply(result)})
          end)

        {queue, Map.put(workers, monitor, %{pid: pid, step: id, result: nil})}
      else
        {if(stop, do: [], else: queue), workers}
      end

    cond do
      queue != [] and not stop and map_size(workers) < d.max_concurrency ->
        schedule(queue, workers, {error, failed}, d, root, writer, opts, restored, operation)

      map_size(workers) == 0 ->
        if error, do: {:branch_error, elem(error, 0), elem(error, 1)}, else: {:ok, failed}

      true ->
        receive do
          {:flow_branch_result, ^writer, pid, result} ->
            workers =
              Map.new(workers, fn {ref, w} ->
                {ref, if(w.pid == pid, do: %{w | result: result}, else: w)}
              end)

            schedule(queue, workers, {error, failed}, d, root, writer, opts, restored, operation)

          {:DOWN, ref, :process, pid, reason} when is_map_key(workers, ref) ->
            %{pid: ^pid, step: id, result: result} = workers[ref]
            settled = Writer.flow_branch_done(writer, id)

            error =
              case {settled, result, reason} do
                {:ok, {:ok, _}, :normal} ->
                  error

                {:ok, {:error, _}, :normal} ->
                  error

                {{:error, r}, {:error, outcome}, _} ->
                  error || {id, if(r == :continuation_uncertain, do: outcome, else: r)}

                {{:error, r}, _, _} ->
                  error || {id, r}

                _ ->
                  error || {id, :flow_branch_lost}
              end

            failed =
              case {settled, result, reason} do
                {:ok, {:error, live}, :normal} -> Map.put(failed, id, live)
                _ -> failed
              end

            schedule(
              queue,
              Map.delete(workers, ref),
              {error, failed},
              d,
              root,
              writer,
              opts,
              restored,
              operation
            )
        end
    end
  end

  # The Writer already holds the successful output. An uncertain branch can still need its error.
  defp branch_reply({:ok, _result}), do: {:ok, nil}
  defp branch_reply(other), do: other

  defp merge(d, writer, config, failed) do
    record = Writer.confirmed_record(writer)

    if record["execution"]["state"] == "failed" do
      terminal(d, record, config, failed)
    else
      outcomes = portable_outcomes(record)

      with {:ok, result} <- merge_result(d, writer, outcomes) do
        case result do
          {:ok, output} ->
            with :ok <- Writer.flow_checkpoint(writer, "flow_merge", %{"result" => output}),
                 do: terminal(d, Writer.confirmed_record(writer), config)

          {:error, reason, marker} ->
            reason =
              if marker,
                do: Retention.error(:output, marker["bytes"], marker["limit"]),
                else: reason

            with :ok <-
                   Writer.flow_checkpoint(writer, "flow_host_failed", %{
                     "error" => host_error(reason),
                     "marker" => marker
                   }),
                 do: failure(d, writer, config, reason)
        end
      end
      |> case do
        {:error, %RunError{}} = error -> error
        {:error, reason} -> failure(d, writer, config, reason)
        success -> success
      end
    end
  end

  defp merge_result(%{merge: nil, max_result_bytes: limit}, writer, outcomes) do
    with :ok <- Writer.flow_checkpoint(writer, "flow_merge_begin", %{}),
         do: {:ok, retained_merge({:ok, outcomes}, limit)}
  end

  defp merge_result(%{merge: merge, max_result_bytes: limit}, writer, outcomes) do
    Writer.flow_callback(writer, "flow_merge_begin", fn ->
      retained_merge(ExAgent.Coordination.Callback.invoke(:merge, merge, [outcomes]), limit)
    end)
  end

  defp retained_merge(reply, limit) do
    with {:callback, {:ok, result}} <- {:callback, reply},
         {:ok, value} <- JSON.normalize(result),
         {:ok, json} <- Record.canonical(value) do
      if byte_size(json) <= limit,
        do: {:ok, Retention.detach_slices(value)},
        else: {:error, :flow_result_limit, Retention.marker(:output, byte_size(json), limit)}
    else
      {:callback, {:error, reason}} -> {:error, reason, nil}
      _ -> {:error, {:callback_failed, :merge, :invalid_json}, nil}
    end
  end

  defp host_error(reason) do
    message =
      case reason do
        {:callback_failed, :select, {:unknown_step, _}} -> "Invalid Flow branch ID."
        {:callback_failed, :select, _} -> "Flow selector failed."
        {:callback_failed, :merge, :invalid_json} -> "Invalid Flow JSON result."
        {:callback_failed, :merge, _} -> "Flow merge failed."
        {:retention_limit_exceeded, _} -> "Flow result is too large."
      end

    %{ToolEvidence.error(reason) | "message" => message}
  end

  @doc false
  def portable_outcomes(record) do
    frame = record["execution"]["progress"]["runtime"]

    for id <- frame["flow"]["selected"] do
      node =
        Enum.find_value(frame["children"], fn {_, n} ->
          if n["link"]["step_id"] == id, do: n
        end)

      %{
        "id" => id,
        "status" => if(node, do: branch_status(node["status"]), else: "not_started"),
        "output" => if(node, do: node["result"]),
        "output_omitted" => if(node, do: node["result_omitted"] || node["error"]["omitted"]),
        "error" => if(node, do: node["error"])
      }
    end
  end

  # The record keeps "completed"; the public vocabulary of success is "succeeded".
  defp branch_status("completed"), do: "succeeded"
  defp branch_status(status), do: status

  @doc false
  defdelegate project(d, record, config, pending \\ nil), to: ExAgent.Coordination.Result

  # The branch that selected the fatal (the first in declared order) returns its
  # live reason, as a Composition step does. Without one in this attempt, the
  # confirmed error is returned as on reread.
  defp terminal(d, record, config, failed \\ %{}) do
    result = project(d, record, config)
    frame = record["execution"]["progress"]["runtime"]
    fatal = frame["frontier"]["fatal"]

    live =
      if fatal["run_id"],
        do: Map.get(failed, ExAgent.Continuation.Frame.branch_id11(frame, fatal["run_id"]))

    reason =
      case live do
        nil -> {:workflow_failed, fatal["error"]}
        %RunError{reason: reason} -> Retention.reason(reason)
        reason -> Retention.reason(reason)
      end

    if record["execution"]["state"] == "completed",
      do: {:ok, result},
      else: {:error, %RunError{reason: reason, partial: result, hint: RunError.hint_for(reason)}}
  end

  defp failure(
         d,
         writer,
         config,
         reason,
         record \\ nil,
         fallback_phase \\ nil,
         claim_pending \\ nil
       ) do
    {reason, hint} =
      case reason do
        %RunError{reason: cause, hint: hint} -> {cause, hint}
        cause -> {cause, nil}
      end

    resolved = Writer.failure_reason(writer, reason)
    hint = if resolved == reason, do: hint, else: nil
    confirmed = if writer, do: Writer.confirmed_record(writer), else: record
    record = if is_map(confirmed), do: confirmed, else: record

    if writer && record["execution"]["state"] == "cancelled" do
      ExAgent.Coordination.Result.terminal(d, record, config)
    else
      pending = if writer, do: Writer.pending(writer), else: claim_pending
      partial = project(d, record, config, pending)
      failure_result(partial, writer, resolved, hint, fallback_phase)
    end
  end

  defp failure_result(partial, writer, reason, hint, fallback_phase) do
    phase =
      cond do
        partial.continuation_checkpoint || reason == :continuation_frame_limit -> :checkpoint
        partial.error_phase -> partial.error_phase
        fallback_phase -> fallback_phase
        is_nil(writer) -> :open
        true -> :execute
      end

    partial = %{
      partial
      | status: if(reason in [:expired, :cancelled], do: :cancelled, else: :failed),
        error_phase: phase
    }

    partial =
      if phase == :execute || partial.continuation_checkpoint,
        do: ExAgent.Coordination.Result.partial_usage(partial),
        else: partial

    reason = Retention.reason(reason)
    {:error, %RunError{reason: reason, partial: partial, hint: hint || RunError.hint_for(reason)}}
  end

  defp new_id, do: "run_" <> Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)
end
