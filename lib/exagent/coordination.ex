defmodule ExAgent.Coordination do
  @moduledoc """
  Orchestration patterns on top of `ExAgent.Session` and the core loop.

  These cover pydanticAI's complexity levels 2 and 3:

    * **Delegation** (level 2) — an agent calls another agent *as a tool*. The
      delegate runs its own model⇄tools loop and its output is returned to the
      parent; the shared execution scope accounts for the delegate's usage.
    * **Hand-off** (level 3) — application code (or a supervisor agent)
      transfers control between participants in a Session.

  These complement — but don't replace — the BEAM-native coordination model: in
  ExAgent, multiple agents are usually separate supervised processes that
  message each other, rather than one agent calling another as a tool. Delegation
  is provided for parity with the pydanticAI pattern and for cases where nesting
  a sub-agent inside a tool is genuinely the simplest design.

  `ExAgent.Coordination.Composition` executes and resumes trusted durable sequences.
  `ExAgent.Coordination.Flow` adds a versioned host router and bounded parallel
  fan-out/fan-in with ordered outcomes, fail-fast/collect and the same C7 approvals.
  Structural roots have no Model request; leaves use the original agent loop.
  """

  @type phase :: :open | :prepare | :mapping | :select | :execute | :merge | :checkpoint
  @type step_status :: :not_started | :running | :paused | :succeeded | :failed | :cancelled
  @type portable_error :: %{String.t() => term()}
  @type step_result :: %{
          id: String.t(),
          index: non_neg_integer(),
          run_id: String.t() | nil,
          status: step_status(),
          input: term(),
          output: term(),
          output_omitted: map() | nil,
          messages: [ExAgent.Message.t()]
        }
  @type result :: %{
          required(:status) => :succeeded | :paused | :failed | :cancelled,
          required(:steps) => [step_result()],
          required(:output) => term(),
          required(:run_id) => String.t() | nil,
          required(:root_run_id) => String.t() | nil,
          required(:usage) => ExAgent.Message.Usage.t(),
          required(:usage_status) => :complete | :partial,
          required(:request_count) => non_neg_integer(),
          required(:tool_calls) => non_neg_integer(),
          required(:cost_cents) => number() | nil,
          required(:cost_status) => :known | :unknown,
          required(:continuation) => map() | nil,
          required(:continuation_checkpoint) => term(),
          required(:attempt_id) => String.t() | nil,
          required(:error_step_id) => String.t() | nil,
          required(:error_phase) => phase() | nil,
          optional(:output_omitted) => map() | nil,
          optional(atom()) => term()
        }

  alias ExAgent.Tool

  @child_opts [:permissions, :approve, :estimate_cost, :deadline, :max_concurrent_requests]
  @delegation_opts [:name, :description, :max_retries, :prompt_arg, :continuation | @child_opts]

  @doc """
  Build an `ExAgent.Tool` that delegates a sub-task to another agent.

  When the parent agent's model calls this tool, `delegate` is run with the
  tool's `prompt` argument (a one-shot `ExAgent.run/3`) and its output is
  returned to the parent. Requests/tools are admitted against every ancestor's
  limits before execution and usage is reconciled in the shared ledger, including
  failed delegates. The returned tool value never adds that usage a second time.

  ## Arguments

    * `delegate` — an `ExAgent.t()`, or a builder `(ctx, args -> ExAgent.t())`
      so the delegate can be constructed lazily with the parent's context (e.g.
      to forward `deps` or pick a model per call).
    * `opts` — `:name` (default `"delegate"`), `:description`,
      `:max_retries` (default `1`), `:prompt_arg` (string, default `"prompt"`). Optional
      `:permissions`, `:approve`, `:deadline`, `:max_concurrent_requests` and
      `:estimate_cost` configure child restrictions/pricing; none override an
      ancestor's policy or limits. Use `:continuation` for the child's durable
      definition and bindings. Unknown or duplicate options and invalid values
      (including the child restrictions and the `:continuation` descriptor)
      raise `ArgumentError` at construction, as does a delegate whose
      capabilities fail the guard of `ExAgent.new/1`. Builders only choose the
      child definition; a builder that returns such an agent fails the call
      before the child runs, like any other invalid builder result.

  ## Example

  `chat_model` is an explicitly configured `ExAgent.Models.ReqLLM` instance with
  credentials and the qualified `:chat_tools_v1` profile (see the README recipe).

      delegate = ExAgent.new(model: chat_model, instructions: "You summarize.")
      parent =
        ExAgent.new(
          model: chat_model,
          tools: [ExAgent.Coordination.delegation_tool(delegate, name: "summarize")]
        )

  The parent model can then call `summarize(prompt: "...")` to hand a sub-task
  to the delegate and get its result back, with both runs' tokens counted
  together.
  """
  @spec delegation_tool(ExAgent.t() | (map(), map() -> ExAgent.t()), keyword()) :: Tool.t()
  def delegation_tool(delegate, opts \\ []) do
    label = "delegation_tool"
    ExAgent.Options.validate!(opts, label, @delegation_opts)
    delegate? = is_struct(delegate, ExAgent) or is_function(delegate, 2)

    unless delegate?,
      do: raise(ArgumentError, "delegation_tool expects an %ExAgent{} or a function of arity 2")

    # The guard of ExAgent.new/1, for a delegate updated after it was built.
    if is_struct(delegate, ExAgent), do: ExAgent.Run.Config.capability_package!(delegate)

    name = opts[:name] || "delegate"
    prompt_arg = opts[:prompt_arg] || "prompt"
    prompt_arg? = is_binary(prompt_arg) and prompt_arg != ""
    ExAgent.Options.check!(prompt_arg?, label, :prompt_arg, "a non-empty string")
    child_opts = Keyword.take(opts, @child_opts)
    ExAgent.Run.Config.run_options!(child_opts, label)

    descriptor =
      if opts[:continuation],
        do:
          ExAgent.Continuation.Delegation.new(
            delegate,
            prompt_arg,
            child_opts,
            opts[:continuation]
          )

    if descriptor &&
         not match?({:ok, _}, ExAgent.Continuation.Delegation.descriptor_data(descriptor)) do
      ExAgent.Options.invalid!(
        label,
        :continuation,
        "a map with :definition, :policy and :model_ref references and a :model_codec"
      )
    end

    Tool.new(
      name: name,
      description: opts[:description] || default_description(delegate),
      parameters_json_schema: %{
        "type" => "object",
        "properties" => %{
          prompt_arg => %{
            "type" => "string",
            "description" => "The sub-task to hand to the delegate agent."
          }
        },
        "required" => [prompt_arg]
      },
      takes_ctx: true,
      max_retries: opts[:max_retries] || 1,
      delegation: descriptor,
      call: fn ctx, args ->
        prompt = prompt_string(prompt_value(args, prompt_arg))
        agent = resolve_delegate(delegate, ctx, args)

        case ExAgent.run_child(ctx, agent, prompt, child_opts) do
          {:ok, %{output: output}} ->
            # The shared ledger already owns all descendant usage, including
            # failures. Returning contributed usage would count it twice.
            {:ok, output}

          {:error, _} = e ->
            e
        end
      end
    )
  end

  @doc """
  Hand off control within a `ExAgent.Session` from the current participant to
  `to_id`, bypassing the normal turn policy. Emits `:session_turn_changed`.

  This is the BEAM-native equivalent of a programmatic hand-off: control moves
  directly between participants by message. After `to_id` takes its turn, the
  policy resumes its normal ordering from there.

  Returns `{:ok, to_id}` or `{:error, reason}` (`:not_running`, `:not_a_participant`).
  """
  @spec handoff(GenServer.server(), term()) :: {:ok, term()} | {:error, term()}
  def handoff(session, to_id) do
    ExAgent.Session.handoff(session, to_id)
  end

  # ---------------------------------------------------------------------------
  defp resolve_delegate(%ExAgent{} = agent, _ctx, _args), do: agent

  defp resolve_delegate(builder, ctx, args) when is_function(builder, 2),
    do: builder.(ctx, args)

  defp default_description(%ExAgent{name: name}) when is_binary(name) and name != "",
    do: "Delegate a sub-task to agent #{inspect(name)}."

  defp default_description(_), do: "Delegate a sub-task to another agent."

  # Validation preserves the callable's original atom/string keys and rejects
  # collisions. Find an already-existing equivalent key without creating atoms
  # or replacing the argument map passed to the builder.
  defp prompt_value(args, key) do
    case Map.fetch(args, key) do
      {:ok, value} ->
        value

      :error ->
        Enum.find_value(args, fn
          {name, value} when is_atom(name) -> if Atom.to_string(name) == key, do: value
          _ -> nil
        end)
    end
  end

  defp prompt_string(prompt) when is_binary(prompt), do: prompt
  defp prompt_string(prompt) when is_list(prompt), do: Enum.join(prompt, " ")
  defp prompt_string(_), do: ""
end
