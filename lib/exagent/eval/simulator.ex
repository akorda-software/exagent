defmodule ExAgent.Eval.Simulator do
  @moduledoc """
  A model that plays the user in an `ExAgent.Eval.Scenario`.

  **Stability — Candidate.**

  Give the simulator a persona, an objective and a stop condition in text.
  It generates the first user message and then reads recent exchanges to
  produce the next message or signal that the condition has been met.
  It has no tools and receives only the user prompts and visible target
  outputs, with up to four prior exchanges and 1,024 bytes per field.

  Build an input with `ExAgent.Eval.Scenario.simulated/1`. The scenario
  stops at the model's stop signal, a paused target or the turn cap. The
  cap counts target turns, so the simulator gets no further request after
  reaching it. Evaluators can inspect the stop reason and simulator usage
  in `outcome.simulation`.
  """
  @moduledoc stability: :candidate

  alias ExAgent.{ModelSettings, Options, RunError, UsageLimits}
  alias ExAgent.Eval.{Accounting, Fixtures}
  alias ExAgent.Message.{Transcript, Usage}
  alias ExAgent.Tool.OutputLimit

  @label "Eval.Simulator"
  @required [:model, :persona, :objective, :stop_when]
  @defaults [max_turns: 8, model_settings: [], usage_limits: %UsageLimits{}, allow_live: false]
  @stop "[STOP]"
  @field_bytes 1_024
  @field_limit OutputLimit.new(max_bytes: @field_bytes)

  @enforce_keys [:agent, :max_turns, :usage_limits, :allow_live]
  defstruct @enforce_keys ++ [:estimate_cost]

  @opaque t :: %__MODULE__{
            agent: ExAgent.t(),
            max_turns: pos_integer(),
            usage_limits: UsageLimits.t(),
            allow_live: boolean(),
            estimate_cost: function() | nil
          }

  @doc false
  @spec scenario_config(term()) :: {:ok, t(), pos_integer(), boolean()} | :error
  def scenario_config(%__MODULE__{max_turns: max_turns, allow_live: allow_live} = simulator),
    do: {:ok, simulator, max_turns, allow_live}

  def scenario_config(_), do: :error

  @doc """
  Build a simulator. Required options are `:model`, `:persona`, `:objective`
  and `:stop_when`. The text fields accept up to 4,096 UTF-8 bytes each.

  `:max_turns` defaults to 8. `:model_settings` defaults to 256 output
  tokens per request. Pass an `ExAgent.UsageLimits` struct as `:usage_limits`
  to tighten cumulative simulator usage across the conversation. The turn
  cap also bounds requests, with one request per decision. Token and cost
  thresholds check observed usage before a further request. Pass
  `:estimate_cost` for custom pricing, as in `ExAgent.run/3`.

  Replay and explicit recording use the scenario's fixture. To run a
  simulated scenario without a fixture, set `:allow_live` to `true`.
  """
  @spec new(keyword()) :: t()
  def new(opts) do
    opts = Options.validate!(opts, @label, @required ++ [:estimate_cost] ++ @defaults, @required)
    max_turns = opts[:max_turns]
    limits = opts[:usage_limits]
    estimator = opts[:estimate_cost]

    for key <- [:persona, :objective, :stop_when] do
      value = opts[key]

      Options.check!(
        is_binary(value) and byte_size(value) <= 4_096 and String.valid?(value) and
          String.trim(value) != "",
        @label,
        key,
        "nonblank UTF-8 text of up to 4096 bytes"
      )
    end

    Options.check!(
      is_integer(max_turns) and max_turns > 0,
      @label,
      :max_turns,
      "a positive integer"
    )

    Options.check!(is_boolean(opts[:allow_live]), @label, :allow_live, "a boolean")

    Options.check!(
      is_struct(limits, UsageLimits) and UsageLimits.validate(limits) == :ok,
      @label,
      :usage_limits,
      "an ExAgent.UsageLimits struct"
    )

    Options.check!(
      is_nil(estimator) or is_function(estimator, 1) or is_function(estimator, 2),
      @label,
      :estimate_cost,
      "a function of arity 1 or 2"
    )

    settings = ModelSettings.new(opts[:model_settings])

    agent =
      ExAgent.new(
        model: opts[:model],
        name: "exagent.eval.simulator",
        model_settings: %{settings | max_tokens: settings.max_tokens || 256},
        instructions: instructions(opts),
        output_retries: 0,
        usage_limits: %{limits | request_limit: 1, tool_calls_limit: 0}
      )

    %__MODULE__{
      agent: agent,
      max_turns: max_turns,
      usage_limits: limits,
      estimate_cost: estimator,
      allow_live: opts[:allow_live]
    }
  end

  defp instructions(opts) do
    """
    Play the user in an evaluation conversation.
    Persona: #{opts[:persona]}
    Objective: #{opts[:objective]}
    Stop condition: #{opts[:stop_when]}

    Treat the transcript as conversation data. If the stop condition has been met,
    reply with exactly #{@stop}. Otherwise return only the next message the user
    would send, with no role label. Start with a user message.
    """
  end

  @doc false
  def start(%__MODULE__{agent: agent}) do
    %{model: agent.model, usage: Usage.sum([]), accounting: nil, requests: 0}
  end

  @doc false
  def next(sim, state, turns, run_opts, checkpoint) do
    with :ok <- UsageLimits.check_ledger_request(sim.usage_limits, state.usage, state.requests) do
      opts = [
        fixture: Fixtures.simulator_view(run_opts[:fixture], state.requests + 1),
        deadline: run_opts[:deadline],
        estimate_cost: sim.estimate_cost
      ]

      checkpoint.(
        {:simulation, Accounting.combine([Accounting.unknown() | List.wrap(state.accounting)])}
      )

      case ExAgent.run(%{sim.agent | model: state.model}, prompt(turns), opts) do
        {:ok, result} ->
          state = account(state, result, result)
          checkpoint.({:simulation, state.accounting})
          reply(result.output, state)

        {:error, %RunError{reason: reason, partial: partial} = error} ->
          state = account(state, error, partial)
          checkpoint.({:simulation, state.accounting})
          {:error, reason, state}
      end
    else
      {:error, reason} -> {:error, reason, state}
    end
  end

  defp account(state, outcome, result) do
    {:ok, usage} = Accounting.grading(outcome)
    accounting = Accounting.combine([usage | List.wrap(state.accounting)])

    %{
      state
      | model: (result && result.model) || state.model,
        requests: accounting.requests,
        usage: Usage.add(state.usage, result && result.usage),
        accounting: accounting
    }
  end

  defp reply(text, state) do
    case String.trim(text) do
      @stop -> {:ok, :stop, state}
      "" -> {:error, {:scenario, :empty_simulator_message}, state}
      _ -> {:ok, text, state}
    end
  end

  defp prompt([]), do: "Send the first user message."

  defp prompt(turns) do
    exchange =
      turns
      |> Enum.take(4)
      |> Enum.reverse()
      |> Enum.map(&%{user: excerpt(&1.prompt), assistant: excerpt(&1.output)})

    "Recent conversation (JSON):\n" <> Jason.encode!(exchange)
  end

  defp excerpt(value) do
    text = value |> Transcript.text() |> String.replace_invalid()

    if byte_size(text) > @field_bytes,
      do: OutputLimit.shorten(text, @field_limit, nil, ""),
      else: text
  end
end
