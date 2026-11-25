defmodule ExAgent.Continuation.HandoffCatalog do
  @moduledoc false

  alias ExAgent.{Message, Model, UsageLimits}
  alias ExAgent.Continuation.{Frame, Record}
  alias ExAgent.Run.{Capabilities, Loop}

  @unsupported {:error, {:unsupported, :continuation_handoff}}

  def bind(%ExAgent{handoffs: []} = agent, _config) do
    with :ok <- ExAgent.Run.Handoff.check_durable(agent), do: {:ok, nil}
  end

  def bind(agent, config) do
    if config[:rehydrate_tools], do: @unsupported, else: definition(agent, 0)
  rescue
    _ -> @unsupported
  catch
    _, _ -> @unsupported
  end

  def verify(agent, config, journal) do
    case bind(agent, config) do
      {:ok, catalog} ->
        if get_in(catalog, [:fingerprint]) === journal["catalog_hash"],
          do: {:ok, catalog},
          else: {:error, :continuation_handoff_catalog_changed}

      {:error, _} when not is_nil(journal) ->
        {:error, :continuation_handoff_catalog_changed}

      error ->
        error
    end
  end

  # A delegated run has its own restore semantics. A target's input guard
  # cannot be recovered if its callback runs before a lost transition ACK.
  defp definition(agent, depth) do
    with true <- depth <= 16,
         true <- is_nil(agent.context_overflow),
         true <- Enum.all?(agent.tools, &is_nil(&1.delegation)),
         true <- depth == 0 or Capabilities.guardrails!(agent.capabilities) == [],
         {:ok, targets} <- targets(agent.handoffs, depth),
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
             rate_limiter: agent.rate_limiter && to_string(agent.rate_limiter),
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
      {:ok, %{fingerprint: fingerprint, targets: targets}}
    else
      _ -> @unsupported
    end
  end

  defp targets(entries, depth) do
    Enum.reduce_while(entries, {:ok, %{}}, fn entry, {:ok, targets} ->
      with {:ok, child} <- definition(entry.agent, depth + 1),
           {:ok, fingerprint} <-
             Record.digest([
               entry.id,
               entry.description,
               entry.share_images,
               entry.max_history_bytes,
               child.fingerprint
             ]) do
        target = %{child | fingerprint: fingerprint}
        {:cont, {:ok, Map.put(targets, entry.id, Map.put(target, :entry, entry))}}
      else
        error -> {:halt, error}
      end
    end)
  end

  defp usage(nil), do: nil

  defp usage(%UsageLimits{} = limits),
    do: Map.update!(Map.from_struct(limits), :accounting, &to_string/1)

  defp model_identity(model) do
    profile =
      Map.update!(Map.from_struct(Model.profile(model)), :accounting_quality, &to_string/1)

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

  defp callback(fun) do
    info = Map.new(:erlang.fun_info(fun))
    uniq = if info[:new_uniq], do: Base.encode16(info.new_uniq, case: :lower)
    [to_string(info.module), to_string(info.name), info.arity, uniq]
  end
end
