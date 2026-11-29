defmodule ExAgent.Run.Output do
  @moduledoc false
  # Output resolution: output configuration, native and output-tool
  # validation, host output validators and corrective retries.

  alias ExAgent.Tool
  alias ExAgent.Message.Part
  alias ExAgent.ExecutionScope
  alias ExAgent.Continuation.{GuardrailEvidence, OutputResolution, Record, Writer}
  alias ExAgent.Continuation.Capabilities, as: DurableCapabilities
  alias ExAgent.Observability.OpenTelemetry, as: Observability
  alias ExAgent.{OutputRepair, Run, RunError}
  alias ExAgent.OutputSchema.{Adapter, Compact}
  alias ExAgent.Run.ToolExecution

  @output_tool_name "final_result"
  @prompted_instruction "Respond only with a JSON object that matches this JSON Schema, " <>
                          "with no text or Markdown fences before or after it:\n\n"
  @prompted_retry "Respond only with a JSON object that matches the JSON Schema in the " <>
                    "instructions, with no text before or after it."
  @compact_prompted_instruction "Respond only with a valid JSON object (double-quoted keys and " <>
                                  "strings) matching this schema, with no text or Markdown fences " <>
                                  "before or after it:\n\n"
  @compact_prompted_retry "Respond only with a valid JSON object (double-quoted keys and strings) " <>
                            "matching the schema in the instructions, with no text before or after it."
  @union_prompted_instruction "Respond only with one JSON object with double-quoted keys " <>
                                "and strings. Choose exactly one branch as its sole outer key, " <>
                                "with its object as the value. Use this schema:\n\n"

  # When output is an Ecto schema module, the model is forced to call an output
  # tool whose args are the schema; we validate those args (retry on failure).
  # For `:text` there's no output tool and free-text responses are allowed.
  def output_config(%ExAgent{output: :text, output_mode: :tool}),
    do: {:text, [], true, nil}

  def output_config(%ExAgent{output: output, output_mode: :prompted} = agent)
      when is_list(output) do
    branches =
      for branch <- ExAgent.Output.branches!(output) do
        object = typed_object(agent, branch.module)
        {:ok, schema} = Tool.JSON.normalize(object.json_schema)

        schema =
          if branch.description,
            do: Map.put(schema, "description", branch.description),
            else: schema

        Map.merge(object, %{
          name: branch.name,
          json_schema: schema,
          description: branch.description
        })
      end

    schema = %{
      "type" => "object",
      "properties" => Map.new(branches, &{&1.name, &1.json_schema}),
      "minProperties" => 1,
      "maxProperties" => 1,
      "additionalProperties" => false
    }

    {:prompted, [], true, %{module: nil, json_schema: schema, branches: branches}}
  end

  # `:native` and `:prompted` carry the schema as the output object; the
  # continuation's output descriptor records the mode and the schema.
  def output_config(%ExAgent{output: output, output_mode: mode} = agent)
      when mode in [:native, :prompted] do
    {mode, [], true, typed_object(agent, output)}
  end

  def output_config(%ExAgent{output: output, output_mode: :tool}) do
    tools =
      for branch <- ExAgent.Output.branches!(output) do
        %Tool{
          name: branch.name,
          description: branch.description || "Return the final answer as structured data.",
          parameters_json_schema: ExAgent.OutputSchema.json_schema(branch.module),
          kind: :output,
          takes_ctx: false,
          call: nil
        }
      end

    if tools == [],
      do: {:text, [], true, nil},
      else: {:tool, tools, is_list(output) and :text in output, nil}
  end

  def output_config(_), do: raise(ArgumentError, "unsupported output mode or output type")

  defp typed_object(agent, output) do
    schema = ExAgent.OutputSchema.json_schema(output)
    object = %{json_schema: schema, module: if(is_atom(output), do: output)}

    aliases =
      if agent.output_repair == :lenient, do: Adapter.field_aliases!(output, schema), else: %{}

    if aliases == %{}, do: object, else: Map.put(object, :aliases, aliases)
  end

  def policy(
        %{output_repair: :none, output_schema_format: :json_schema, output_strict: false},
        _object
      ),
      do: nil

  def policy(agent, object) do
    policy = %{"version" => 1}
    policy = if agent.output_strict, do: Map.put(policy, "strict", true), else: policy

    policy =
      if agent.output_repair == :lenient do
        policy =
          Map.merge(policy, %{
            "repair" => "lenient",
            "repair_version" => OutputRepair.repair_version()
          })

        case object_aliases(object) do
          aliases when map_size(aliases) == 0 ->
            policy

          aliases ->
            {:ok, digest} = Record.digest(aliases)
            Map.put(policy, "aliases", digest)
        end
      else
        policy
      end

    if agent.output_schema_format == :compact,
      do:
        Map.merge(policy, %{
          "schema_format" => "compact",
          "render_version" => Compact.render_version()
        }),
      else: policy
  end

  defp object_aliases(%{branches: branches}) do
    for %{name: name, aliases: aliases} <- branches, into: %{}, do: {name, aliases}
  end

  defp object_aliases(%{aliases: aliases}), do: aliases
  defp object_aliases(_), do: %{}

  def tool_aliases(%ExAgent{output_repair: :lenient, output_mode: :tool, output: output}, tools) do
    schemas = Map.new(tools, &{&1.name, &1.parameters_json_schema})

    for %{name: name, module: module} <- ExAgent.Output.branches!(output),
        aliases = Adapter.field_aliases!(module, Map.fetch!(schemas, name)),
        map_size(aliases) > 0,
        into: %{},
        do: {name, aliases}
  end

  def tool_aliases(_, _), do: %{}

  # The output tools whose accepted value goes through an output function.
  def output_functions(%ExAgent{output: output, output_mode: :tool}) when output != :text,
    do: ExAgent.Output.functions!(output)

  def output_functions(_), do: []

  def json_output_tools(%ExAgent{output_mode: :tool, output: output}) do
    for branch <- ExAgent.Output.branches!(output), is_map(branch.module), do: branch.name
  end

  def json_output_tools(_), do: []

  def output_tool_modules(%ExAgent{output_mode: :tool, output_strict: true, output: output}) do
    for branch <- ExAgent.Output.branches!(output),
        is_atom(branch.module),
        into: %{},
        do: {branch.name, branch.module}
  end

  def output_tool_modules(_), do: %{}

  # A Frame10/11 map result must be backed by an output-tool resolution.
  # Check the definition before opening a workflow or preparing a loaded child.
  def structural_mode(%ExAgent{output_mode: :prompted, output: branches}, frame)
      when is_list(branches) do
    maps =
      if Enum.any?(ExAgent.Output.branches!(branches), &is_map(&1.module)),
        do: DurableCapabilities.check(:prompted_map, frame),
        else: :ok

    with :ok <- DurableCapabilities.check(:prompted_union, frame), do: maps
  end

  def structural_mode(%ExAgent{output_mode: :prompted, output: schema}, frame)
      when is_non_struct_map(schema),
      do: DurableCapabilities.check(:prompted_map, frame)

  def structural_mode(_, _), do: :ok

  # The typed modes prepare the same JSV validator from the advertised schema,
  # so `:tool`, `:native` and `:prompted` apply one pre-check before the Ecto
  # changeset.
  def prepare_request_output(%Run{params: %{output_object: %{branches: branches}}} = state) do
    Enum.reduce_while(branches, {:ok, %{}}, fn branch, {:ok, validators} ->
      cached = get_in(state.prepared_output || %{}, [branch.name, :validator])

      case prepared_validator(cached, branch.json_schema) do
        {:ok, validator} ->
          {:cont, {:ok, Map.put(validators, branch.name, Map.put(branch, :validator, validator))}}

        {:error, _} = error ->
          {:halt, error}
      end
    end)
    |> case do
      {:ok, validators} -> {:ok, %{state | prepared_output: validators}}
      error -> error
    end
  end

  def prepare_request_output(%Run{params: %{output_mode: mode}} = state)
      when mode in [:native, :prompted] do
    case state.params do
      %{output_object: %{json_schema: schema}, output_tools: []} when is_map(schema) ->
        prepare_output_validator(state, schema)

      _ ->
        {:error, :invalid_output_configuration}
    end
  end

  def prepare_request_output(%Run{params: %{output_mode: :tool, output_tools: []}}),
    do: {:error, :invalid_output_configuration}

  def prepare_request_output(%Run{params: %{output_mode: :tool}} = state) do
    Enum.reduce_while(state.params.output_tools, {:ok, %{}}, fn tool, {:ok, prepared} ->
      cached = Map.get(state.prepared_output || %{}, tool.name, tool)

      case Tool.prepare(%{cached | parameters_json_schema: tool.parameters_json_schema}) do
        {:ok, validator} ->
          {:cont, {:ok, Map.put(prepared, tool.name, validator)}}

        {:error, {:invalid_tool_schema, _, errors}} ->
          {:halt, {:error, {:invalid_output_schema, errors}}}
      end
    end)
    |> case do
      {:ok, validators} -> {:ok, %{state | prepared_output: validators}}
      error -> error
    end
  end

  def prepare_request_output(state), do: {:ok, %{state | prepared_output: nil}}

  defp prepare_output_validator(state, schema) do
    with {:ok, prepared} <- prepared_validator(state.prepared_output, schema),
         do: {:ok, %{state | prepared_output: prepared}}
  end

  defp prepared_validator(cached, schema) do
    validator = cached || Tool.new(name: @output_tool_name)

    case Tool.prepare(%{validator | parameters_json_schema: schema}) do
      {:ok, prepared} -> {:ok, prepared}
      {:error, {:invalid_tool_schema, _, errors}} -> {:error, {:invalid_output_schema, errors}}
    end
  end

  def actionable_hint(%Run{params: %{output_tools: [_ | _] = tools}}),
    do: "Please call #{Enum.map_join(tools, " or ", & &1.name)} to return your answer."

  def actionable_hint(%Run{}), do: "Please respond."

  def finalize_native(text, finish_reason, state),
    do: finalize_object(text, text, finish_reason, state)

  def finalize_prompted(raw_text, finish_reason, state) do
    text = String.trim(raw_text)

    strict_text =
      case Regex.run(~r/\A```(?:json)?[ \t]*\r?\n(.*)\r?\n[ \t]*```\z/si, text) do
        [_, inner] -> inner
        nil -> text
      end

    finalize_object(strict_text, raw_text, finish_reason, state)
  end

  defp finalize_object(strict_text, raw_text, finish_reason, state) do
    mode = state.params.output_mode
    invalid = object_retry(mode, state.agent, state.params.output_object)
    decoded = Tool.JSON.decode_unique(strict_text)
    select = &select_object(&1, state)
    selection = decoded_selection(decoded, select, state.params.output_object)
    strict = validate_object(selection, invalid)
    lenient? = state.agent.output_repair == :lenient and finish_reason == :stop
    state = %{state | output_name: selected_name(selection)}

    case {strict, lenient? and alias_present?(selection)} do
      {{:ok, data}, false} ->
        accept_output(data, {mode, nil}, state)

      _ ->
        with true <- lenient?,
             source = repair_source(decoded, raw_text),
             {:ok, repaired, branch, %{kinds: [_ | _]} = receipt} <-
               OutputRepair.repair(source, select),
             {:ok, data} <- validate_object({:ok, repaired, branch}, invalid) do
          report_repair(state, mode, receipt)
          accept_output(data, {mode, receipt}, %{state | output_name: Map.get(branch, :name)})
        else
          _ ->
            case strict do
              {:ok, data} -> accept_output(data, {mode, nil}, state)
              {:error, reason} -> retry_or_fail(state, reason)
            end
        end
    end
  end

  defp decoded_selection({:ok, data}, select, _), do: select.(data)
  defp decoded_selection({:error, _}, _select, %{branches: _}), do: :error
  defp decoded_selection(error, _select, _), do: error

  defp selected_name({:ok, _, branch}), do: Map.get(branch, :name)
  defp selected_name(_), do: nil

  defp select_object(data, %{params: %{output_object: %{branches: _}}, prepared_output: prepared})
       when is_map(data) and map_size(data) == 1 do
    case Map.to_list(data) do
      [{name, value}] when is_map(value) and is_map_key(prepared, name) ->
        {:ok, value, Map.fetch!(prepared, name)}

      _ ->
        :error
    end
  end

  defp select_object(_, %{params: %{output_object: %{branches: _}}}), do: :error

  defp select_object(data, %{params: %{output_object: object}, prepared_output: validator})
       when is_map(data),
       do: {:ok, data, Map.put(object, :validator, validator)}

  defp select_object(_, _), do: :error

  defp alias_present?({:ok, data, %{aliases: aliases}}),
    do: OutputRepair.alias_present?(data, aliases)

  defp alias_present?(_), do: false

  defp validate_object({:ok, data, branch}, _invalid),
    do: validate_decoded(branch.validator, branch.module || branch.json_schema, data)

  defp validate_object({:error, [_ | _] = errors}, _invalid), do: {:error, errors}
  defp validate_object(_, invalid), do: {:error, invalid}

  defp repair_source({:error, %Jason.DecodeError{}}, raw_text), do: {:text, raw_text}
  defp repair_source(decoded, _), do: decoded

  defp object_retry(:native, _, _),
    do: "Return a JSON object matching the output schema, without fences or repair."

  defp object_retry(:prompted, _, %{branches: branches}) do
    names = Enum.map_join(branches, ", ", &Jason.encode!(&1.name))

    "Return one JSON object with exactly one of these outer keys: #{names}. Its value must match that branch's object schema."
  end

  defp object_retry(:prompted, %{output_schema_format: :compact}, _),
    do: @compact_prompted_retry

  defp object_retry(:prompted, _, _), do: @prompted_retry

  # The request-only instruction of `:prompted` output.
  def prompted_instructions(%Run{
        agent: %{output_schema_format: format},
        params: %{output_mode: :prompted, output_object: object}
      }) do
    prefix =
      cond do
        Map.has_key?(object, :branches) -> @union_prompted_instruction
        format == :compact -> @compact_prompted_instruction
        true -> @prompted_instruction
      end

    [%Part.System{content: prefix <> render_schema(object, format)}]
  end

  def prompted_instructions(%Run{}), do: []

  def render_schema(%{branches: branches}, :compact), do: Compact.render_union(branches)

  def render_schema(%{json_schema: schema}, :compact) do
    {text, []} = Compact.render(schema)
    text
  end

  def render_schema(%{json_schema: schema}, :json_schema) do
    {:ok, text} = Record.canonical(schema)
    text
  end

  def render_schema(nil, _), do: nil

  # Models receive `:prompted` output as a text request: its schema reaches
  # them only through the instruction.
  def model_params(%{output_mode: :prompted} = params),
    do: %{
      params
      | output_mode: :text,
        allow_text_output: true,
        output_object: nil,
        output_policy: nil
    }

  def model_params(%{output_mode: :native, output_policy: policy} = params) when is_map(policy),
    do: %{params | output_object: Map.delete(params.output_object, :aliases), output_policy: nil}

  def model_params(%{output_policy: policy} = params) when is_map(policy),
    do: %{params | output_policy: nil, output_tool_aliases: %{}}

  def model_params(params), do: params

  # The model returned the structured output: validate it, then finalize. A
  # `ToolReturn` is appended for the output call (plus stubs for any sibling
  # function calls) so the message history stays replayable on the next turn.
  def handle_output_call(
        %Part.ToolCall{tool_call_id: id} = call,
        siblings,
        %Run{} = state
      ) do
    branch =
      Enum.find(ExAgent.Output.branches!(state.agent.output), &(&1.name == call.tool_name))

    reference = ExAgent.Tool.Identity.call_ref(state.run_id, state.model_request_id, id)

    attributes =
      Observability.ids(state)
      |> Map.merge(Observability.tool_attributes(reference, branch, state.agent.name))
      |> Map.put("exagent.tool.kind", "output")

    validation =
      Observability.around(
        state.observability,
        :tool,
        attributes,
        state.trace_context,
        fn operation ->
          with {:ok, args} <- ToolExecution.decode_args(call) do
            Observability.content(operation, :tool_arguments, args)

            validate_tool_output(args, branch, state)
          end
        end
      )

    with {:ok, data, receipt} <- validation,
         {:ok, data} <- check_output(data, state),
         {:ok, data} <- output_function(branch, data, state),
         {:ok, state} <- guard_output(data, state),
         {:ok, checks} <- run_output_checks(state.agent.output_checks, data, state) do
      parts = [
        %Part.ToolReturn{tool_name: call.tool_name, content: "ok", tool_call_id: id}
        | Enum.map(siblings, &stub_return/1)
      ]

      case Writer.output_resolution(
             state.continuation,
             state,
             "succeeded",
             parts,
             data
           ) do
        :ok ->
          state = Run.append_returns(%{state | output_name: call.tool_name}, parts)
          Run.succeed(data, {:tool, receipt, checks}, state)

        {:error, reason} ->
          Run.fail(state, reason)
      end
    else
      {:error, errors} ->
        retry = %Part.Retry{
          content: ToolExecution.reason_msg(errors),
          tool_name: call.tool_name,
          tool_call_id: id
        }

        stubs = Enum.map(siblings, &stub_return/1)

        case ExAgent.Continuation.Writer.output_resolution(
               state.continuation,
               state,
               "retry",
               [retry | stubs],
               nil
             ) do
          :ok -> retry_or_fail(state, errors, retry, stubs)
          {:error, reason} -> Run.fail(state, reason)
        end

      {:fail, reason} ->
        reject(state, call, siblings, "a validator", {:output_validation_failed, reason})

      {:validator_rejected, reason} ->
        reject_validator(state, call, siblings, reason)

      {:reject, reason} ->
        reject(state, call, siblings, "the output function", reason)

      {:guard_failed, reason, state} ->
        reject(state, call, siblings, "a guardrail", reason)

      {:stop, reason} ->
        Run.fail(state, reason)
    end
  end

  defp validate_tool_output(args, branch, state) do
    validator = Map.fetch!(state.prepared_output, branch.name)
    aliases = Map.get(state.params.output_tool_aliases, branch.name, %{})

    strict =
      with {:ok, data} <- validate_decoded(validator, branch.module, args), do: {:ok, data, nil}

    if state.agent.output_repair == :lenient and
         (match?({:error, _}, strict) or OutputRepair.alias_present?(args, aliases)) do
      with {:ok, aligned, %{kinds: [_ | _]} = receipt} <-
             OutputRepair.align_decoded(args, validator.parameters_json_schema, aliases),
           {:ok, data} <- validate_decoded(validator, branch.module, aligned) do
        report_repair(state, :tool, receipt)
        {:ok, data, receipt}
      else
        _ -> strict
      end
    else
      strict
    end
  end

  defp report_repair(state, mode, receipt) do
    ExAgent.Telemetry.execute([:output, :repaired], %{count: 1}, %{
      agent: state.agent.name,
      run_id: state.run_id,
      root_run_id: state.root_run_id,
      attempt_id: state.attempt_id,
      mode: mode,
      kinds: receipt.kinds,
      repair_version: receipt.repair_version
    })
  end

  defp validate_decoded(validator, module_or_schema, args) do
    with {:ok, ^args} <- Tool.validate_args(validator, args),
         do: cast_validated(module_or_schema, args)
  end

  # JSV has already validated the advertised schema in every mode.
  defp cast_validated(schema, data) when is_non_struct_map(schema), do: Tool.JSON.normalize(data)
  defp cast_validated(module, data), do: ExAgent.OutputSchema.validate(module, data)

  defp reject_validator(
         %Run{continuation_version: 11, parent_run_id: root, root_run_id: root} = state,
         call,
         siblings,
         reason
       ) do
    failure = {:output_validation_failed, reason}

    if pure_validators?(state.agent) do
      parts = rejection_returns(call, siblings, OutputResolution.veto_notice())

      case Writer.reject_output(state, call, parts, reason) do
        :ok -> Run.fail(state, failure, parts)
        {:error, reason} -> Run.fail(state, reason)
      end
    else
      {:error, %RunError{} = error} = reject(state, call, siblings, "a validator", failure)
      {:error, %{error | hint: :flow_output_veto_requires_pure_validators}}
    end
  end

  defp reject_validator(state, call, siblings, reason),
    do: reject(state, call, siblings, "a validator", {:output_validation_failed, reason})

  def pure_validators?(%{output_validators: [_ | _] = validators}),
    do: Enum.all?(validators, &match?({:pure, _fun}, &1))

  def pure_validators?(_), do: false

  # Resolve the output call (and its siblings) as rejected rather than leaving
  # fail/2 to describe it as never executed.
  defp reject(state, %Part.ToolCall{} = call, siblings, by, reason) do
    state =
      if state.continuation_version in [10, 11],
        do: state,
        else:
          Run.append_returns(
            state,
            rejection_returns(call, siblings, "Output rejected by #{by}.")
          )

    Run.fail_guardrail(state, reason, state.output_guardrail_verdict)
  end

  defp rejection_returns(call, siblings, message) do
    [
      %Part.ToolReturn{
        tool_name: call.tool_name,
        content: message,
        tool_call_id: call.tool_call_id,
        status: :failed
      }
      | Enum.map(siblings, &stub_return/1)
    ]
  end

  # An output function runs once, on the output the validators accepted. Its
  # value must be exact JSON when a continuation persists it. Returns
  # `{:ok, value}`, `{:error, retry_message}` for the retry path, `{:reject,
  # reason}` or `{:stop, reason}`.
  defp output_function(%{function: nil}, output, _state), do: {:ok, output}

  defp output_function(%{function: fun, name: name}, output, state) do
    case ExAgent.Testing.output_function(state.execution_scope.fixture, name, fun) do
      {:ok, callback} -> apply_output_function(callback, name, output, state)
      {:error, reason} -> {:stop, reason}
    end
  end

  defp apply_output_function(fun, name, output, state) do
    result =
      case call_output_function(fun, output, Run.build_context(state)) do
        {:ok, value} ->
          if is_nil(state.continuation) or Tool.JSON.normalize(value) === {:ok, value},
            do: {:ok, value},
            else: {:reject, {:output_not_persistable, name}}

        {:retry, message} when is_binary(message) ->
          {:error, message}

        {__MODULE__, :raised_retry, message} ->
          {:error, message}

        {:error, reason} ->
          {:reject, {:output_function_failed, name, reason}}

        {__MODULE__, :raised, message} ->
          {:reject, {:output_function_failed, name, {:raised, message}}}

        other ->
          {:reject, {:output_function_failed, name, {:invalid_result, inspect(other, limit: 5)}}}
      end

    case state.execution_scope && ExecutionScope.check(state.execution_scope) do
      {:error, reason} -> {:stop, reason}
      _ -> result
    end
  end

  defp call_output_function(fun, output, ctx) do
    fun.(output, ctx)
  rescue
    error in ExAgent.ModelRetry -> {__MODULE__, :raised_retry, error.message}
    error -> {__MODULE__, :raised, Exception.message(error)}
  catch
    :throw, :exagent_stream_cancelled -> throw(:exagent_stream_cancelled)
    kind, reason -> {__MODULE__, :raised, "#{kind}: " <> inspect(reason, limit: 10)}
  end

  defp stub_return(%Part.ToolCall{tool_name: name, tool_call_id: id}),
    do: %Part.ToolReturn{
      tool_name: name,
      content: "Tool not executed - a final result was already processed.",
      tool_call_id: id,
      status: :not_executed
    }

  def finalize_text(text, %Run{} = state), do: accept_output(text, {:text, nil}, state)

  # Durable compositions (frame 10/11) rebuild a text or native result from the
  # response and persist no output resolution for it, so a retry or replaced
  # output could not be recorded; only the output tool path supports validators.
  defp accept_output(
         _output,
         _mode,
         %Run{agent: %{output_validators: [_ | _]}, continuation_version: v} = state
       )
       when v in [10, 11],
       do: Run.fail(state, {:unsupported, :output_validators_without_output_tool})

  defp accept_output(output, {mode, repair}, state) do
    with {:ok, output} <- check_output(output, state),
         {:ok, state} <- guard_output(output, state),
         {:ok, checks} <- run_output_checks(state.agent.output_checks, output, state) do
      Run.succeed(output, {mode, repair, checks}, state)
    else
      {:error, message} ->
        retry_or_fail(state, message)

      {:guard_failed, reason, state} ->
        Run.fail_guardrail(state, reason, state.output_guardrail_verdict)

      {failure, reason} when failure in [:fail, :validator_rejected] ->
        Run.fail(state, {:output_validation_failed, reason})

      {:stop, reason} ->
        Run.fail(state, reason)
    end
  end

  defp guard_output(output, state) do
    with :ok <- retain_guarded_output(output, state) do
      decision = ExAgent.Run.Capabilities.check_guardrails(state, :output, output)

      state =
        if GuardrailEvidence.active?(state, :output) do
          verdict =
            GuardrailEvidence.certificate(
              state.continuation_guardrail_policy,
              :output,
              GuardrailEvidence.output_hash(output),
              decision
            )

          %{state | output_guardrail_verdict: verdict}
        else
          state
        end

      case decision do
        :ok -> {:ok, state}
        {:error, reason} -> {:guard_failed, reason, state}
      end
    else
      {:error, reason} -> {:guard_failed, reason, state}
    end
  end

  defp retain_guarded_output(output, state) do
    if GuardrailEvidence.active?(state, :output),
      do: ExAgent.Retention.check(output, state.max_payload_bytes, :output),
      else: :ok
  end

  # Host output validators: `{:ok, output}`, `{:error, retry_message}` (the
  # shape schema errors use), `{:fail, reason}` or an explicit validator rejection.
  # The run's deadline, limits and cancellation still take precedence.
  defp check_output(output, %Run{agent: %{output_validators: []}}), do: {:ok, output}

  defp check_output(output, %Run{agent: %{output_validators: validators}} = state)
       when is_list(validators) do
    ctx = Run.build_context(state)

    result =
      Enum.reduce_while(validators, {:ok, output}, fn validator, {:ok, output} ->
        case run_output_validator(validator, output, ctx) do
          :ok -> {:cont, {:ok, output}}
          {:ok, replaced} -> {:cont, {:ok, replaced}}
          {:retry, message} when is_binary(message) -> {:halt, {:error, message}}
          {__MODULE__, :raised_retry, message} -> {:halt, {:error, message}}
          {__MODULE__, :raised, reason} -> {:halt, {:fail, reason}}
          # A returned ModelRetry was an undocumented synonym of `{:retry, message}`.
          {:error, %ExAgent.ModelRetry{}} = other -> {:halt, invalid_validator_result(other)}
          {:error, reason} -> {:halt, {:validator_rejected, reason}}
          other -> {:halt, invalid_validator_result(other)}
        end
      end)

    case state.execution_scope && ExecutionScope.check(state.execution_scope) do
      {:error, reason} -> {:stop, reason}
      _ -> result
    end
  end

  defp check_output(output, _state), do: {:ok, output}

  defp invalid_validator_result(other),
    do: {:fail, {:invalid_validator_result, inspect(other, limit: 5)}}

  defp run_output_validator(validator, output, ctx) do
    case validator do
      {:pure, fun} -> fun.(output)
      fun -> fun.(output, ctx)
    end
  rescue
    error in ExAgent.ModelRetry -> {__MODULE__, :raised_retry, error.message}
    error -> {__MODULE__, :raised, {:validator_raised, Exception.message(error)}}
  catch
    :throw, :exagent_stream_cancelled ->
      throw(:exagent_stream_cancelled)

    kind, reason ->
      {__MODULE__, :raised, {:validator_raised, "#{kind}: " <> inspect(reason, limit: 10)}}
  end

  defp run_output_checks([], _output, _state), do: {:ok, nil}

  defp run_output_checks(checks, output, state) do
    ctx = Run.build_context(state)
    verdicts = Map.new(checks, fn {name, fun} -> {name, run_output_check(fun, output, ctx)} end)

    case ExecutionScope.check(state.execution_scope) do
      :ok -> {:ok, verdicts}
      {:error, reason} -> {:stop, reason}
    end
  end

  defp run_output_check(check, output, ctx) do
    result =
      case check do
        {:pure, fun} -> fun.(output)
        fun -> fun.(output, ctx)
      end

    case result do
      :ok -> %{status: :passed, message: nil}
      {:fail, msg} when is_binary(msg) -> check_verdict(:failed, msg)
      _ -> check_verdict(:error, "expected :ok or {:fail, message}")
    end
  rescue
    error -> check_verdict(:error, Exception.message(error))
  catch
    :throw, :exagent_stream_cancelled -> throw(:exagent_stream_cancelled)
    kind, reason -> check_verdict(:error, "#{kind}: " <> inspect(reason, limit: 10))
  end

  defp check_verdict(status, message) do
    prefix = binary_part(message, 0, min(byte_size(message), 512))

    bounded =
      case :unicode.characters_to_binary(prefix) do
        {:incomplete, valid, _} -> valid
        {:error, _, _} -> String.replace_invalid(prefix, "?")
        valid -> valid
      end

    %{status: status, message: ExAgent.Retention.detach_binary(bounded)}
  end

  def retry_or_fail(%Run{} = state, error) do
    retry_or_fail(state, error, %Part.Retry{content: ToolExecution.reason_msg(error)}, [])
  end

  def retry_or_fail(
        %Run{output_retries_used: used, agent: %{output_retries: max}} = state,
        error,
        retry,
        extra_parts
      )
      when used >= max do
    state = Run.append_returns(state, [retry | extra_parts])
    {:error, failure} = Run.fail(state, {:output_retries_exhausted, error})

    {:error,
     %{
       failure
       | output_failure: %{
           schema: failure_schema(state.agent, retry.tool_name || state.output_name),
           attempts: used + 1,
           paths: validation_paths(error)
         }
     }}
  end

  def retry_or_fail(%Run{} = state, _error, %Part.Retry{} = retry, extra_parts) do
    state = %{state | output_retries_used: state.output_retries_used + 1}

    state = Run.append_returns(state, [retry | extra_parts])

    case if(state.continuation_version in [10, 11],
           do: ExAgent.Continuation.Writer.consume10(state.continuation, state, "output_consume"),
           else: :ok
         ) do
      :ok ->
        Run.finish_step(state, :retry)
        {:next_step, state}

      {:error, reason} ->
        Run.fail(state, reason)
    end
  end

  defp failure_schema(%{output_mode: :prompted, output: branches}, nil) when is_list(branches) do
    "prompted output branches " <>
      Enum.map_join(ExAgent.Output.branches!(branches), ", ", & &1.name)
  end

  defp failure_schema(%{output: output}, name) do
    branches = ExAgent.Output.branches!(output)
    branch = Enum.find(branches, &(&1.name == name))

    only =
      case branches do
        [single] -> single
        _ -> nil
      end

    case branch || only do
      %{module: module} when is_atom(module) -> inspect(module)
      %{name: label} -> "JSON Schema " <> inspect(label)
      nil when branches == [] -> "text output"
      nil -> "the configured output schemas"
    end
  end

  defp validation_paths(errors) when is_list(errors) do
    errors
    |> Stream.take(32)
    |> Stream.flat_map(fn
      %{path: path} when is_binary(path) -> [path]
      %{path: path} when is_list(path) -> ["/" <> Enum.map_join(path, "/", &pointer_segment/1)]
      %{field: field} when is_atom(field) -> ["/" <> pointer_segment(field)]
      _ -> []
    end)
    |> Stream.map(fn path ->
      if byte_size(path) <= 160,
        do: path,
        else: String.replace_invalid(binary_part(path, 0, 160)) <> "…"
    end)
    |> Stream.uniq()
    |> Enum.take(5)
  end

  defp validation_paths(_), do: []

  defp pointer_segment(value) do
    value |> to_string() |> String.replace("~", "~0") |> String.replace("/", "~1")
  end
end
