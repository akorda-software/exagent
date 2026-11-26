defmodule ExAgent.Continuation.HandoffCatalog do
  @moduledoc false

  alias ExAgent.{Handoff, Message, Model, UsageLimits}
  alias ExAgent.Continuation.{Frame, GuardrailEvidence, Record}
  alias ExAgent.Continuation.Capabilities, as: DurableCapabilities
  alias ExAgent.Run.{Capabilities, Loop}

  @changed {:error, :continuation_handoff_catalog_changed}

  def bind(%ExAgent{handoffs: []} = agent, _config) do
    with :ok <- ExAgent.Run.Handoff.check_durable(agent, :agent_delegate), do: {:ok, nil}
  end

  def bind(agent, config) do
    with :ok <- DurableCapabilities.check(:handoff, :agent) do
      if config[:rehydrate_tools],
        do: DurableCapabilities.reject(:handoff),
        else: definition(agent, [], config.policy)
    end
  rescue
    _ -> DurableCapabilities.reject(:handoff)
  catch
    _, _ -> DurableCapabilities.reject(:handoff)
  end

  def verify(agent, config, journal) do
    case bind(agent, config) do
      {:ok, catalog} ->
        cond do
          is_nil(journal) and not is_nil(catalog) ->
            @changed

          (get_in(catalog, [:policies]) || %{}) !== (journal["guardrail_catalog"] || %{}) ->
            {:error, :continuation_guardrail_policy_changed}

          get_in(catalog, [:fingerprint]) !== journal["catalog_hash"] ->
            @changed

          true ->
            {:ok, catalog}
        end

      {:error, _} when not is_nil(journal) ->
        @changed

      error ->
        error
    end
  end

  # A delegated run has its own restore semantics.
  defp definition(agent, path, policy) do
    with true <- length(path) <= 16,
         true <- is_nil(agent.context_overflow),
         true <- Enum.all?(agent.tools, &is_nil(&1.delegation)),
         {:ok, targets, policies} <- targets(agent.handoffs, path, policy),
         {:ok, tools} <- Frame.inventory(agent.tools),
         {:ok, output} <- Frame.output_fingerprint(Loop.parameters(agent, [])),
         {:ok, model} <- Model.continuation_binding(agent.model),
         {:ok, fingerprint} <-
           Record.digest(%{
             model: [model_identity(agent.model), model],
             name: agent.name,
             settings: Map.from_struct(agent.model_settings),
             instructions: Enum.map(agent.instructions, &instruction/1),
             output: output,
             output_implementation: Enum.map(ExAgent.Output.branches!(agent.output), &branch/1),
             output_validators: Enum.map(agent.output_validators, &callback/1),
             capabilities: Enum.map(agent.capabilities, &to_string(Capabilities.impl(&1))),
             rate_limiter: limiter_binding(agent.rate_limiter),
             usage: usage(agent.usage_limits),
             limits: [
               agent.max_steps,
               to_string(agent.on_max_steps),
               agent.tool_timeout,
               agent.max_payload_bytes,
               agent.max_history_bytes,
               agent.output_retries
             ],
             tools: Enum.map(agent.tools, &tool(&1, tools[&1.name])),
             handoffs: Enum.map(agent.handoffs, &targets[&1.id].fingerprint)
           }) do
      {:ok, %{fingerprint: fingerprint, targets: targets, policies: policies}}
    else
      _ -> DurableCapabilities.reject(:handoff)
    end
  end

  defp targets(entries, path, policy) do
    Enum.reduce_while(entries, {:ok, %{}, %{}}, fn entry, {:ok, targets, policies} ->
      route = path ++ [entry.id]

      with {:ok, child} <- definition(entry.agent, route, policy),
           {:ok, fingerprint} <- Record.digest(target_binding(entry, child.fingerprint)) do
        rules = Capabilities.guardrails!(entry.agent.capabilities)
        descriptor = GuardrailEvidence.destination(rules, entry.policy || policy)
        policies = Map.merge(policies, child.policies)

        policies =
          if descriptor, do: Map.put(policies, Enum.join(route, "/"), descriptor), else: policies

        target =
          Map.merge(child, %{
            fingerprint: fingerprint,
            entry: entry,
            rules: rules,
            guardrail_policy: descriptor
          })

        {:cont, {:ok, Map.put(targets, entry.id, target), policies}}
      else
        error -> {:halt, error}
      end
    end)
  end

  defp target_binding(entry, fingerprint) do
    binding = [
      entry.id,
      entry.description,
      entry.share_images,
      entry.max_history_bytes,
      fingerprint
    ]

    grants = Handoff.attachment_grants(entry)
    if map_size(grants) == 0, do: binding, else: binding ++ [grants]
  end

  defp usage(nil), do: nil

  defp usage(%UsageLimits{} = limits),
    do: Map.update!(Map.from_struct(limits), :accounting, &to_string/1)

  defp limiter_binding(nil), do: nil
  defp limiter_binding(name) when is_atom(name), do: Atom.to_string(name)

  defp limiter_binding({:via, Registry, {registry, key, _value}}),
    do: limiter_binding({:via, Registry, {registry, key}})

  defp limiter_binding(reference) do
    bytes = :erlang.term_to_binary(reference, [:deterministic, {:minor_version, 2}])
    ["reference", Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)]
  end

  defp model_identity(model) do
    # The durable catalog binds this profile projection. Discovery flags can grow independently.
    profile =
      model
      |> Model.profile()
      |> Map.from_struct()
      |> Map.take([
        :supports_tools,
        :supports_image_input,
        :supports_image_tool_results,
        :supports_json_schema_output,
        :accounting_quality
      ])
      |> Map.update!(:accounting_quality, &to_string/1)

    [to_string(model.__struct__), Model.system(model), Model.model_name(model), profile]
  end

  def validate_model(template, model) do
    if model_identity(template) === model_identity(model),
      do: :ok,
      else: {:error, :continuation_model_binding_changed}
  rescue
    _ -> {:error, :continuation_model_binding_changed}
  catch
    _, _ -> {:error, :continuation_model_binding_changed}
  end

  defp instruction(%Message.Part.System{content: text}), do: text
  defp instruction(fun), do: callback(fun)

  defp branch(branch) do
    module = if is_atom(branch.module), do: to_string(branch.module)
    [branch.name, module, callback(branch.function)]
  end

  defp tool(tool, fingerprint),
    do: [tool.name, fingerprint, tool.timeout, to_string(tool.concurrency), callback(tool.call)]

  # Executable handles and captured environments never enter the descriptor.
  # The host's versioned definition binds opaque configuration and code.
  defp callback(nil), do: nil
  defp callback({:pure, fun}), do: ["pure", callback(fun)]

  defp callback(fun) do
    info = Map.new(:erlang.fun_info(fun))
    uniq = if info[:new_uniq], do: Base.encode16(info.new_uniq, case: :lower)
    [to_string(info.module), to_string(info.name), info.arity, uniq]
  end
end
