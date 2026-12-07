defmodule ExAgent.Models.ReqLLM.ModelSpec do
  @moduledoc false

  @local_chat_providers [:ollama, :lmstudio, :vllm]

  # Direct Messages restrictions omitted by some llm_db entries. Explicit
  # catalogue values and host-supplied inline capabilities take precedence.
  @external_resource Path.expand("../../../../priv/anthropic-unforced-tools.txt", __DIR__)
  @unforced_tools @external_resource |> File.read!() |> String.split()

  def local_provider?(provider), do: provider in @local_chat_providers

  def forced_tool_choice?(model) do
    case get_in(model.capabilities || %{}, [:tools, :forced_choice]) do
      value when is_boolean(value) ->
        value

      _ ->
        model.provider != :anthropic or
          (model.provider_model_id || model.id) not in @unforced_tools
    end
  end

  def resolve(spec) do
    case resolve_local(spec) do
      :not_local -> ReqLLM.model(spec)
      result -> result
    end
  end

  def resolve_local(spec) do
    case local_reference(spec) do
      {provider, id} ->
        case LLMDB.model(provider, id) do
          {:ok, model} -> ReqLLM.model(model)
          {:error, :not_found} -> ReqLLM.model(%{provider: provider, id: id})
        end

      nil ->
        :not_local
    end
  end

  defp local_reference(spec) when is_binary(spec) do
    case String.split(spec, "@", parts: 2) do
      [id, suffix] ->
        # Stock prefers model@provider when the suffix names a registered provider.
        case registered_provider(suffix) do
          {:ok, provider} -> local_reference(provider, String.trim(id))
          _ -> catalogue_or_local_colon(spec)
        end

      [_] ->
        catalogue_or_local_colon(spec)
    end
  end

  defp local_reference({provider, id, _opts}), do: local_reference(provider, id)

  defp local_reference({provider, opts})
       when provider in @local_chat_providers and is_list(opts),
       do: local_reference(provider, opts[:id] || opts[:model])

  defp local_reference({provider, id}), do: local_reference(provider, id)
  defp local_reference(_), do: nil

  defp local_reference(provider, id)
       when provider in @local_chat_providers and is_binary(id) and id != "",
       do: {provider, id}

  defp local_reference(_, _), do: nil

  defp catalogue_or_local_colon(spec) do
    case LLMDB.parse(spec) do
      {:ok, {provider, id}} ->
        local_reference(provider, id)

      {:error, :unknown_provider} ->
        # Ollama and vLLM can be registered in ReqLLM with no entry in LLMDB.
        case String.split(spec, ":", parts: 2) do
          [prefix, id] ->
            provider =
              Enum.find(@local_chat_providers, &(Atom.to_string(&1) == String.trim(prefix)))

            local_reference(provider, String.trim(id))

          [_] ->
            nil
        end

      {:error, _} ->
        nil
    end
  end

  defp registered_provider(name) do
    provider = name |> String.trim() |> String.replace("-", "_") |> String.to_existing_atom()
    with {:ok, _} <- ReqLLM.provider(provider), do: {:ok, provider}
  rescue
    ArgumentError -> :error
  end
end
