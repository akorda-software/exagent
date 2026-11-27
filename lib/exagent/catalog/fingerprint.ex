defmodule ExAgent.Catalog.Fingerprint do
  @moduledoc false

  alias ExAgent.{Message, Model, Output, Tool}
  alias ExAgent.Continuation.{Authority, Frame, GuardrailEvidence, HandoffCatalog, Record}
  alias ExAgent.Run.{Capabilities, Loop}

  def reference(agent, config), do: reference(agent, config, 2)

  # A schema-1 deployment lock can still contain a pre-settings fingerprint.
  def legacy_reference(agent, config), do: reference(agent, config, 1)

  defp reference(agent, config, version) do
    with {:ok, data} <- definition(agent, config.policy),
         {:ok, handoffs} <- HandoffCatalog.fingerprint(agent, config),
         {:ok, version} <-
           Record.digest([
             "exagent.catalog",
             version,
             root_definition(agent, data, version),
             handoffs,
             config.policy,
             config.model_ref,
             Authority.policy(config[:permissions]),
             callable(config.model_codec.dump),
             callable(config.model_codec.load),
             callable(config[:rehydrate_tools])
           ]) do
      {:ok, %{"id" => config.id, "version" => version}}
    end
  end

  defp root_definition(_agent, data, 1), do: data

  defp root_definition(agent, data, 2) do
    settings = HandoffCatalog.agent_settings(agent)

    settings =
      case agent.model_settings.timeout do
        :infinity -> put_in(settings, [:settings, :timeout], "infinity")
        _ -> settings
      end

    Map.merge(data, settings)
  end

  def definition(agent, policy) do
    with {:ok, tools} <- Frame.inventory(agent.tools),
         {:ok, output} <- Frame.output_descriptor(Loop.parameters(agent, [])),
         {:ok, binding} <- Model.continuation_binding(agent.model) do
      rules = Capabilities.guardrails!(agent.capabilities)

      {:ok,
       %{
         model: [
           to_string(agent.model.__struct__),
           Model.system(agent.model),
           Model.model_name(agent.model),
           binding
         ],
         tools: Enum.map(agent.tools, &tool(&1, tools[&1.name])),
         output: output,
         output_implementation: Enum.map(Output.branches!(agent.output), &branch/1),
         output_validators: Enum.map(agent.output_validators, &callable/1),
         instructions: Enum.map(agent.instructions, &instruction/1),
         guardrails: GuardrailEvidence.destination(rules, policy),
         guardrail_checks: Enum.map(rules, &callable(Map.get(&1, :check))),
         capabilities: Enum.map(agent.capabilities, &to_string(Capabilities.impl(&1)))
       }}
    end
  end

  defp tool(tool, hash) do
    [
      tool.name,
      hash,
      tool.timeout,
      tool.max_heap_bytes,
      to_string(tool.concurrency),
      callable(tool.call),
      callable(tool.reconcile)
    ]
  end

  defp branch(branch) do
    module = if is_atom(branch.module), do: to_string(branch.module)
    [branch.name, module, callable(branch.function)]
  end

  defp instruction(%Message.Part.System{content: text}), do: text
  defp instruction(fun), do: callable(fun)

  defp callable(nil), do: nil
  defp callable({:pure, fun}), do: ["pure", callable(fun)]

  defp callable(fun) do
    {:module, module} = Function.info(fun, :module)
    {:name, name} = Function.info(fun, :name)
    {:arity, arity} = Function.info(fun, :arity)
    [Atom.to_string(module), Atom.to_string(name), arity]
  end

  # The first generated chat catalog used an ETF descriptor. Reconstruct it
  # for the retained default definition while records still refer to that form.
  def legacy_generated_binding(id, agent, revision, codec) do
    with {:ok, binding} <- Model.continuation_binding(agent.model) do
      model_ref =
        legacy_ref(
          id <> "-model",
          {Model.system(agent.model), Model.model_name(agent.model), binding}
        )

      policy = %{"id" => id <> "-policy", "version" => revision}

      tools =
        Enum.map(agent.tools, fn tool ->
          {Tool.definition(tool),
           Map.take(tool, [
             :kind,
             :effect,
             :requires_approval,
             :requires_deferral,
             :takes_ctx,
             :execution_binding,
             :result_mode,
             :result_schema,
             :max_retries
           ])}
        end)

      instructions =
        Enum.map(agent.instructions, fn
          %Message.Part.System{content: content} ->
            content

          fun ->
            [module, name, arity] =
              Enum.map([:module, :name, :arity], &elem(Function.info(fun, &1), 1))

            {module, name, arity}
        end)

      definition = legacy_ref(id, {revision, policy, model_ref, tools, instructions})
      {:ok, %{definition: definition, policy: policy, model_ref: model_ref, model_codec: codec}}
    end
  end

  defp legacy_ref(id, data) do
    bytes = :erlang.term_to_binary(data, [:deterministic, {:minor_version, 2}])
    %{"id" => id, "version" => Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)}
  end
end
