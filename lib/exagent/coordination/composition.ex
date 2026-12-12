defmodule ExAgent.Coordination.Composition do
  import Kernel, except: [binding: 1]

  @moduledoc stability: :candidate
  @moduledoc """
  Trusted-host definition of a bounded agent sequence.

  **Stability — Candidate.**

  `run/3` executes a durable, fail-fast sequence in one attempt. `resume/3` restores
  admitted ready boundaries without replaying completed steps. No agent, mapping, model codec or other callback runs
  during construction or binding validation.

  Definitions contain live host agents/codecs and must not be serialized. Only
  `binding/1` returns portable data. That binding cannot reconstruct a definition,
  grant authority, or prove that host code has not changed under the same version.
  Hosts must version agent definitions (including instructions/tools/settings),
  policy, model/codec, output contracts and input mappings when their meaning changes.
  Runtime Model bindings and tool inventories remain separate admission checks.

  Input mappers run in separate tasks under the step, root and attempt deadlines.
  Keep them pure and pass data explicitly. Recovery can run a mapper again if the
  mapped input was never confirmed. Put external effects in tools.
  """

  alias ExAgent.Continuation.Record
  alias ExAgent.Continuation.{Authority, Capabilities, CompositionRestore, Writer}
  alias ExAgent.{ExecutionScope, Retention, RunError}
  alias ExAgent.Coordination.{Flow, Result, WorkflowBinding}
  alias ExAgent.Observability.OpenTelemetry, as: Observability
  alias ExAgent.Tool.JSON

  @enforce_keys [:id, :version, :steps, :fingerprint]
  defstruct [:id, :version, :steps, :fingerprint]

  @opaque t :: %__MODULE__{
            id: String.t(),
            version: String.t(),
            steps: [map()],
            fingerprint: String.t()
          }

  @references [:definition, :policy, :model_ref, :output_ref]
  @step_keys [:id, :agent, :model_codec | @references]
  @max_steps 255

  @root_options ~w(usage_limits permissions approve estimate_cost deadline max_concurrent_requests permission_floor permission_floors fixture)a

  @doc """
  Execute a sequence using a required `:continuation` Writer configuration.

  Optional `:root_options` restrict the shared scope; its `:fixture`, an open
  `ExAgent.Fixture`, records or replays every step and delegated child (it is
  never persisted; pass it again to `resume/3`). `:step_options` maps step IDs
  to `ExAgent.run/3` options for that step, checked with the same rules:
  `:deps`, `:model_settings`, `:max_payload_bytes`, `:max_history_bytes`,
  `:on_progress`, `:permissions`, `:approve`, `:estimate_cost`, `:deadline`,
  `:max_concurrent_requests` and `:max_concurrent_tools`. The workflow owns `:continuation`,
  `:message_history`, `:stream_text`, `:observability` and `:trace_context`.
  Invalid workflow options raise `ArgumentError` before opening or claiming the continuation. For every
  direct step, both retention limits must be integers from 1 byte through 64 MiB.
  A supplied step option overrides the corresponding agent default.
  Each direct step's agent must also have valid usage limits, including when
  reading a completed run.
  `:observability` and `:trace_context` are ephemeral.
  Returns a portable confirmed result, or a RunError with the confirmed partial.
  A failed checkpoint retains its retry token; retrying it never executes a step.
  Pass a router or parallel flow to `ExAgent.Coordination.Flow.run/3`.
  A non-sequence definition fails before opening a continuation.
  """
  @spec run(t(), term(), keyword()) ::
          {:ok, ExAgent.Coordination.result()} | {:error, RunError.t()}
  def run(definition, input, opts \\ [])

  def run(%__MODULE__{} = definition, input, opts) do
    with :ok <- check_features(definition, :composition),
         identity = binding(definition),
         :ok <- run_options(definition, opts, :composition),
         {:ok, config} <- run_config(definition, identity, opts[:continuation]) do
      root_opts = Keyword.get(opts, :root_options, [])
      bound = Writer.bind_run_options(Keyword.put(root_opts, :continuation, config))
      config = bound[:continuation]
      id = "run_" <> Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)

      Observability.around(
        Observability.configuration(nil, opts),
        :run,
        Observability.workflow_attributes(%{run_id: id, root_run_id: id}, definition.id),
        opts[:trace_context],
        fn operation ->
          result = open_scope(definition, input, config, root_opts, opts, id, operation)
          Observability.run_result(operation, result)
          result
        end
      )
    else
      {:error, reason} -> failure(definition, nil, nil, nil, reason, nil, :open)
    end
  end

  def run(_, _, _), do: invalid_sequence()

  @doc """
  Resume a ready durable sequence or read its terminal result from the exact
  `:continuation` reference returned by `ExAgent.Continuation.get/2`.
  A stale or invalid reference gives a run error with reason
  `:continuation_conflict`. A matching revision that cannot resume gives
  `{:continuation_not_ready, status}`.

  Administrative recovery is explicit (`ExAgent.Continuation.recover/3`); this
  function never recovers an expired claim or refreshes a reference. Use
  `ExAgent.Coordination.Flow.resume/3` for a router or parallel flow. Confirmed
  completed steps are data only. Options match `run/3`.
  """
  @spec resume(t(), ExAgent.Continuation.continuation_reference(), keyword()) ::
          {:ok, ExAgent.Coordination.result()} | {:error, RunError.t()}
  def resume(definition, reference, opts \\ [])

  def resume(%__MODULE__{} = definition, reference, opts) do
    with :ok <- check_features(definition, :composition),
         identity = binding(definition),
         :ok <- run_options(definition, opts, :composition),
         {:ok, config} <- run_config(definition, identity, opts[:continuation]),
         bound =
           Writer.bind_run_options(
             Keyword.put(Keyword.get(opts, :root_options, []), :continuation, config)
           ),
         config = bound[:continuation],
         {:ok, boundary, record, config, step, status} <-
           CompositionRestore.sequence_preflight(definition, reference, config, opts) do
      cond do
        boundary in [:cancelled, :expired, :failed] ->
          Result.terminal(definition, record, config)

        boundary == :completed ->
          result = project(definition, record, config)

          case Enum.find(result.steps, & &1.output_omitted) do
            nil ->
              {:ok, result}

            omitted ->
              failure(
                definition,
                record,
                config,
                nil,
                {:composition_output_omitted, omitted.output_omitted},
                omitted.id,
                :checkpoint
              )
          end

        true ->
          resume_claim(definition, record, config, opts, boundary, step, status)
      end
    else
      {:error, reason, record, config} ->
        failure(definition, record, config, nil, reason, nil, :open)

      {:error, reason} ->
        failure(definition, nil, nil, nil, reason, nil, :open)
    end
  end

  def resume(_, _, _), do: invalid_sequence()

  defp invalid_sequence,
    do: raise(ArgumentError, "expected a Composition definition")

  defp resume_claim(definition, baseline, config, opts, boundary, step, status) do
    case Writer.claim_composition(baseline, config) do
      {:ok, writer, record} ->
        try do
          frame = record["execution"]["progress"]["runtime"]
          original = frame["authority"][frame["run_id"]]
          root_opts = Authority.intersect(original, original["usage"], opts[:root_options] || [])

          case ExecutionScope.start_structural(frame["run_id"], root_opts) do
            {:ok, root} ->
              try do
                with {:ok, deadline} <- Writer.attempt_deadline(writer),
                     :ok <- CompositionRestore.admission(record, boundary, step, opts),
                     :ok <- CompositionRestore.check_deadline(deadline),
                     :ok <- Writer.bind_composition_scope(writer, root),
                     :ok <-
                       Writer.delegate_definitions(
                         writer,
                         Keyword.get(opts, :delegate_definitions, [])
                       ),
                     :ok <- CompositionRestore.check_deadline(deadline),
                     :ok <-
                       if(is_nil(status),
                         do: ExecutionScope.restore_composition_tree(root, frame),
                         else: :ok
                       ) do
                  Observability.around(
                    Observability.configuration(nil, opts),
                    :run,
                    Observability.workflow_attributes(
                      %{
                        run_id: root.run_id,
                        root_run_id: root.run_id,
                        attempt_id: record["execution"]["attempt_id"]
                      },
                      definition.id
                    ),
                    opts[:trace_context],
                    baseline["execution"]["pause_trace"],
                    fn operation ->
                      restore =
                        if status,
                          do: %{
                            root: root,
                            step: step,
                            status: status,
                            boundary: boundary,
                            record: record
                          },
                          else: nil

                      result =
                        execute_steps(
                          definition,
                          config,
                          writer,
                          opts,
                          operation,
                          record,
                          restore
                        )

                      Observability.run_result(operation, result)
                      result
                    end
                  )
                else
                  {:error, reason} ->
                    failure(definition, record, config, nil, reason, step.id, :open)
                end
              after
                ExecutionScope.stop(root)
              end

            {:error, reason} ->
              failure(definition, record, config, nil, reason, step.id, :open)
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

        failure(
          definition,
          baseline,
          config,
          Writer.record_metadata(baseline, config, token),
          reason,
          step.id,
          if(token, do: :checkpoint, else: :open)
        )

      {:error, reason} ->
        failure(definition, baseline, config, nil, reason, step.id, :open)
    end
  end

  @doc false
  def run_options(definition, opts, frame) do
    ExAgent.Options.validate!(
      opts,
      "workflow",
      ~w(continuation root_options step_options delegate_definitions observability trace_context)a
    )

    root = Keyword.get(opts, :root_options, [])
    ExAgent.Options.validate!(root, "root_options", @root_options)
    check!(ExecutionScope.validate_structural_options(root) == :ok, "root_options")
    check!(is_nil(root[:approve]) or is_function(root[:approve], 1), "root_options.approve")

    check!(
      is_nil(root[:fixture]) or ExAgent.Fixture.valid?(root[:fixture]),
      "root_options.fixture"
    )

    check!(
      ExAgent.Continuation.Delegation.catalog?(Keyword.get(opts, :delegate_definitions, [])),
      "delegate_definitions"
    )

    check!(
      opts[:observability] in [nil, false] or is_struct(opts[:observability], Observability),
      "observability"
    )

    check!(
      is_nil(opts[:trace_context]) or is_struct(opts[:trace_context], Observability.Context),
      "trace_context"
    )

    steps = Keyword.get(opts, :step_options, %{})
    check!(is_map(steps) and not is_struct(steps), "step_options")

    Enum.each(steps, fn {id, options} ->
      check!(
        Enum.any?(definition.steps, &(&1.id == id)) and ExAgent.Run.Config.leaf_options?(options),
        "step_options"
      )
    end)

    Enum.each(Enum.with_index(definition.steps), fn {step, index} ->
      options = Map.get(steps, step.id, [])
      scope = Keyword.put(options, :usage_limits, step.agent.usage_limits)
      check!(ExecutionScope.validate_options(scope) == :ok, "steps[#{index}].usage_limits")

      for key <- [:max_history_bytes, :max_payload_bytes] do
        limit = Keyword.get(options, key, Map.get(step.agent, key))
        check!(Retention.limit?(limit), "steps[#{index}].#{key}")
      end
    end)

    Enum.reduce_while(definition.steps, :ok, fn step, :ok ->
      with :ok <- ExAgent.Run.Output.structural_mode(step.agent, frame),
           rules = ExAgent.Run.Capabilities.guardrails!(step.agent.capabilities),
           :ok <- Capabilities.guardrails(rules, frame) do
        {:cont, :ok}
      else
        error -> {:halt, error}
      end
    end)
  end

  # Scan declarations before binding: binding can evaluate capability packages.
  @doc false
  def check_features(definition, frame) do
    with :ok <- check_steps(definition, &ExAgent.Run.Handoff.check_durable(&1, frame)),
         do: check_steps(definition, &ExAgent.Run.Loop.check_structural_projection(&1, frame))
  end

  defp check_steps(%{steps: steps}, check) when is_list(steps) do
    Enum.reduce_while(steps, :ok, fn
      %{agent: %ExAgent{} = agent}, :ok ->
        case check.(agent) do
          :ok -> {:cont, :ok}
          error -> {:halt, error}
        end

      _, :ok ->
        {:cont, :ok}
    end)
  end

  defp check_steps(_, _), do: :ok

  defp check!(true, _path), do: :ok
  defp check!(false, path), do: raise(ArgumentError, "invalid workflow #{path}")

  @doc false
  def run_config(definition, identity, config) when is_map(config) and not is_struct(config) do
    derived = %{
      kind: :composition,
      composition: definition,
      definition: Map.take(identity, ~w(id version))
    }

    if Enum.all?(derived, fn {key, value} ->
         not Map.has_key?(config, key) or config[key] === value
       end),
       do: Writer.config(Map.merge(config, derived)),
       else: {:error, :invalid_continuation_configuration}
  end

  def run_config(_, _, _), do: {:error, :invalid_continuation_configuration}

  defp open_scope(definition, input, config, root_opts, opts, id, operation) do
    case ExecutionScope.start_structural(id, root_opts) do
      {:ok, scope} ->
        try do
          open_writer(definition, input, config, opts, scope, operation)
        after
          ExecutionScope.stop(scope)
        end

      {:error, reason} ->
        failure(definition, nil, config, nil, reason, nil, :open)
    end
  end

  defp open_writer(definition, input, config, opts, scope, operation) do
    case Writer.open(%{run_id: scope.run_id, execution_scope: scope, input: input}, config) do
      {:ok, writer, opened} ->
        try do
          opened =
            case Writer.delegate_definitions(writer, Keyword.get(opts, :delegate_definitions, [])) do
              :ok -> opened
              error -> error
            end

          case opened do
            {:error, reason} ->
              failure_from_writer(definition, config, writer, reason, nil, :open)

            record ->
              Observability.attributes(
                operation,
                Observability.ids(%{attempt_id: record["execution"]["attempt_id"]})
              )

              execute_steps(definition, config, writer, opts, operation, record)
          end
        after
          Writer.stop(writer)
        end

      {:error, reason} ->
        failure(definition, nil, config, nil, reason, nil, :open)
    end
  end

  defp execute_steps(definition, config, writer, opts, operation, opened, restore \\ nil) do
    Writer.observe_attempt(writer, operation)

    completed =
      opened["execution"]["progress"]["runtime"]["children"]
      |> Map.values()
      |> Enum.filter(&(&1["status"] == "completed"))
      |> Enum.map(& &1["link"]["step_id"])

    steps = Enum.reject(definition.steps, &(&1.id in completed))

    Enum.reduce_while(steps, {nil, opened}, fn step, {_, confirmed} ->
      leaf_opts =
        Keyword.get(opts, :step_options, %{})
        |> Map.get(step.id, [])
        |> Keyword.put(:trace_context, Observability.context(operation))
        |> Keyword.merge(Keyword.take(opts, [:observability]))

      restoring = not is_nil(restore) and restore.step.id == step.id

      outcome =
        if restoring do
          safe_restore(writer, restore, config, step, leaf_opts)
        else
          safe_step(writer, definition, step.id, leaf_opts)
        end

      {outcome, record, pending} = step_confirmation(writer, outcome, confirmed)

      case {record["execution"]["state"], outcome} do
        {"cancelled", _} ->
          {:halt, Result.terminal(definition, record, config)}

        {_, {:ok, %{status: :paused}}} ->
          {:halt, {:ok, project(definition, record, config, pending)}}

        {_, {:ok, _}} ->
          result = project(definition, record, config, pending)
          omitted = Enum.find(result.steps, & &1.output_omitted)

          if omitted do
            {:halt,
             failure(
               definition,
               record,
               config,
               pending,
               {:composition_output_omitted, omitted.output_omitted},
               step.id,
               :checkpoint
             )}
          else
            {:cont, {{:ok, result}, record}}
          end

        {_, {:error, error}} ->
          phase = error_phase(record, step.id, pending, error)

          phase =
            if restoring and phase == :execute and not is_struct(error, RunError) and
                 error != :continuation_owner_lost, do: :prepare, else: phase

          {:halt, failure(definition, record, config, pending, error, step.id, phase)}
      end
    end)
    |> case do
      {{:ok, result}, _} -> {:ok, result}
      error -> error
    end
  end

  # Keep only records actually received from Writer. It can adopt the
  # confirmed cancellation before projecting the step outcome.
  defp step_confirmation(writer, outcome, confirmed) do
    outcome = confirmed_failure(writer, outcome)

    case Writer.confirmed_record(writer) do
      {:error, reason} ->
        {{:error, reason}, confirmed, nil}

      record ->
        case Writer.pending(writer) do
          {:error, reason} -> {{:error, reason}, record, nil}
          pending -> {outcome, record, pending}
        end
    end
  end

  defp confirmed_failure(writer, {:error, %RunError{reason: reason} = error}),
    do: {:error, %{error | reason: Writer.failure_reason(writer, reason)}}

  defp confirmed_failure(writer, {:error, reason}),
    do: {:error, Writer.failure_reason(writer, reason)}

  defp confirmed_failure(_, outcome), do: outcome

  defp safe_step(writer, definition, id, opts) do
    ExAgent.run_composition_step(writer, definition, id, opts)
  rescue
    error -> {:error, {:composition_step_failed, Retention.reason(error)}}
  catch
    kind, reason -> {:error, {:composition_step_failed, Retention.reason({kind, reason})}}
  end

  defp safe_restore(writer, restore, config, step, opts) do
    ExAgent.restore_composition_step(
      writer,
      restore.root,
      restore.record,
      config,
      step,
      restore.status,
      restore.boundary,
      opts
    )
  rescue
    error -> {:error, {:composition_step_failed, Retention.reason(error)}}
  catch
    kind, reason -> {:error, {:composition_step_failed, Retention.reason({kind, reason})}}
  end

  defp error_phase(_, _, %{token: token}, _) when not is_nil(token), do: :checkpoint
  defp error_phase(_, _, _, %RunError{reason: :continuation_frame_limit}), do: :checkpoint

  defp error_phase(_, _, _, %RunError{reason: {:continuation_checkpoint_failed, _}}),
    do: :checkpoint

  defp error_phase(_, _, _, {:retention_limit_exceeded, %{boundary: :checkpoint}}), do: :mapping
  defp error_phase(_, _, _, {:callback_failed, :mapping, _}), do: :mapping
  defp error_phase(_, _, _, :continuation_owner_lost), do: :execute

  defp error_phase(record, id, _, error) do
    child =
      Enum.find_value(
        record["execution"]["progress"]["runtime"]["children"] || %{},
        fn {_, child} -> if child["link"]["step_id"] == id, do: child end
      )

    cond do
      child && child["result_omitted"] -> :checkpoint
      child || match?(%RunError{}, error) -> :execute
      true -> :prepare
    end
  end

  defp failure_from_writer(definition, config, writer, reason, id, phase) do
    {{:error, reason}, record, pending} =
      step_confirmation(writer, {:error, reason}, nil)

    failure(definition, record, config, pending, reason, id, phase)
  end

  defp failure(definition, record, config, pending, reason, id, phase) do
    reason =
      case reason do
        %RunError{reason: reason} -> reason
        reason -> reason
      end

    partial = project(definition, record, config, pending)

    phase =
      if partial.continuation_checkpoint || reason == :continuation_frame_limit,
        do: :checkpoint,
        else: phase

    partial = %{
      partial
      | status: if(reason in [:cancelled, :expired], do: :cancelled, else: :failed),
        output: nil,
        error_step_id: id,
        error_phase: phase
    }

    partial =
      if phase == :execute or reason == :continuation_owner_lost or
           (is_map(pending) and not is_nil(pending[:token])),
         do: Result.partial_usage(partial),
         else: partial

    reason = Retention.reason(reason)
    {:error, %RunError{reason: reason, partial: partial, hint: RunError.hint_for(reason)}}
  end

  @doc false
  defdelegate project(definition, record, config, pending \\ nil), to: Result

  @doc """
  Validate a sequence definition without executing user code other than the step
  capabilities' `tools/1`, which `ExAgent.new/1` also calls.

  Required keyword options: `:id`, `:version` (nonempty UTF-8 strings, at most
  512 bytes each), and `:steps` (1..255 atom-keyed maps with unique IDs).
  Optional `kind: :sequence` and `failure_policy: :fail_fast` are the only
  supported choices. Unknown or duplicate options are rejected.

  Each step requires `:id`, an `ExAgent` struct in `:agent`, versioned references
  `:definition`, `:policy`, `:model_ref`, `:output_ref`, and `:model_codec` with
  `dump/1` and `load/2` functions. References use the existing `%{id: ..., version:
  ...}` convention (string keys also accepted). A mapping requires both `:input`
  (a pure arity-2 function) and `:input_version` (a version string). It will receive
  the initial input and confirmed outputs by step ID when execution is integrated.
  Without mapping, the first input is initial input and successors use prior output.
  A step agent whose capabilities fail the guard of `ExAgent.new/1` (a 2.x hook, or
  capability tools missing from its inventory after a struct update) raises
  `ArgumentError`, here and when `run/3` or `resume/3` revalidate the definition.

  The complete encoded identity binding, including fingerprint, is limited to
  65,536 JSON bytes. This is a definition limit, not a runtime journal reservation.
  """
  @spec new(keyword()) :: t()
  def new(opts) do
    ExAgent.Options.validate!(
      opts,
      "Composition",
      [:id, :version, :steps, :kind, :failure_policy],
      [:id, :version, :steps]
    )

    check!(Keyword.get(opts, :kind, :sequence) == :sequence, "kind")
    check!(Keyword.get(opts, :failure_policy, :fail_fast) == :fail_fast, "failure_policy")
    {steps, binding} = build(opts[:id], opts[:version], opts[:steps])

    %__MODULE__{
      id: opts[:id],
      version: opts[:version],
      steps: steps,
      fingerprint: binding["fingerprint"]
    }
  end

  @doc """
  Return the explicitly versioned portable identity of a trusted definition.

  This is not an executable continuation frame. It contains no functions, agent
  structs, model state, credentials, dependency objects or tracing context. Host
  references themselves must be nonsecret. A mutated definition is revalidated.
  """
  @spec binding(t()) :: map()
  def binding(%__MODULE__{id: id, version: version, steps: steps, fingerprint: fingerprint}) do
    {_, binding} = build(id, version, steps)
    check!(binding["fingerprint"] === fingerprint, "fingerprint")
    binding
  end

  def binding(_), do: raise(ArgumentError, "expected a Composition definition")

  @doc false
  @spec steps(t()) :: [map()]
  def steps(%__MODULE__{steps: steps}), do: steps

  @doc false
  def trusted_binding(%{__struct__: module} = d)
      when module in [__MODULE__, ExAgent.Coordination.Flow],
      do: {:ok, module.binding(d)}

  def trusted_binding(_), do: {:error, :invalid_continuation_configuration}

  @doc """
  Validate stored identity against a freshly supplied trusted definition, without IO.

  Malformed/future bindings reject as `:invalid_composition_binding`; well-formed
  changed identities reject as `:composition_definition_changed`. Never load host
  definitions or resolve modules from the stored binding. This check alone is not
  runtime admission, approval, or validation of a continuation's journal/ledger.
  """
  @spec validate_binding(t() | Flow.t(), term()) ::
          :ok
          | {:error,
             :invalid_composition_binding
             | :composition_definition_changed
             | :invalid_continuation_configuration}
  def validate_binding(definition, stored) do
    with {:ok, current} <- trusted_binding(definition),
         :ok <- validate_stored(stored) do
      if current === stored, do: :ok, else: {:error, :composition_definition_changed}
    end
  end

  defp build(id, version, steps) do
    check!(Record.text?(id), "id")
    check!(Record.text?(version), "version")
    check!(bounded_steps?(steps), "steps")
    normalized = Enum.with_index(steps, &normalize_step!/2)
    check!(unique_ids?(normalized), "steps.id")

    data = %{
      "composition_definition_version" => 1,
      "kind" => "sequence",
      "id" => id,
      "version" => version,
      "steps" => Enum.with_index(normalized, &step_binding/2)
    }

    {:ok, hash} = Record.digest(data)
    binding = Map.put(data, "fingerprint", hash)
    check!(WorkflowBinding.within_size_limit?(binding), "binding exceeds 65536 bytes")
    {normalized, binding}
  end

  defp bounded_steps?(steps) when is_list(steps) and length(steps) in 1..@max_steps, do: true
  defp bounded_steps?(_), do: false

  defp unique_ids?(steps), do: MapSet.size(MapSet.new(steps, & &1.id)) == length(steps)

  @doc false
  def normalize_step!(step, index) do
    path = "steps[#{index}]"
    check!(is_map(step), path)
    mapped? = Map.has_key?(step, :input)
    keys = @step_keys ++ if(mapped?, do: [:input, :input_version], else: [])
    Enum.each(keys, &check!(Map.has_key?(step, &1), "#{path}.#{&1}"))
    check!(Record.exact?(step, keys), path)
    check!(Record.text?(step.id), "#{path}.id")
    check!(is_struct(step.agent, ExAgent), "#{path}.agent")
    ExAgent.Run.Config.leaf_definition!(step.agent)

    check!(
      Record.exact?(step.model_codec, [:dump, :load]) and is_function(step.model_codec.dump, 1) and
        is_function(step.model_codec.load, 2),
      "#{path}.model_codec"
    )

    if mapped? do
      check!(is_function(step.input, 2), "#{path}.input")
      check!(Record.text?(step.input_version), "#{path}.input_version")
    end

    Enum.reduce(@references, step, fn key, acc ->
      ref = Map.fetch!(step, key)

      with true <- is_map(ref) and map_size(ref) == 2,
           true <- Enum.all?(Map.values(ref), &Record.text?/1),
           {:ok, normalized} <- JSON.normalize(ref),
           true <- Record.reference?(normalized) do
        Map.put(acc, key, normalized)
      else
        _ -> raise ArgumentError, "invalid workflow #{path}.#{key}"
      end
    end)
  end

  @doc false
  def step_binding(step, index) do
    references = Map.new(@references, &{Atom.to_string(&1), Map.fetch!(step, &1)})

    Map.merge(references, %{
      "id" => step.id,
      "input_kind" =>
        if(Map.has_key?(step, :input),
          do: "host",
          else: if(index == 0, do: "initial", else: "previous_output")
        ),
      "input_version" => Map.get(step, :input_version)
    })
  end

  @doc false
  defdelegate validate_stored(binding), to: WorkflowBinding
end
