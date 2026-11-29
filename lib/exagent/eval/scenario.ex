defmodule ExAgent.Eval.Scenario do
  @moduledoc stability: :candidate
  @moduledoc """
  A bounded conversation attempt in `ExAgent.Eval`.

  **Stability — Candidate.**

  Wrap a scenario in `ExAgent.Eval.Case.new/3` and evaluate an agent target.
  Each turn is a text prompt or `{prompt, actions}`. The next turn gets the
  previous run's history and model. An unresolved pause can end the script.
  Use `simulated/1` for a model-driven user instead of scripted prompts.

  Actions are applied in order after the turn's run. `{:approve, tool_name}`,
  `{:deny, tool_name}` and `{:edit, tool_name, replacement_args}` decide a
  single pending approval of the root agent. A denial can also supply a message
  with `{:deny, tool_name, message}`. Use `{tool_name, call_id}` as selector when a tool
  appears twice. `:resume` consumes the ready reference from the last decision.
  Supply the host's `reviewer: [actor: actor, authorize: fun]` for decisions.
  In the case's or suite's `:run_opts`, pass a scoped `:continuation` config
  **without** an `:id`. Each turn gets a fresh record ID, including repeats and
  replays. The host owns that store and its retention policy.

  Evaluators receive `outcome.trajectory`, a list of maps in turn order. Each
  map includes the prompt, performed actions, run ID, continuation ID, final
  status, output, output mode and name of that turn, new messages, qualified Eval accounting,
  tool call count and the runtime's effect attempt counters. An independent
  host-side observer can use the run ID to verify a real effect.
  """

  alias ExAgent.{Continuation, Options}
  alias ExAgent.Continuation.ApprovalRequest
  alias ExAgent.Eval.{Accounting, Fixtures, Simulator}

  @enforce_keys [:turns]
  defstruct [:turns, :simulator, max_turns: 16, reviewer: []]
  @type selector :: String.t() | {String.t(), String.t()}
  @type action ::
          {:approve | :deny, selector()}
          | {:deny, selector(), String.t()}
          | {:edit, selector(), map()}
          | :resume
  @type turn :: {String.t(), [action()]}
  @type t :: %__MODULE__{
          turns: [turn()],
          max_turns: pos_integer(),
          reviewer: keyword(),
          simulator: Simulator.t() | nil
        }

  @doc "Build a finite script. The default limit is 16 user turns per attempt."
  @spec new([String.t() | turn()], keyword()) :: t()
  def new(turns, opts \\ []) do
    Options.validate!(opts, "Eval.Scenario", [:max_turns, :reviewer])
    max = Keyword.get(opts, :max_turns, 16)
    reviewer = Keyword.get(opts, :reviewer, [])
    Options.check!(is_integer(max) and max > 0, "Eval.Scenario", :max_turns, "a positive integer")

    Options.check!(
      is_list(turns) and length(turns) in 1..max,
      "Eval.Scenario",
      :turns,
      "1 to #{max} turns"
    )

    turns = Enum.map(turns, &turn!/1)

    if reviewer != [] or Enum.any?(turns, fn {_, actions} -> actions != [] end) do
      Options.validate!(reviewer, "Eval.Scenario reviewer", [:actor, :authorize], [
        :actor,
        :authorize
      ])

      Options.check!(
        is_function(reviewer[:authorize], 3),
        "Eval.Scenario reviewer",
        :authorize,
        "a function of arity 3"
      )
    end

    %__MODULE__{turns: turns, max_turns: max, reviewer: reviewer}
  end

  @doc """
  Build a scenario around an `ExAgent.Eval.Simulator`. Every user message
  comes from the simulator. A pause ends the attempt and leaves review to
  the host. Any continuation config follows the same rules as a script.
  """
  @spec simulated(Simulator.t()) :: t()
  def simulated(simulator) when is_struct(simulator, Simulator) do
    {:ok, simulator, max_turns, _} = Simulator.scenario_config(simulator)
    %__MODULE__{turns: [], max_turns: max_turns, simulator: simulator}
  end

  defp turn!(prompt) when is_binary(prompt), do: turn!({prompt, []})

  defp turn!({prompt, actions}) when is_binary(prompt) and is_list(actions) do
    Options.check!(
      String.valid?(prompt) and not List.improper?(actions) and Enum.all?(actions, &action?/1),
      "Eval.Scenario",
      :turns,
      "UTF-8 prompts and valid review actions"
    )

    {prompt, actions}
  end

  defp turn!(_),
    do: Options.invalid!("Eval.Scenario", :turns, "prompts or {prompt, actions} pairs")

  defp action?(:resume), do: true
  defp action?({kind, selector}) when kind in [:approve, :deny], do: selector?(selector)

  defp action?({:deny, selector, message}),
    do: selector?(selector) and Continuation.Approval.message?(message)

  defp action?({:edit, selector, args}) when is_map(args) and not is_struct(args),
    do: selector?(selector)

  defp action?(_), do: false

  defp selector?({name, id}),
    do: Continuation.Record.text?(name) and Continuation.Record.text?(id)

  defp selector?(name), do: Continuation.Record.text?(name)

  @doc false
  def validate!(scenario, target, opts, fixtures) do
    {expected, allow_live?} =
      case scenario.simulator do
        nil ->
          {new(scenario.turns, max_turns: scenario.max_turns, reviewer: scenario.reviewer), true}

        simulator ->
          case Simulator.scenario_config(simulator) do
            {:ok, simulator, _, allow_live} -> {simulated(simulator), allow_live == true}
            :error -> raise ArgumentError, "use Eval.Simulator.new/1 to build a simulated user"
          end
      end

    if expected != scenario, do: raise(ArgumentError, "build cases with Eval.Scenario")

    unless is_struct(target, ExAgent),
      do: raise(ArgumentError, "Eval scenarios require an ExAgent target")

    if not allow_live? and is_nil(fixtures) and is_nil(opts[:fixture]),
      do: raise(ArgumentError, "Eval.Simulator requires a fixture or explicit allow_live: true")

    config = opts[:continuation]

    if config && (not is_map(config) or Map.has_key?(config, :id)),
      do: raise(ArgumentError, "Eval scenarios need a continuation config without :id")

    if is_nil(config) and Enum.any?(scenario.turns, fn {_, actions} -> actions != [] end),
      do: raise(ArgumentError, "Eval scenario actions require :continuation in run_opts")
  end

  @doc false
  def run(agent, %__MODULE__{simulator: %Simulator{} = sim}, opts, checkpoint) do
    play_simulation(agent, sim, opts, [], nil, Simulator.start(sim), checkpoint)
  end

  @doc false
  def run(agent, scenario, opts, checkpoint) do
    play(scenario.turns, agent, opts, scenario.reviewer, [], nil, checkpoint)
  end

  defp play([], _agent, _opts, _reviewer, turns, result, _checkpoint),
    do: {:scenario, Enum.reverse(turns), result, nil, nil}

  defp play([_ | _], _agent, _opts, _reviewer, turns, %{status: :paused} = result, _checkpoint),
    do: {:scenario, Enum.reverse(turns), result, {:scenario, :pending_turn}, nil}

  defp play([{prompt, actions} | rest], agent, opts, reviewer, turns, previous, checkpoint) do
    {turn, result, error} = run_turn(agent, prompt, actions, opts, previous, reviewer, checkpoint)
    turns = [turn | turns]

    if error do
      {:scenario, Enum.reverse(turns), result, error, nil}
    else
      play(rest, %{agent | model: result.model}, opts, reviewer, turns, result, checkpoint)
    end
  end

  defp play_simulation(
         _agent,
         _sim,
         _opts,
         turns,
         %{status: :paused} = result,
         state,
         _checkpoint
       ),
       do: finish_simulation(turns, result, nil, state, :paused)

  defp play_simulation(agent, sim, opts, turns, previous, state, checkpoint) do
    if length(turns) == sim.max_turns do
      finish_simulation(turns, previous, nil, state, :max_turns)
    else
      case Simulator.next(sim, state, turns, opts, checkpoint) do
        {:ok, :stop, state} when is_nil(previous) ->
          finish_simulation(turns, nil, {:scenario, :premature_simulator_stop}, state, :failed)

        {:ok, :stop, state} ->
          finish_simulation(turns, previous, nil, state, :condition_met)

        {:ok, prompt, state} ->
          fixture = Fixtures.simulated_target_view(opts[:fixture], length(turns) + 1)
          turn_opts = Keyword.put(opts, :fixture, fixture)
          {turn, result, error} = run_turn(agent, prompt, [], turn_opts, previous, [], checkpoint)
          turns = [turn | turns]

          if error do
            finish_simulation(turns, result, error, state, :failed)
          else
            play_simulation(
              %{agent | model: result.model},
              sim,
              opts,
              turns,
              result,
              state,
              checkpoint
            )
          end

        {:error, reason, state} ->
          finish_simulation(turns, previous, reason, state, :failed)
      end
    end
  end

  defp finish_simulation(turns, result, error, state, stop),
    do: {:scenario, Enum.reverse(turns), result, error, %{stop: stop, usage: state.accounting}}

  defp run_turn(agent, prompt, actions, opts, previous, reviewer, checkpoint) do
    run_opts = turn_options(opts, previous)
    checkpoint.(:started)

    {result, performed, error} =
      case ExAgent.run(agent, prompt, run_opts) do
        {:ok, result} ->
          review(actions, agent, result, run_opts, reviewer, nil, [])

        {:error, %ExAgent.RunError{reason: reason, partial: partial}} ->
          {partial, [], reason}
      end

    turn = turn(prompt, result, performed, error)
    checkpoint.(turn)
    {turn, result, error}
  end

  defp turn_options(opts, previous) do
    opts = if previous, do: Keyword.put(opts, :message_history, previous.messages), else: opts

    if config = opts[:continuation] do
      id = Base.url_encode64(:crypto.strong_rand_bytes(18), padding: false)
      Keyword.put(opts, :continuation, Map.put(config, :id, id))
    else
      opts
    end
  end

  defp review([], _, result, _, _, nil, actions), do: {result, Enum.reverse(actions), nil}
  defp review([], _, result, _, _, {_, nil}, actions), do: {result, Enum.reverse(actions), nil}

  defp review([], _, result, _, _, _ready, actions),
    do: {result, Enum.reverse(actions), {:scenario, :resume_required}}

  defp review([:resume | rest], agent, result, opts, reviewer, {_, %{} = ready}, actions) do
    case ExAgent.resume(agent, ready, Keyword.delete(opts, :message_history)) do
      {:ok, resumed} ->
        review(rest, agent, resumed, opts, reviewer, nil, [:resume | actions])

      {:error, %ExAgent.RunError{reason: reason, partial: partial}} ->
        # A fence failure before restoration has a new empty run. Preserve the
        # observed pause counters. A restored failure has cumulative counters.
        observed = if partial && partial.run_id == result.run_id, do: partial, else: result
        {observed, Enum.reverse(actions), reason}
    end
  end

  defp review([:resume | _], _, result, _, _, _, actions),
    do: {result, Enum.reverse(actions), {:scenario, :not_ready}}

  defp review([action | rest], agent, %{status: :paused} = result, opts, reviewer, batch, actions) do
    selector = elem(action, 1)
    config = opts[:continuation]

    with {:ok, items} <- pending_batch(batch, config, result.continuation.revision),
         {:ok, request} <- select(items, result, selector),
         {:ok, reply} <- decide(config.store, request, action, agent.tools, reviewer) do
      review(
        rest,
        agent,
        result,
        opts,
        reviewer,
        {List.delete(items, request), reply.continuation},
        [action | actions]
      )
    else
      {:error, reason} -> {result, Enum.reverse(actions), reason}
    end
  end

  defp review([_ | _], _, result, _, _, _, actions),
    do: {result, Enum.reverse(actions), {:scenario, :not_paused}}

  # Sibling decisions may advance the revision. Keep the initially observed
  # request identities and let decide/4 fence each submission at the Store.
  defp pending_batch(nil, config, revision) do
    with {:ok, items} <- Continuation.pending(config.store, config.id) do
      {:ok, Enum.filter(items, &(&1.revision == revision))}
    end
  end

  defp pending_batch({items, _ready}, _, _), do: {:ok, items}

  defp select(items, result, selector) do
    matches =
      for %ApprovalRequest{} = request <- items,
          request.run_id == result.run_id and request.record_id == result.continuation.record_id,
          selector in [request.tool_name, {request.tool_name, request.call_id}],
          do: request

    case matches do
      [item] -> {:ok, item}
      [] -> {:error, {:scenario, :approval_missing}}
      _ -> {:error, {:scenario, :ambiguous_approval}}
    end
  end

  defp decide(store, request, {:edit, _, args}, tools, reviewer) do
    case Enum.find(tools, &(&1.name == request.tool_name)) do
      nil ->
        {:error, :tool_mismatch}

      tool ->
        Continuation.decide(
          store,
          request,
          {:approve, args: args},
          Keyword.put(reviewer, :tool, tool)
        )
    end
  end

  defp decide(store, request, {:deny, _, message}, _, reviewer),
    do: Continuation.decide(store, request, {:deny, message: message}, reviewer)

  defp decide(store, request, {kind, _}, _, reviewer),
    do: Continuation.decide(store, request, kind, reviewer)

  defp turn(prompt, result, actions, error) do
    result = result || %{}

    %{
      prompt: prompt,
      actions: actions,
      run_id: result[:run_id],
      continuation_id: get_in(result, [:continuation, :id]),
      output: result[:output],
      output_mode: result[:output_mode],
      output_name: result[:output_name],
      status: result[:status],
      messages: result[:new_messages] || [],
      accounting: Accounting.counts(result, error),
      tool_calls: result[:tool_calls],
      effect_attempts: result[:effect_attempts]
    }
  end
end
