defmodule ExAgent.Catalog do
  @moduledoc stability: :stable, api_struct: :internal
  @moduledoc """
  Trusted, versioned definitions for resuming and recovering persisted runs.

  **Stability — Stable.**

  Build a catalogue in the host for the authorized namespace. Keep every
  definition version that can still have open work. A lookup selects the
  exact reference and checks the policy and model references when supplied.
  The catalogue is host configuration and contains executable code.
  Workflow entries and handoff policy bindings retain the candidate tier of
  those integrations.
  """

  alias ExAgent.{Continuation, Options, Permissions, Tool}
  alias ExAgent.Catalog.Fingerprint
  alias ExAgent.Continuation.{Capabilities, HandoffCatalog, HandoffJournal, Record}
  alias ExAgent.Coordination.{Composition, Flow}

  @binding_keys [
    :definition,
    :policy,
    :model_ref,
    :model_codec,
    :rehydrate_tools,
    :max_checkpoint_bytes
  ]
  @identity_keys [:definition, :policy, :model_ref]
  @fingerprint_required [:id, :agent, :policy, :model_ref, :model_codec]
  @fingerprint_options @fingerprint_required ++ [:permissions, :rehydrate_tools]

  @enforce_keys [:entries]
  @derive {Inspect, only: []}
  defstruct @enforce_keys

  @opaque t :: %__MODULE__{}
  @type definition_ref :: Continuation.versioned_reference()
  @typedoc candidate_fields: [:handoff_policies]
  @type identity :: %{
          optional(:handoff_policies) => %{String.t() => definition_ref()},
          required(:definition) => definition_ref(),
          optional(:kind) => :agent | :composition | :flow,
          optional(:policy) => definition_ref(),
          optional(:model_ref) => definition_ref() | nil
        }
  @typedoc candidate_fields: [:handoff_policies]
  @type agent_entry :: %{
          kind: :agent,
          agent: ExAgent.t(),
          binding: map(),
          tools: %{String.t() => Tool.t()},
          handoff_policies: %{String.t() => definition_ref()}
        }
  @typedoc stability: :candidate
  @type workflow_entry :: %{
          kind: :composition | :flow,
          workflow: Composition.t() | Flow.t(),
          binding: map(),
          handoff_policies: %{}
        }
  @type entry :: agent_entry() | workflow_entry()

  @doc validated_options: {@fingerprint_options, @fingerprint_required}
  @doc """
  Derive a versioned definition reference for a durable agent.

  Supply `:id`, `:agent`, the `:policy` and `:model_ref` references, and the
  `:model_codec` used by the continuation. Pass the turn's `:permissions`
  and optional `:rehydrate_tools` when they are configured.

  The version hashes a canonical JSON description of the declared inventory
  (including capability tools), output, handoffs, agent name, model settings,
  rate limiter, usage limits, step and retry limits, tool timeout, retention
  limits, policy, model binding and codec. Model settings use JSON-portable
  data. Functions contribute their module, name and arity. Keep the
  versioned policy or model reference current for behavior changes inside the
  same function, including changes to captured values. The fingerprint does
  not call tools, output functions or the codec, or send model requests.

      codec = ExAgent.Models.ReqLLM.codec()
      policy = %{"id" => "review-policy", "version" => "1"}
      model = %{"id" => "review-model", "version" => "1"}
      ExAgent.Catalog.fingerprint(id: "review", agent: agent, policy: policy,
        model_ref: model, model_codec: codec)
  """
  @spec fingerprint(keyword()) :: {:ok, definition_ref()} | {:error, term()}
  def fingerprint(opts) do
    label = "Catalog.fingerprint"
    opts = Options.validate!(opts, label, @fingerprint_options, @fingerprint_required)

    Options.check!(Record.text?(opts[:id]), label, :id, "a definition identifier")
    Options.check!(is_struct(opts[:agent], ExAgent), label, :agent, "an ExAgent definition")

    for key <- [:policy, :model_ref] do
      Options.check!(Record.reference?(opts[key]), label, key, "a versioned reference")
    end

    Options.check!(valid_codec?(opts[:model_codec]), label, :model_codec, "a model codec")

    Options.check!(
      is_nil(opts[:permissions]) or is_struct(opts[:permissions], Permissions),
      label,
      :permissions,
      "an ExAgent.Permissions policy or nil"
    )

    Options.check!(
      is_nil(opts[:rehydrate_tools]) or is_function(opts[:rehydrate_tools], 1),
      label,
      :rehydrate_tools,
      "a function of arity 1 or nil"
    )

    agent = ExAgent.Run.Config.definition!(opts[:agent])
    ExAgent.Run.Config.nested_output_policies!(agent)
    Fingerprint.reference(agent, Map.new(opts))
  end

  @doc candidate_variants: [:workflow_entries]
  @doc """
  Build a catalogue from `{reference, agent, binding, tools}` entries.
  The shorthand `{reference, agent, binding}` uses the agent's declared tools.
  Each definition reference must be unique. The binding contains the matching
  `:definition`, `:policy`, `:model_ref` and `:model_codec`, and may include
  `:rehydrate_tools` and `:max_checkpoint_bytes`. Supply run IDs, Store scopes
  and execution options to the operation using the catalogue.

  The separately indexed tools are for host lookups such as write
  reconciliation. The agent still runs with its own definition and bindings.
  A Composition or Flow root can use `{reference, workflow, binding}`
  with its definition and policy. Resolve it using the details from
  `Continuation.get/2` before calling the respective workflow's resume.
  """
  @spec new([
          {definition_ref(), ExAgent.t(), map()}
          | {definition_ref(), ExAgent.t(), map(), [Tool.t()]}
          | {definition_ref(), Composition.t() | Flow.t(), map()}
        ]) ::
          t()
  def new(entries) when is_list(entries) do
    entries =
      Enum.reduce(entries, %{}, fn definition, entries ->
        {ref, entry} = entry!(definition)

        Options.check!(
          !Map.has_key?(entries, ref),
          "Catalog.new",
          :definition,
          "a unique reference"
        )

        Map.put(entries, ref, entry)
      end)

    %__MODULE__{entries: entries}
  end

  def new(_), do: Options.invalid!("Catalog.new", :entries, "a list of versioned definitions")

  @doc """
  Return `{:ok, catalogue}` when a host callback returns a catalogue and
  `:error` for other terms. Use `resolve/2` to check its saved definition
  and bindings.
  """
  @spec cast(term()) :: {:ok, t()} | :error
  def cast(%__MODULE__{} = catalog), do: {:ok, catalog}
  def cast(_), do: :error

  @doc candidate_variants: [:handoff_policies, :workflow_entries]
  @doc """
  Resolve an exact definition reference or the identity reported for a run
  or effect leaf. The lookup checks every supplied binding field and reports
  `{:definition_unavailable, ref}` for an absent version or
  `{:definition_incompatible, field}` for a mismatched binding. It does
  not run a model, tool, or codec.
  """
  @spec resolve(t(), definition_ref() | identity()) ::
          {:ok, entry()}
          | {:error,
             {:definition_unavailable, definition_ref()} | {:definition_incompatible, atom()}}
  def resolve(%__MODULE__{} = catalog, %{definition: ref} = identity) do
    with {:ok, entry} <- resolve(catalog, ref) do
      check_identity(entry, identity)
    end
  end

  def resolve(%__MODULE__{entries: entries}, ref) do
    case Map.fetch(entries, ref) do
      {:ok, entry} -> {:ok, entry}
      :error -> {:error, {:definition_unavailable, ref}}
    end
  end

  @doc false
  def identity(node) do
    %{definition: node["definition"], policy: node["policy"], model_ref: node["model_ref"]}
  end

  @doc false
  def record_identity(record) do
    execution = record["execution"]

    Map.put(
      identity(execution),
      :handoff_policies,
      HandoffJournal.policy_references(execution["progress"]["runtime"])
    )
  end

  @doc false
  def identity_data(entry) do
    entry.binding
    |> Map.take(@identity_keys)
    |> Map.put(:handoff_policies, entry.handoff_policies)
    |> Map.new(fn {key, value} -> {Atom.to_string(key), value} end)
  end

  @doc false
  def binding_field(reason) do
    case reason do
      :continuation_tools_changed -> :tools
      :continuation_tool_binding_changed -> :tools
      :continuation_model_binding_changed -> :model_ref
      :continuation_guardrail_policy_changed -> :policy
      :continuation_handoff_catalog_changed -> :handoff_policies
      :continuation_output_changed -> :output
      :continuation_definition_changed -> :definition
      _ -> nil
    end
  end

  @doc false
  @spec classify(result, t() | nil) ::
          result | {:error, ExAgent.RunError.t() | {:definition_incompatible, atom()}}
        when result: var
  def classify(result, nil), do: result

  def classify({:error, %ExAgent.RunError{reason: reason} = error}, %__MODULE__{}) do
    if field = binding_field(reason),
      do: {:error, %{error | reason: {:definition_incompatible, field}}},
      else: {:error, error}
  end

  def classify({:error, reason}, %__MODULE__{}) do
    if field = binding_field(reason),
      do: {:error, {:definition_incompatible, field}},
      else: {:error, reason}
  end

  def classify(result, %__MODULE__{}), do: result

  @doc false
  def check_identity(entry, identity) do
    available =
      Map.merge(entry.binding, %{handoff_policies: entry.handoff_policies, kind: entry.kind})

    mismatch =
      Enum.find([:kind, :policy, :model_ref, :handoff_policies], fn field ->
        Map.has_key?(identity, field) and available[field] !== identity[field]
      end)

    if mismatch, do: {:error, {:definition_incompatible, mismatch}}, else: {:ok, entry}
  end

  @doc false
  def matches?(binding, identity),
    do: Map.take(binding, @identity_keys) == Map.take(identity, @identity_keys)

  @doc false
  def binding(%{binding: binding}, runtime) do
    runtime
    |> Map.drop(@binding_keys -- [:max_checkpoint_bytes])
    |> Map.merge(binding, fn :max_checkpoint_bytes, runtime_limit, entry_limit ->
      min(runtime_limit, entry_limit)
    end)
  end

  @doc false
  def runtime_binding!(runtime) do
    Options.check!(
      is_non_struct_map(runtime) and
        not Enum.any?(
          @identity_keys ++ [:model_codec, :rehydrate_tools],
          &Map.has_key?(runtime, &1)
        ),
      "ExAgent.resume",
      :continuation,
      "runtime configuration with its binding supplied by the catalogue"
    )
  end

  defp entry!({ref, %ExAgent{} = agent, binding}), do: entry!({ref, agent, binding, agent.tools})

  defp entry!({ref, %{__struct__: module, id: id, version: version} = workflow, binding})
       when module in [Composition, Flow] do
    Options.check!(
      Record.reference?(ref) and ref == %{"id" => id, "version" => version} and
        Record.exact?(binding, [:definition, :policy]) and binding.definition == ref and
        Record.reference?(binding.policy),
      "Catalog.new",
      :binding,
      "the workflow's definition and policy references"
    )

    kind = if module == Flow, do: :flow, else: :composition

    Enum.each(workflow.steps, &check_structured_output!(&1.agent, kind))

    {ref,
     %{
       kind: kind,
       workflow: workflow,
       binding: Map.put(binding, :model_ref, nil),
       handoff_policies: %{}
     }}
  end

  defp entry!({ref, %ExAgent{} = agent, binding, tools}) do
    Options.check!(
      Record.reference?(ref) and valid_binding?(binding, ref),
      "Catalog.new",
      :binding,
      "matching versioned references and a model codec"
    )

    ExAgent.Run.Config.definition!(agent)
    ExAgent.Run.Config.nested_output_policies!(agent)

    Options.check!(
      is_list(tools) and Enum.all?(tools, &match?(%Tool{name: name} when is_binary(name), &1)) and
        length(Enum.uniq_by(tools, & &1.name)) == length(tools),
      "Catalog.new",
      :tools,
      "tools with unique names"
    )

    handoff_policies =
      case HandoffCatalog.bind(agent, binding) do
        {:ok, handoffs} ->
          HandoffJournal.policy_references(%{
            "handoff" => %{"guardrail_catalog" => handoffs[:policies]}
          })

        {:error, reason} ->
          Options.invalid!(
            "Catalog.new",
            :agent,
            "a durable handoff catalogue (#{inspect(reason)})"
          )
      end

    {ref,
     %{
       kind: :agent,
       agent: agent,
       binding: binding,
       tools: Map.new(tools, &{&1.name, &1}),
       handoff_policies: handoff_policies
     }}
  end

  defp entry!(_), do: Options.invalid!("Catalog.new", :entries, "a versioned definition entry")

  defp check_structured_output!(agent, frame) do
    case Capabilities.structured_output_tree(agent, frame) do
      :ok ->
        :ok

      {:error, reason} ->
        Options.invalid!("Catalog.new", :agent, "durable output (#{inspect(reason)})")
    end
  end

  defp valid_binding?(
         %{definition: ref, policy: policy, model_ref: model_ref, model_codec: codec} = binding,
         ref
       ) do
    Record.reference?(policy) and Record.reference?(model_ref) and valid_codec?(codec) and
      Enum.all?(Map.keys(binding), &(&1 in @binding_keys)) and
      (is_nil(binding[:rehydrate_tools]) or is_function(binding[:rehydrate_tools], 1)) and
      Map.get(binding, :max_checkpoint_bytes, Record.max_bytes()) in 1..Record.max_bytes()
  end

  defp valid_binding?(_, _), do: false

  defp valid_codec?(codec),
    do:
      Record.exact?(codec, [:dump, :load]) and is_function(codec.dump, 1) and
        is_function(codec.load, 2)
end
