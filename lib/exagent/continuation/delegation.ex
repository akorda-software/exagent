defmodule ExAgent.Continuation.Delegation do
  @moduledoc false
  alias ExAgent.Catalog
  alias ExAgent.Continuation.{Capabilities, Record}
  alias ExAgent.Continuation.Frame.Inventory

  @enforce_keys [:delegate, :prompt_arg, :options, :config]
  defstruct [:delegate, :prompt_arg, :options, :config]

  def new(delegate, prompt_arg, options, config),
    do: %__MODULE__{delegate: delegate, prompt_arg: prompt_arg, options: options, config: config}

  def descriptor_data(nil), do: {:ok, nil}

  def descriptor_data(%__MODULE__{config: config, prompt_arg: prompt_arg}) do
    with true <- is_map(config) and Record.text?(prompt_arg),
         true <- Enum.all?([:definition, :policy, :model_ref], &Record.reference?(config[&1])),
         %{dump: dump, load: load} <- config[:model_codec],
         true <- is_function(dump, 1) and is_function(load, 2) do
      {:ok,
       %{
         "descriptor_version" => 1,
         "prompt_arg" => prompt_arg,
         "definition" => config.definition,
         "policy" => config.policy,
         "model_ref" => config.model_ref
       }}
    else
      _ -> {:error, :invalid_delegation_descriptor}
    end
  end

  def descriptor_data(_), do: {:error, :invalid_delegation_descriptor}

  # Frame3 resolves static durable delegates directly. A builder can be
  # checked only after its parent supplies the call arguments.
  def check_agent(%ExAgent{} = agent, frame) do
    overflow =
      if is_nil(agent.context_overflow),
        do: :ok,
        else: Capabilities.check(:context_overflow, frame)

    guards = if frame == :agent_delegate, do: guardrail_boundary(agent, frame), else: :ok

    with :ok <- Capabilities.structured_output(agent, frame),
         :ok <- overflow,
         :ok <- guards,
         :ok <- Inventory.check_volatile_tools(agent.tools) do
      Enum.reduce_while(agent.tools, :ok, fn
        %{delegation: %__MODULE__{delegate: %ExAgent{} = child}}, :ok ->
          case check_agent(child, :agent_delegate) do
            :ok -> {:cont, :ok}
            error -> {:halt, error}
          end

        _, :ok ->
          {:cont, :ok}
      end)
    end
  end

  def resolve(%__MODULE__{} = descriptor, context, args) do
    with {:ok, _} <- descriptor_data(descriptor),
         %ExAgent{} = agent <- agent(descriptor.delegate, context, args),
         :ok <- ExAgent.Run.Handoff.check_durable(agent, :agent_delegate),
         %ExAgent{} <- ExAgent.Run.Config.leaf_definition!(agent),
         :ok <- check_agent(agent, :agent_delegate),
         prompt when is_binary(prompt) <- argument(args, descriptor.prompt_arg) do
      {:ok, agent, prompt, descriptor.options, descriptor.config}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_delegation_definition}
    end
  rescue
    _ -> {:error, :invalid_delegation_definition}
  catch
    _, _ -> {:error, :invalid_delegation_definition}
  end

  def catalog?(%Catalog{}), do: true

  def catalog?(entries) when is_list(entries) and length(entries) <= 255 do
    Enum.all?(entries, fn entry ->
      Record.exact?(entry, [:definition, :policy, :model_ref, :load]) and
        Enum.all?([:definition, :policy, :model_ref], &Record.reference?(entry[&1])) and
        is_function(entry.load, 2)
    end) and
      length(Enum.uniq_by(entries, &Map.take(&1, [:definition, :policy, :model_ref]))) ==
        length(entries)
  end

  def catalog?(_), do: false

  def lookup(entries, descriptor) do
    case descriptor_data(descriptor) do
      {:ok, data} -> catalog_entry(entries, Catalog.identity(data))
      _ -> {:error, :continuation_delegation_definition_missing}
    end
  end

  def available(entries, node, legacy_reason) do
    case catalog_entry(entries, Catalog.identity(node)) do
      {:ok, _} -> :ok
      {:error, :continuation_delegation_definition_missing} -> {:error, legacy_reason}
      {:error, _} = error -> error
    end
  end

  defp catalog_entry(entries, identity) do
    case Catalog.cast(entries) do
      {:ok, catalog} -> Catalog.resolve(catalog, identity)
      :error -> legacy_catalog_entry(entries, identity)
    end
  end

  defp legacy_catalog_entry(entries, identity) do
    case Enum.find(entries, fn entry -> Map.take(entry, Map.keys(identity)) === identity end) do
      nil -> {:error, :continuation_delegation_definition_missing}
      entry -> {:ok, entry}
    end
  end

  def resolve10(descriptor, entry, context, args, frame) do
    with {:ok, data} <- descriptor_data(descriptor),
         {:ok, %ExAgent{} = agent, opts, %{model_codec: codec} = codecs} <-
           load_entry(entry, context, args),
         :ok <- ExAgent.Run.Handoff.check_durable(agent, frame),
         :ok <- ExAgent.Run.Loop.check_structural_projection(agent, frame),
         %ExAgent{} <- ExAgent.Run.Config.leaf_definition!(agent),
         :ok <- ExAgent.Run.Output.structural_mode(agent, frame),
         :ok <- guardrail_boundary(agent, frame),
         true <- Record.exact?(codecs, [:model_codec]),
         true <-
           Record.exact?(codec, [:dump, :load]) and is_function(codec.dump, 1) and
             is_function(codec.load, 2),
         true <- leaf_options?(opts) and leaf_options?(descriptor.options),
         prompt when is_binary(prompt) <- argument(args, descriptor.prompt_arg),
         {:ok, options} <- restrict_options(descriptor.options, opts),
         :ok <- ExAgent.UsageLimits.validate(agent.usage_limits) do
      {:ok, agent, prompt, options, Map.put(Catalog.identity(data), :model_codec, codec)}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_delegation_definition}
    end
  rescue
    _ -> {:error, :invalid_delegation_definition}
  catch
    _, _ -> {:error, :invalid_delegation_definition}
  end

  defp load_entry(%{agent: agent, binding: binding}, _context, _args) do
    if is_nil(binding[:rehydrate_tools]) and is_nil(binding[:max_checkpoint_bytes]),
      do: {:ok, agent, [], Map.take(binding, [:model_codec])},
      else: {:error, :invalid_delegation_definition}
  end

  defp load_entry(entry, context, args) do
    if catalog?([entry]), do: entry.load.(context, args)
  end

  defp guardrail_boundary(agent, boundary) do
    agent.capabilities
    |> ExAgent.Run.Capabilities.guardrails!()
    |> Capabilities.guardrails(boundary)
  end

  # A loaded child takes the run/3 options of a durable leaf, under the same rules.
  defp leaf_options?(opts), do: ExAgent.Run.Config.leaf_options?(opts)

  defp restrict_options(original, current) do
    # Non-authority values are loader configuration; all authority is conjunctive.
    policies =
      for key <- [:permissions, :permission_floor], p = original[key], not is_nil(p), do: p

    opts = Keyword.merge(original, current)

    opts =
      Keyword.put(
        opts,
        :permission_floors,
        policies ++
          Keyword.get(original, :permission_floors, []) ++
          Keyword.get(current, :permission_floors, [])
      )

    opts =
      Enum.reduce(
        [:deadline, :max_concurrent_requests, :max_payload_bytes, :max_history_bytes],
        opts,
        fn key, opts ->
          case ExAgent.Continuation.Authority.minimum(original[key], current[key]) do
            nil -> opts
            value -> Keyword.put(opts, key, value)
          end
        end
      )

    with :ok <- ExAgent.ExecutionScope.validate_structural_options(opts), do: {:ok, opts}
  end

  defp agent(%ExAgent{} = agent, _, _), do: agent
  defp agent(builder, context, args) when is_function(builder, 2), do: builder.(context, args)

  defp argument(args, key) do
    Enum.find_value(args, fn
      {^key, value} -> value
      {name, value} when is_atom(name) -> if Atom.to_string(name) == key, do: value
      _ -> nil
    end)
  end
end
