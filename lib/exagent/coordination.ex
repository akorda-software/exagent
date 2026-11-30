defmodule ExAgent.Coordination do
  @moduledoc stability: :stable
  @moduledoc """
  Orchestration patterns on top of `ExAgent.Session` and the core loop.

  **Stability — Stable.**

  These cover pydanticAI's complexity levels 2 and 3:

    * **Delegation** (level 2) — an agent calls another agent *as a tool*. The
      delegate runs its own model⇄tools loop and its output is returned to the
      parent; the shared execution scope accounts for the delegate's usage.
    * **Hand-off** (level 3) — a model asks a catalog destination to answer
      directly with `ExAgent.Handoff`. Application code can change a Session's
      current participant with `ExAgent.Session.handoff/3`.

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
          output_name: String.t() | nil,
          output_omitted: map() | nil,
          error: portable_error() | nil,
          messages: [ExAgent.Message.t()]
        }
  @type result :: ExAgent.Coordination.Result.t()

  alias ExAgent.{Handoff, Options, RunError, Tool}
  alias ExAgent.Continuation.Delegation
  alias ExAgent.Run.Config
  alias ExAgent.Run.Handoff, as: History

  @child_only_opts Config.child_only_options()
  @child_opts [:permissions, :approve, :estimate_cost, :deadline, :max_concurrent_requests] ++
                @child_only_opts
  @history_opts [history: :none] ++ Handoff.sharing_options()
  @history_keys Keyword.keys(@history_opts)
  @delegation_opts ~w(name description max_retries prompt_arg result_schema continuation)a ++
                     @child_opts ++ @history_opts
  @subagent_opts [:description, name: "subagent", max_retries: 1]
  @specialist_required [:id, :description, :agent]
  @specialist_opts @specialist_required ++ @child_opts ++ @history_opts

  @doc validated_options: {@delegation_opts, []},
       candidate_options: @child_only_opts ++ @history_keys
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
      `:max_retries` (default `1`), `:prompt_arg` (string, default `"prompt"`) and
      `:result_schema` for the delegated result. Optional
      `:permissions`, `:approve`, `:deadline`, `:max_concurrent_requests` and
      `:estimate_cost` configure child restrictions/pricing; none override an
      ancestor's policy or limits. Use `:continuation` for the child's durable
      definition and bindings. Unknown or duplicate options and invalid values
      (including the child restrictions and the `:continuation` descriptor)
      raise `ArgumentError` at construction, as does a delegate whose
      capabilities fail the guard of `ExAgent.new/1`. Builders only choose the
      child definition; a builder that returns such an agent fails the call
      before the child runs, like any other invalid builder result.

  The candidate options `:max_depth` and `history: :transcript` apply to
  volatile children. Depth counts the child as the first level. Transcript
  history passes completed parent messages as bounded text. The subtask prompt
  has priority over history and stays intact. The attachment grants and
  `:max_history_bytes` use the same defaults and range as `ExAgent.Handoff`.
  Grants apply to the latest parent input. The default `history: :none` with
  all grants disabled passes only the subtask prompt.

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
    opts = Options.validate!(opts, label, @delegation_opts)
    validate_delegate!(delegate, label)

    name = opts[:name] || "delegate"
    prompt_arg = opts[:prompt_arg] || "prompt"
    prompt_arg? = is_binary(prompt_arg) and prompt_arg != ""
    Options.check!(prompt_arg?, label, :prompt_arg, "a non-empty string")
    {child_opts, sharing} = child_options!(opts, label)
    volatile? = sharing != nil or Keyword.has_key?(child_opts, :max_depth)

    if volatile? and Keyword.has_key?(opts, :continuation) do
      Options.invalid!(
        label,
        :continuation,
        "no :max_depth, transcript history or attachment grants"
      )
    end

    descriptor =
      if opts[:continuation],
        do: Delegation.new(delegate, prompt_arg, child_opts, opts[:continuation])

    if descriptor && not match?({:ok, _}, Delegation.descriptor_data(descriptor)) do
      Options.invalid!(
        label,
        :continuation,
        "a map with :definition, :policy and :model_ref references and a :model_codec"
      )
    end

    tool =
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
        result_schema: opts[:result_schema],
        takes_ctx: true,
        max_retries: opts[:max_retries] || 1,
        call: fn ctx, args ->
          execute_child(ctx, args, prompt_arg, {delegate, child_opts, sharing})
        end
      )

    %{tool | delegation: descriptor, execution_binding: if(volatile?, do: :volatile_delegation)}
  end

  @doc stability: :candidate, validated_options: {@subagent_opts, []}
  @doc """
  Build one volatile tool that routes a subtask to a specialist chosen by ID.

  Provide 1–32 keyword lists or maps with `:id`, `:description` and `:agent`.
  IDs are unique, with 1–64 lowercase ASCII letters, digits, underscores or
  hyphens. The agent may be a definition or an arity-two builder that receives
  the parent's context and the original tool arguments. Each specialist can set
  its own child restrictions, depth limit, history and attachment grants as in
  `delegation_tool/2`.

  The tool takes exactly `agent` and `prompt`. Options set its `:name`
  (default `"subagent"`), `:description` and `:max_retries` (default `1`).
  The tool description includes each specialist's ID and description.
  Persisted runs refuse the tool during admission.
  """
  @spec subagent_tool([keyword() | map()], keyword()) :: Tool.t()
  def subagent_tool(specialists, opts \\ []) do
    label = "subagent_tool"
    opts = Options.validate!(opts, label, @subagent_opts)

    unless is_list(specialists) and not List.improper?(specialists) and
             length(specialists) in 1..32,
           do: raise(ArgumentError, "#{label} expects a list of 1 to 32 specialists")

    entries = Enum.map(specialists, &specialist!/1)
    ids = Enum.map(entries, &elem(&1, 0))

    unless length(Enum.uniq(ids)) == length(ids),
      do: raise(ArgumentError, "#{label} expects distinct specialist IDs")

    delegates = Map.new(entries, fn {id, _, child} -> {id, child} end)
    name = opts[:name]
    description = opts[:description] || "Delegate a sub-task to a specialist."
    Options.check!(is_binary(name) and name != "", label, :name, "a non-empty string")
    Options.check!(description?(description), label, :description, "a non-empty UTF-8 string")
    listing = Enum.map_join(entries, "\n", fn {id, text, _} -> id <> ": " <> text end)

    tool =
      Tool.new(
        name: name,
        description: description <> "\n\n" <> listing,
        parameters_json_schema: %{
          "type" => "object",
          "properties" => %{
            "agent" => %{"type" => "string", "enum" => ids},
            "prompt" => %{"type" => "string"}
          },
          "required" => ["agent", "prompt"],
          "additionalProperties" => false
        },
        takes_ctx: true,
        max_retries: opts[:max_retries],
        call: fn ctx, args ->
          case Map.fetch(delegates, prompt_value(args, "agent")) do
            {:ok, child} -> execute_child(ctx, args, "prompt", child)
            :error -> {:retry, "Choose a listed specialist ID."}
          end
        end
      )

    %{tool | execution_binding: :volatile_delegation}
  end

  defp specialist!(entry) do
    label = "subagent_tool specialist"
    entry = if is_map(entry) and not is_struct(entry), do: Map.to_list(entry), else: entry
    opts = Options.validate!(entry, label, @specialist_opts, @specialist_required)
    id = opts[:id]
    description = opts[:description]
    delegate = opts[:agent]
    id? = is_binary(id) and byte_size(id) in 1..64 and Regex.match?(~r/\A[a-z0-9_-]+\z/, id)
    Options.check!(id?, label, :id, "1 to 64 lowercase ASCII identifier characters")
    Options.check!(description?(description), label, :description, "a non-empty UTF-8 string")
    validate_delegate!(delegate, label)
    {child_opts, sharing} = child_options!(opts, label)
    {id, description, {delegate, child_opts, sharing}}
  end

  defp description?(text), do: is_binary(text) and text != "" and String.valid?(text)

  defp validate_delegate!(delegate, label) do
    unless is_struct(delegate, ExAgent) or is_function(delegate, 2),
      do: raise(ArgumentError, "#{label} expects an %ExAgent{} or a function of arity 2")

    # The guard of ExAgent.new/1 also covers a delegate updated after construction.
    if is_struct(delegate, ExAgent), do: Config.capability_package!(delegate)
  end

  defp child_options!(opts, label) do
    child_opts = Config.child_run_options!(Keyword.take(opts, @child_opts), label)
    sharing = opts |> Keyword.take(@history_keys) |> Map.new()

    Options.check!(
      sharing.history in [:none, :transcript],
      label,
      :history,
      ":none or :transcript"
    )

    Handoff.validate_sharing!(sharing, label)

    {child_opts,
     if(sharing.history == :transcript or Handoff.shares_attachments?(sharing), do: sharing)}
  end

  defp execute_child(ctx, args, prompt_arg, {delegate, opts, sharing}) do
    prompt = prompt_string(prompt_value(args, prompt_arg))
    agent = resolve_delegate(delegate, ctx, args)

    prompt =
      if sharing && is_struct(agent, ExAgent),
        do:
          History.delegation_prompt(Map.get(ctx, :messages) || [], sharing, agent.model, prompt),
        else: prompt

    case ExAgent.run_child(ctx, agent, prompt, opts) do
      {:ok, %{output: output}} ->
        # The shared ledger already accounts for every child, including failures.
        {:ok, output}

      {:error, %RunError{reason: {:max_depth_exceeded, limit}}} ->
        {:tool_error, "The delegation depth limit (#{limit}) has been reached."}

      {:error, _} = error ->
        error
    end
  end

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
