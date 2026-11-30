defmodule ExAgent.Run.Config do
  @moduledoc false
  # Static configuration boundary of agent definitions and run options. Each
  # check runs before any IO and fails with ArgumentError in the format of
  # ExAgent.Options. RunError is reserved for operational failures and for facts
  # only known while running (model profile, tools selected by hooks).

  alias ExAgent.{
    Model,
    ModelProfile,
    ModelSettings,
    Options,
    OutputSchema,
    Permissions,
    Retention,
    Tool,
    UsageLimits
  }

  alias ExAgent.Message.Part
  alias ExAgent.Observability.OpenTelemetry
  alias ExAgent.Run.{Loop, StrictOutput, StrictTools}

  @definition "ExAgent.new"
  @retention "an integer from 1 to 67108864"
  @instructions "a string, a function of arity 1 or a list of them"
  @run_options ~w(deps message_history max_payload_bytes max_history_bytes model_settings
                  fixture stream_text tool_call_deltas child_events estimate_cost deadline
                  max_concurrent_requests max_concurrent_tools on_steering on_input usage_limits
                  on_progress observability trace_context permissions approve continuation)a
  @moduledoc validated_option_keys: @run_options
  @output_override_options ~w(output output_mode output_repair output_schema_format
                              output_strict output_stream output_checks)a
  @child_only_options [:max_depth]
  # Internal plumbing of Server, run_child/4 and streams, outside the
  # documented options.
  @internal_options ~w(on_event run_id runtime_namespace prepend_instructions parent_context
                       observability_operation job_notice on_handoff on_stream_progress on_test_request)a
  # The run/3 options of a durable leaf: a Composition or Flow step and a
  # delegated child loaded from a catalog. The workflow or the parent owns the
  # continuation, the input history, streaming and tracing.
  @leaf_options @run_options --
                  ~w(message_history stream_text tool_call_deltas child_events observability
                     trace_context continuation fixture on_steering on_input usage_limits)a

  def output_override_options, do: @output_override_options

  def child_only_options, do: @child_only_options

  def output_override?(opts), do: Enum.any?(@output_override_options, &Keyword.has_key?(opts, &1))

  @spec output_override!(ExAgent.t(), keyword(), String.t()) :: {ExAgent.t(), keyword()}
  def output_override!(agent, opts, label) do
    unless Keyword.keyword?(opts),
      do: raise(ArgumentError, "#{label} options must be a keyword list")

    case Keyword.split(opts, @output_override_options) do
      {[], rest} ->
        {definition!(agent), rest}

      {override, rest} ->
        Options.validate!(override, label, @output_override_options)

        if Keyword.has_key?(rest, :continuation) do
          Options.invalid!(label, :continuation, "no output overrides with :continuation")
        end

        {override_definition!(agent, override, label), rest}
    end
  end

  defp override_definition!(agent, override, label) do
    unless is_struct(agent, ExAgent), do: definition!(agent)

    base =
      if Keyword.has_key?(override, :output),
        do: Map.merge(agent, Map.take(%ExAgent{}, @output_override_options)),
        else: agent

    effective = base |> struct!(override) |> definition!()
    ExAgent.check_model_profile!(effective)

    case ModelProfile.check_request(
           Model.profile(effective.model),
           [],
           Loop.parameters(effective, [])
         ) do
      :ok -> effective
      {:error, reason} -> raise ArgumentError, "model cannot use this output: #{inspect(reason)}"
    end
  rescue
    error in ArgumentError ->
      reraise ArgumentError, "#{label}: #{Exception.message(error)}", __STACKTRACE__
  end

  @doc false
  # Checks a whole definition. new/1 runs it after building the struct; the run
  # boundary runs it again because map updates can bypass new/1.
  def definition!(%ExAgent{} = agent) do
    check!(is_struct(agent.model), :model, "a model struct or a resolvable model spec")
    check!(instructions?(agent.instructions), :instructions, @instructions)
    check!(tools?(agent.tools), :tools, "a list of %ExAgent.Tool{} structs")
    Enum.each(agent.tools, &Tool.validate_execution!/1)
    names = output_names!(agent)
    ExAgent.Handoff.catalog!(agent.handoffs, names ++ Enum.map(agent.tools, & &1.name))
    strict_tools!(agent)

    check!(
      Enum.all?(agent.tools, fn tool ->
        !ExAgent.Output.reserved?(tool.name) and tool.name not in names
      end),
      :tools,
      "tool names distinct from output tools and outside the reserved final_result prefix"
    )

    agent = %{agent | model_settings: settings!(agent.model_settings)}
    check!(integer?(agent.output_retries, 0), :output_retries, "a non-negative integer")
    check!(integer?(agent.tool_timeout, 1), :tool_timeout, "a positive integer")
    tool_concurrency!(agent)
    check!(integer?(agent.max_steps, 1), :max_steps, "a positive integer")
    check!(agent.on_max_steps in [:error, :final], :on_max_steps, ":error or :final")
    check!(Retention.limit?(agent.max_payload_bytes), :max_payload_bytes, @retention)
    check!(Retention.limit?(agent.max_history_bytes), :max_history_bytes, @retention)
    usage_limits!(agent.usage_limits, @definition)
    UsageLimits.Budget.validate!(agent.spend_budget, @definition)

    check!(
      is_nil(agent.rate_limiter) or ExAgent.RateLimiter.server?(agent.rate_limiter),
      :rate_limiter,
      "nil, a local registered atom or via name, or a local limiter PID"
    )

    capability_package!(agent)

    check!(
      is_nil(agent.context_overflow) or match?({_, _}, agent.context_overflow),
      :context_overflow,
      "nil or a {compactor, options} tuple"
    )

    if agent.context_overflow do
      {module, opts} = agent.context_overflow
      ExAgent.Compaction.capability(module, opts)
    end

    check!(
      is_list(agent.output_validators) and
        Enum.all?(agent.output_validators, &output_validator?/1),
      :output_validators,
      "a list of two-argument functions or {:pure, one-argument function} tuples"
    )

    check!(is_nil(agent.name) or is_binary(agent.name), :name, "nil or a string")
    check!(observability?(agent.observability), :observability, observability())
    agent
  end

  def definition!(_other),
    do: raise(ArgumentError, "expected an %ExAgent{} agent definition built with ExAgent.new/1")

  defp output_validator?({:pure, fun}), do: is_function(fun, 1)
  defp output_validator?(fun), do: is_function(fun, 2)

  defp output_check?({name, fun}) when is_atom(name) and not is_nil(name),
    do: output_validator?(fun)

  defp output_check?(_), do: false

  defp output_checks!(checks) do
    check!(
      is_list(checks) and not List.improper?(checks) and Enum.all?(checks, &output_check?/1) and
        length(Enum.uniq_by(checks, &elem(&1, 0))) == length(checks),
      :output_checks,
      "a list of distinct atom names paired with two-argument or {:pure, one-argument} functions"
    )
  end

  def nested_output_policies!(agent) do
    delegates =
      for %{delegation: %{delegate: %ExAgent{} = child}} <- agent.tools, do: child

    Enum.each(delegates ++ Enum.map(agent.handoffs, & &1.agent), fn child ->
      output_checks!(child.output_checks)

      if child.output_repair == :lenient or not is_nil(child.output_stream) do
        branches = ExAgent.Output.branches!(child.output)
        validate_output_aliases!(child, branches)
        OutputSchema.Streaming.validate!(child.output_stream, branches)
      end

      strict_output!(child)
      strict_tools!(child)
      nested_output_policies!(child)
    end)
  end

  @doc false
  def leaf_definition!(agent) do
    tool_concurrency!(agent)
    UsageLimits.Budget.validate!(agent.spend_budget, @definition)
    settings!(agent.model_settings)
    output_names!(agent)
    strict_tools!(agent)
    capability_package!(agent)
  end

  defp tool_concurrency!(agent) do
    limit = agent.max_concurrent_tools

    check!(
      is_nil(limit) or integer?(limit, 1),
      :max_concurrent_tools,
      "a positive integer or nil"
    )
  end

  defp output_names!(agent) do
    output_options!(agent)
    output_checks!(agent.output_checks)
    output!(agent.output, agent.output_mode)
    branches = ExAgent.Output.branches!(agent.output)
    prompted_branches!(agent, branches)
    validate_output_aliases!(agent, branches)
    OutputSchema.Streaming.validate!(agent.output_stream, branches)

    names =
      Enum.map(branches, fn branch ->
        if is_map(branch.module),
          do: OutputSchema.Adapter.validate_json_definition!(branch.module)

        case agent.output_schema_format do
          :compact ->
            compact_output!(branch.module)

          :json_schema when is_atom(branch.module) ->
            OutputSchema.Adapter.validate_field_descriptions!(branch.module)

          :json_schema ->
            :ok
        end

        branch.name
      end)

    strict_output!(agent)
    names
  end

  defp prompted_branches!(%{output_mode: :prompted, output: output}, branches)
       when is_list(output) do
    check!(
      length(branches) >= 2 and :text not in output and Enum.all?(branches, &is_nil(&1.function)),
      :output,
      "at least two structured :prompted branches, without :text or output functions"
    )
  end

  defp prompted_branches!(_, _), do: :ok

  defp validate_output_aliases!(%{output_repair: :lenient}, branches) do
    Enum.each(branches, &OutputSchema.Adapter.validate_field_aliases!(&1.module))
  end

  defp validate_output_aliases!(_, _), do: :ok

  defp output_options!(agent) do
    check!(
      agent.output_repair in [:none, :lenient],
      :output_repair,
      ":none or :lenient"
    )

    check!(
      agent.output_repair == :none or
        (agent.output_mode in [:native, :prompted, :tool] and agent.output not in [:text, [:text]]),
      :output_repair,
      "`:lenient` only with structured :native, :prompted or :tool output"
    )

    check!(
      agent.output_schema_format in [:json_schema, :compact],
      :output_schema_format,
      ":json_schema or :compact"
    )

    check!(
      agent.output_schema_format == :json_schema or
        (agent.output_mode == :prompted and agent.output != :text),
      :output_schema_format,
      "`:compact` only with structured :prompted output"
    )
  end

  defp strict_output!(%{output_strict: false}), do: :ok

  defp strict_output!(%{output_strict: true} = agent) do
    case StrictOutput.projection(agent.model, Loop.parameters(agent, [])) do
      {:ok, _} ->
        :ok

      {:error, {:unsupported, :strict_output}} ->
        Options.invalid!(
          @definition,
          :output_strict,
          "structured :native or :tool output supported by every model, with no :text branch"
        )

      {:error, reason} ->
        Options.invalid!(@definition, :output_strict, "a representable schema (#{reason})")
    end
  end

  defp strict_output!(_), do: Options.invalid!(@definition, :output_strict, "a boolean")

  defp strict_tools!(agent) do
    case Map.get(agent, :strict_tools, false) do
      false -> :ok
      true -> validate_strict_tools!(agent)
      _ -> Options.invalid!(@definition, :strict_tools, "a boolean")
    end
  end

  defp validate_strict_tools!(agent) do
    case StrictTools.projection(agent.model, Loop.declared_tools(agent)) do
      {:ok, _} ->
        :ok

      {:error, {:unsupported, :strict_tools}} ->
        Options.invalid!(
          @definition,
          :strict_tools,
          "function tool constraints supported by every model"
        )

      {:error, {name, path, reason}} ->
        raise ArgumentError, "#{name} #{path}: #{reason}"
    end
  end

  defp compact_output!(output) do
    case output |> OutputSchema.json_schema() |> OutputSchema.Compact.render() do
      {_, []} ->
        :ok

      {_, paths} ->
        Options.invalid!(
          @definition,
          :output_schema_format,
          "a schema representable as :compact (unsupported at #{Enum.join(paths, ", ")})"
        )
    end
  end

  @doc false
  # The capability guard of a definition: loaded capabilities without 2.x hooks
  # and an inventory that holds every capability tool. Composition and Flow
  # steps and durable delegates apply it too, because their agents reach the
  # loop without passing through run/3.
  def capability_package!(%ExAgent{} = agent) do
    check!(tools?(agent.tools), :tools, "a list of %ExAgent.Tool{} structs")
    capabilities!(agent.capabilities)
    ExAgent.Run.Capabilities.check_inventory!(agent.tools, agent.capabilities)
    agent
  end

  @doc false
  # A list of loaded capability modules or structs, none exporting a 2.x hook.
  def capabilities!(capabilities) do
    check!(
      is_list(capabilities) and Enum.all?(capabilities, &capability?/1),
      :capabilities,
      "a list of loaded capability modules or capability structs"
    )

    ExAgent.Run.Capabilities.check_legacy!(capabilities)
  end

  @doc false
  # Strings become the System parts of the conversation's first request; a
  # function stays as is and is evaluated once per run attempt.
  def instructions(nil), do: []
  def instructions(text) when is_binary(text), do: [%Part.System{content: text}]
  def instructions(fun) when is_function(fun, 1), do: [fun]

  def instructions(list) when is_list(list) do
    check!(
      Enum.all?(list, &(is_binary(&1) or is_function(&1, 1))),
      :instructions,
      @instructions
    )

    Enum.map(list, fn
      text when is_binary(text) -> %Part.System{content: text}
      fun -> fun
    end)
  end

  def instructions(_other), do: Options.invalid!(@definition, :instructions, @instructions)

  @doc false
  # The fixed System parts of a definition, which enter the history. Composition
  # steps reach a run without definition!/1, so a replaced field still raises
  # ArgumentError here.
  def static_instructions(instructions) do
    check!(instructions?(instructions), :instructions, @instructions)
    Enum.filter(instructions, &is_struct(&1, Part.System))
  end

  @doc false
  # Model settings as given to new/1 or to a run: a keyword list, a map or a
  # settings struct with the fields of ExAgent.ModelSettings.
  def settings!(settings), do: ModelSettings.new(settings)

  @doc false
  # The shared documented run options.
  def run_options!(opts, label \\ "run", required \\ []),
    do: validate_run!(opts, label, required, @run_options)

  @doc false
  def child_run_options!(opts, label \\ "run"),
    do: validate_run!(opts, label, [], @run_options ++ @child_only_options)

  @doc false
  # Also accepts the plumbing of Server, run_child/4 and streams, which public
  # callers cannot pass (a parent context would bypass run_child/4's guard).
  def internal_run_options!(opts, label \\ "run", required \\ []) do
    keys = @run_options ++ @internal_options

    keys =
      if Keyword.keyword?(opts) and opts[:parent_context],
        do: keys ++ @child_only_options,
        else: keys

    validate_run!(opts, label, required, keys, :native)
  end

  @doc false
  def leaf_options, do: @leaf_options

  @doc false
  # Whether `opts` are valid leaf options under the rules of run/3. Workflow admission and delegation loaders share this predicate.
  def leaf_options?(opts) do
    validate_run!(opts, "step", [], @leaf_options)
    true
  rescue
    ArgumentError -> false
  end

  defp validate_run!(opts, label, required, keys, history_mode \\ :portable) do
    run = Options.validate!(opts, label, keys, required)
    # Public callers supply portable history. Runtime-owned conversations also
    # carry native counters, which can exceed a JSON decoder's integer limit.
    ExAgent.Message.validate_history_option!(Keyword.get(run, :message_history, []), history_mode)

    for key <- [:max_payload_bytes, :max_history_bytes],
        Keyword.has_key?(run, key),
        do: Options.check!(Retention.limit?(run[key]), label, key, @retention)

    if Keyword.has_key?(run, :model_settings), do: settings!(run[:model_settings])

    optional!(run, label, :fixture, &ExAgent.Fixture.valid?/1, "an open ExAgent.Fixture")
    optional!(run, label, :stream_text, &is_boolean/1, "a boolean")
    optional!(run, label, :tool_call_deltas, &is_boolean/1, "a boolean")
    optional!(run, label, :child_events, &(&1 in [:none, :all]), ":none or :all")
    estimate = &(is_function(&1, 1) or is_function(&1, 2))
    optional!(run, label, :estimate_cost, estimate, "a function of arity 1 or 2")
    usage_limits!(run[:usage_limits], label)
    optional!(run, label, :deadline, &is_integer/1, "absolute monotonic milliseconds")
    optional!(run, label, :max_concurrent_requests, &integer?(&1, 1), "a positive integer")

    Options.check!(
      integer?(Keyword.get(run, :max_depth, 1), 1),
      label,
      :max_depth,
      "a positive integer"
    )

    optional!(run, label, :max_concurrent_tools, &integer?(&1, 1), "a positive integer")
    optional!(run, label, :on_progress, &is_function(&1, 1), "a function of arity 1")
    optional!(run, label, :on_stream_progress, &is_function(&1, 2), "a function of arity 2")
    optional!(run, label, :on_test_request, &is_function(&1, 2), "a function of arity 2")
    optional!(run, label, :on_handoff, &is_function(&1, 2), "a function of arity 2")
    optional!(run, label, :on_steering, &is_function(&1, 1), "a function of arity 1")
    optional!(run, label, :on_input, &is_function(&1, 1), "a function of arity 1")
    optional!(run, label, :permissions, &is_struct(&1, Permissions), "an ExAgent.Permissions")
    optional!(run, label, :approve, &is_function(&1, 1), "a function of arity 1")
    optional!(run, label, :observability, &observability?/1, observability())
    optional!(run, label, :continuation, &is_map/1, "a continuation configuration map")

    if :continuation in required and is_nil(run[:continuation]),
      do: Options.invalid!(label, :continuation, "a continuation configuration map")

    unless is_nil(run[:approve]) or is_nil(run[:continuation]) do
      Options.invalid!(
        label,
        :approve,
        "no callback with :continuation, which persists :ask decisions for ExAgent.Continuation.decide/4"
      )
    end

    unless is_nil(run[:on_input]) or is_nil(run[:continuation]) do
      Options.invalid!(label, :on_input, "a callback only on runs without :continuation")
    end

    opts
  end

  defp output!(nil, _mode),
    do: Options.invalid!(@definition, :output, ":text for plain text or an output schema")

  defp output!(_output, :tool), do: :ok

  defp output!(:text, mode) when mode in [:native, :prompted],
    do:
      Options.invalid!(
        @definition,
        :output_mode,
        ":tool for text output (#{inspect(mode)} needs a structured :output)"
      )

  defp output!(schema, mode) when mode in [:native, :prompted] and is_non_struct_map(schema),
    do: :ok

  defp output!(branches, :prompted) when is_list(branches), do: :ok

  defp output!(output, mode) when mode in [:native, :prompted],
    do: OutputSchema.Adapter.validate_module!(output)

  defp output!(_output, _mode),
    do: Options.invalid!(@definition, :output_mode, ":tool, :native or :prompted")

  defp usage_limits!(limits, label) do
    case UsageLimits.validate(limits) do
      :ok ->
        :ok

      {:error, {:invalid_usage_limit, field}} ->
        Options.invalid!(
          label,
          :usage_limits,
          "a valid #{inspect(field)} in ExAgent.UsageLimits"
        )

      {:error, _} ->
        Options.invalid!(label, :usage_limits, "nil or an ExAgent.UsageLimits struct")
    end
  end

  defp instructions?(list),
    do:
      is_list(list) and
        Enum.all?(
          list,
          &(match?(%Part.System{content: text} when is_binary(text), &1) or is_function(&1, 1))
        )

  defp tools?(tools), do: is_list(tools) and Enum.all?(tools, &is_struct(&1, Tool))

  defp capability?(module) when is_atom(module) and module not in [nil, true, false],
    do: Code.ensure_loaded?(module)

  defp capability?(capability), do: is_struct(capability)

  defp observability?(config), do: config in [nil, false] or is_struct(config, OpenTelemetry)
  defp observability, do: "nil, false or an ExAgent.Observability.OpenTelemetry configuration"

  defp integer?(value, minimum), do: is_integer(value) and value >= minimum

  defp optional!(opts, label, key, valid?, expectation) do
    case Keyword.get(opts, key) do
      nil -> :ok
      value -> Options.check!(valid?.(value), label, key, expectation)
    end
  end

  defp check!(valid?, key, expectation), do: Options.check!(valid?, @definition, key, expectation)
end
