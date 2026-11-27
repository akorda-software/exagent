defmodule ExAgent.Continuation.Recovery.Policy do
  @moduledoc stability: :stable, api_struct: :internal
  @moduledoc """
  Versioned decisions for supervised recovery of an uncertain continuation.

  **Stability — Stable.**

  Version 1 closes model-only uncertainty by default. It can prepare one
  linked retry for a declared read, or look up a write's outcome by its
  saved key. Settling a write requires its declared reconciler and confirmed
  evidence. An unresolved callback, deferral, or write without a matching
  lookup stays in the inbox. All operations still require authorization.
  """

  alias ExAgent.{Catalog, Continuation, Options, Tool}
  alias ExAgent.Continuation.{Deferral, Record, Retry, ToolRecovery}

  @label "Continuation.Recovery.Policy.default"
  @reference %{"id" => "exagent-default-recovery", "version" => "1"}
  @default_options [model: :cancel, resolve_tool: nil]
  @enforce_keys [:reference, :decision]
  @derive {Inspect, only: []}
  defstruct @enforce_keys

  @type resolver_context :: %{namespace: String.t(), effect: Continuation.effect_summary()}
  @type model_resolver :: (resolver_context() -> {:ok, ExAgent.t(), map()} | nil)
  @type tool_resolver :: (resolver_context() -> Tool.t() | nil)
  @opaque t :: %__MODULE__{}

  @doc """
  Bind a custom unary decision function to a versioned policy reference.
  See `ExAgent.Continuation.Recovery` for the decision actions and context.
  Change the version when the function's decisions change.
  """
  @spec new(Continuation.versioned_reference(), (Continuation.run_details() -> term())) :: t()
  def new(reference, decide) do
    Options.check!(
      Record.reference?(reference),
      "Recovery.Policy.new",
      :reference,
      "a versioned reference"
    )

    Options.check!(is_function(decide, 1), "Recovery.Policy.new", :decide, "a unary function")
    %__MODULE__{reference: reference, decision: decide}
  end

  @doc validated_options: {@default_options, []}
  @doc """
  Build the versioned policy for `Continuation.Recovery`. With no options,
  model-only uncertainty closes as `:cancelled` with its evidence intact.

    * `:model` accepts `:cancel` (default), `:leave`, or
      `{:retry, resolver}`. Selecting retry explicitly accepts possible
      duplicate provider spend. The resolver returns the effect's trusted
      agent and continuation binding as `{:ok, agent, binding}`, or `nil`.
      A linked retry uses the saved key when present and otherwise uses the
      effect ID. A lost retry remains in the inbox. Use a catalogue in place
      of the resolver to select an exact saved effect leaf.
    * `:resolve_tool` optionally returns the trusted `Tool` that matches the
      saved effect's leaf and name, or `nil`. ExAgent checks the persisted
      tool fingerprint and asks the authorizer before invoking its reconciler.
      A catalogue resolves the exact leaf and selects the tool by name.

  Resolvers receive the trusted Store namespace and effect metadata. Use the
  namespace to choose tenant-specific bindings. Keep the lookup read-only and
  bounded. The policy never invokes the tool's write callable.
  """
  @spec default(keyword()) :: t()
  def default(opts \\ []) do
    opts = Options.validate!(opts, @label, @default_options)

    valid_model? =
      case opts[:model] do
        {:retry, resolve} -> is_function(resolve, 1) or is_struct(resolve, Catalog)
        mode -> mode in [:cancel, :leave]
      end

    Options.check!(
      valid_model?,
      @label,
      :model,
      ":cancel, :leave or {:retry, resolver or catalogue}"
    )

    Options.check!(
      is_nil(opts[:resolve_tool]) or is_function(opts[:resolve_tool], 1) or
        is_struct(opts[:resolve_tool], Catalog),
      @label,
      :resolve_tool,
      "nil, a unary resolver or a catalogue"
    )

    %__MODULE__{reference: @reference, decision: {:default, opts[:model], opts[:resolve_tool]}}
  end

  @doc false
  def reference(%__MODULE__{reference: reference}), do: reference

  @doc false
  def decide(
        %__MODULE__{decision: {:default, model, resolve_tool}},
        %{status: :uncertain, record: record} = run,
        namespace,
        _multi_scope?
      ) do
    execution = record["execution"]

    uncertain =
      for %{state: :uncertain} = effect <- run.effects,
          do: %{namespace: namespace, effect: effect}

    retryable = MapSet.new(run.retryable_effects, & &1.effect_id)

    if Record.closing(record) == nil and Record.recovered_model_uncertainty?(execution) and
         Deferral.count(execution) == 0 do
      model_action(model, uncertain, retryable, execution)
    else
      Enum.find_value(uncertain, :leave, &tool_action(&1, retryable, record, resolve_tool))
    end
  end

  def decide(%__MODULE__{decision: decide}, run, namespace, multi_scope?) do
    details = Map.delete(run, :record)
    decide.(if multi_scope?, do: Map.put(details, :namespace, namespace), else: details)
  end

  defp model_action(:cancel, _effects, _retryable, _execution), do: :cancel
  defp model_action(:leave, _effects, _retryable, _execution), do: :leave

  defp model_action({:retry, resolve}, effects, retryable, execution) do
    Enum.find_value(effects, :leave, fn %{effect: %{effect_id: id}} = context ->
      with true <- first_retry?(execution, retryable, id),
           {:ok, %ExAgent{} = agent, binding} when is_map(binding) <-
             resolve_model(resolve, context) do
        key = get_in(execution, ["effects", id, "intent", "payload", "idempotency_key"]) || id

        {:retry_effect, id,
         [agent: agent, continuation: binding, idempotency_key: key, accept_duplicate_risk: true]}
      else
        _ -> nil
      end
    end)
  end

  defp resolve_model(resolve, %{effect: %{leaf: leaf}} = context) do
    case Catalog.cast(resolve) do
      {:ok, catalog} ->
        with {:ok, entry} <- Catalog.resolve(catalog, leaf), do: {:ok, entry.agent, entry.binding}

      :error ->
        resolve.(context)
    end
  end

  defp resolve_model(resolve, context), do: resolve.(context)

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
       when phase != :deferred and not is_nil(resolve) do
    with {:ok, _} <- ToolRecovery.binding(record, id),
         %Tool{reconcile: reconcile} = tool when is_function(reconcile, 1) <-
           resolve_tool(resolve, context) do
      {:reconcile_tool, id, tool}
    else
      _ -> nil
    end
  end

  defp tool_action(_, _, _, _), do: nil

  defp resolve_tool(resolve, %{effect: %{leaf: leaf, tool_name: name}} = context) do
    case Catalog.cast(resolve) do
      {:ok, catalog} ->
        with {:ok, entry} <- Catalog.resolve(catalog, leaf), do: entry.tools[name]

      :error ->
        resolve.(context)
    end
  end

  defp resolve_tool(resolve, context), do: resolve.(context)

  defp first_retry?(execution, retryable, id),
    do: MapSet.member?(retryable, id) and is_nil(Retry.incoming(execution, id))
end
