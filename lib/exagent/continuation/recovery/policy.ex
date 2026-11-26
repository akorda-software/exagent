defmodule ExAgent.Continuation.Recovery.Policy do
  @moduledoc stability: :candidate
  @moduledoc """
  The built-in policy for supervised recovery of an uncertain continuation.

  **Stability — Candidate.**

  Version 1 closes model-only uncertainty by default. It can prepare one
  linked retry for a declared read, or look up a write's outcome by its
  saved key. Settling a write requires its declared reconciler and confirmed
  evidence. An unresolved callback, deferral, or write without a matching
  lookup stays in the inbox. All operations still require authorization.
  """

  alias ExAgent.{Continuation, Options, Tool}
  alias ExAgent.Continuation.{Deferral, Record, Retry, ToolRecovery}

  @label "Continuation.Recovery.Policy.default"
  @reference %{"id" => "exagent-default-recovery", "version" => "1"}
  @enforce_keys [:model, :resolve_tool]
  @derive {Inspect, only: []}
  defstruct @enforce_keys

  @type resolver_context :: %{namespace: String.t(), effect: Continuation.effect_summary()}
  @type model_resolver :: (resolver_context() -> {:ok, ExAgent.t(), map()} | nil)
  @type tool_resolver :: (resolver_context() -> Tool.t() | nil)
  @opaque t :: %__MODULE__{}

  @doc """
  Build the versioned policy for `Continuation.Recovery`. With no options,
  model-only uncertainty closes as `:cancelled` with its evidence intact.

    * `:model` accepts `:cancel` (default), `:leave`, or
      `{:retry, resolver}`. Selecting retry explicitly accepts possible
      duplicate provider spend. The resolver returns the effect's trusted
      agent and continuation binding as `{:ok, agent, binding}`, or `nil`.
      A linked retry uses the saved key when present and otherwise uses the
      effect ID. A lost retry remains in the inbox.
    * `:resolve_tool` optionally returns the trusted `Tool` that matches the
      saved effect's leaf and name, or `nil`. ExAgent checks the persisted
      tool fingerprint and asks the authorizer before invoking its reconciler.

  Resolvers receive the trusted Store namespace and effect metadata. Use the
  namespace to choose tenant-specific bindings. Keep the lookup read-only and
  bounded. The policy never invokes the tool's write callable.
  """
  @spec default(keyword()) :: t()
  def default(opts \\ []) do
    opts = Options.validate!(opts, @label, model: :cancel, resolve_tool: nil)

    valid_model? =
      case opts[:model] do
        {:retry, resolve} -> is_function(resolve, 1)
        mode -> mode in [:cancel, :leave]
      end

    Options.check!(valid_model?, @label, :model, ":cancel, :leave or {:retry, unary resolver}")

    Options.check!(
      is_nil(opts[:resolve_tool]) or is_function(opts[:resolve_tool], 1),
      @label,
      :resolve_tool,
      "nil or a unary resolver"
    )

    struct!(__MODULE__, opts)
  end

  @doc false
  def reference(%__MODULE__{}), do: @reference

  @doc false
  def decide(%__MODULE__{} = policy, %{status: :uncertain, record: record} = run, namespace) do
    execution = record["execution"]

    uncertain =
      for %{state: :uncertain} = effect <- run.effects,
          do: %{namespace: namespace, effect: effect}

    retryable = MapSet.new(run.retryable_effects, & &1.effect_id)

    if Record.closing(record) == nil and Record.recovered_model_uncertainty?(execution) and
         Deferral.count(execution) == 0 do
      model_action(policy.model, uncertain, retryable, execution)
    else
      Enum.find_value(uncertain, :leave, &tool_action(&1, retryable, record, policy.resolve_tool))
    end
  end

  defp model_action(:cancel, _effects, _retryable, _execution), do: :cancel
  defp model_action(:leave, _effects, _retryable, _execution), do: :leave

  defp model_action({:retry, resolve}, effects, retryable, execution) do
    Enum.find_value(effects, :leave, fn %{effect: %{effect_id: id}} = context ->
      with true <- first_retry?(execution, retryable, id),
           {:ok, %ExAgent{} = agent, binding} when is_map(binding) <- resolve.(context) do
        key = get_in(execution, ["effects", id, "intent", "payload", "idempotency_key"]) || id

        {:retry_effect, id,
         [agent: agent, continuation: binding, idempotency_key: key, accept_duplicate_risk: true]}
      else
        _ -> nil
      end
    end)
  end

  defp tool_action(
         %{effect: %{kind: :tool, effect: :read, effect_id: id}},
         retryable,
         record,
         _resolve
       ) do
    if first_retry?(record["execution"], retryable, id), do: {:retry_effect, id, []}
  end

  defp tool_action(
         %{effect: %{kind: :tool, effect: :write, phase: phase, effect_id: id}} = context,
         _,
         record,
         resolve
       )
       when phase != :deferred and is_function(resolve, 1) do
    with {:ok, _} <- ToolRecovery.binding(record, id),
         %Tool{reconcile: reconcile} = tool when is_function(reconcile, 1) <- resolve.(context) do
      {:reconcile_tool, id, tool}
    else
      _ -> nil
    end
  end

  defp tool_action(_, _, _, _), do: nil

  defp first_retry?(execution, retryable, id),
    do: MapSet.member?(retryable, id) and is_nil(Retry.incoming(execution, id))
end
