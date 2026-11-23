defmodule ExAgent.RuntimeIdentity do
  @moduledoc false
  @prefix "exagent.scope.v1:"

  # Supervisors replay the child's start arguments on restart. Leave invalid
  # options intact so start_link can report malformed lists and duplicate IDs.
  def with_child_id(opts, key, prefix) do
    if Keyword.keyword?(opts) and Keyword.get_values(opts, key) in [[], [nil], [false]] do
      Keyword.put(opts, key, generate_id(prefix))
    else
      opts
    end
  end

  def generate_id(prefix), do: prefix <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)

  def validate(namespace, id) do
    cond do
      not (is_nil(namespace) or
               (is_binary(namespace) and namespace != "" and String.valid?(namespace))) ->
        {:error, :invalid_namespace}

      not is_binary(id) or not String.valid?(id) ->
        {:error, :invalid_runtime_id}

      is_nil(namespace) and reserved?(id) ->
        {:error, :reserved_runtime_id}

      true ->
        :ok
    end
  end

  def key(namespace, kind, id) when kind in [:agent, :session] do
    with :ok <- validate(namespace, id) do
      if is_nil(namespace) do
        {:ok, id}
      else
        {:ok,
         @prefix <>
           Base.url_encode64(Jason.encode!([namespace, Atom.to_string(kind), id]), padding: false)}
      end
    end
  end

  def decode(@prefix <> encoded = key) do
    with {:ok, json} <- Base.url_decode64(encoded, padding: false),
         {:ok, [namespace, kind, id]} <- Jason.decode(json),
         true <- is_binary(namespace) and namespace != "",
         kind when not is_nil(kind) <-
           Enum.find([:agent, :session], &(Atom.to_string(&1) == kind)),
         {:ok, ^key} <- key(namespace, kind, id) do
      {:ok, {namespace, kind, id}}
    else
      _ -> {:error, :invalid_scoped_identity}
    end
  end

  def decode(_), do: {:error, :invalid_scoped_identity}

  # The v1 JSON key starts with [<encoded namespace>," before the kind.
  # Encode only whole triples: a partial Base64 group depends on the next byte.
  # The final comma and quote leave the namespace's closing quote in every prefix.
  def namespace_prefix(nil), do: nil

  def namespace_prefix(namespace) when is_binary(namespace) do
    json = "[" <> Jason.encode!(namespace) <> ",\""
    size = byte_size(json) - rem(byte_size(json), 3)
    @prefix <> Base.url_encode64(binary_part(json, 0, size), padding: false)
  end

  @doc false
  def reserved_prefix, do: @prefix

  def reserved?(id) when is_binary(id), do: String.starts_with?(id, @prefix)
  def reserved?(_), do: false
end
