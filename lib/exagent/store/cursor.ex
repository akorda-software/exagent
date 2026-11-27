defmodule ExAgent.Store.Cursor do
  @moduledoc false

  alias ExAgent.Options

  @options [limit: 50, after: nil]
  @moduledoc validated_option_keys: @options

  def options!(opts, label, filters \\ []) do
    opts = Options.validate!(opts, label, @options ++ filters)
    Options.check!(is_integer(opts[:limit]) and opts[:limit] in 1..100, label, :limit, "1..100")

    Options.check!(
      is_nil(opts[:after]) or is_binary(opts[:after]),
      label,
      :after,
      "a cursor or nil"
    )

    opts
  end

  def encode(nil, _, _, _), do: nil

  def encode(position, store, namespace, query) do
    Base.url_encode64(digest(position, store, namespace, query) <> position, padding: false)
  end

  def decode(nil, _, _, _), do: {:ok, nil}

  def decode(cursor, store, namespace, query) do
    with {:ok, <<digest::binary-size(32), position::binary>>} <-
           Base.url_decode64(cursor, padding: false),
         true <- digest == digest(position, store, namespace, query) do
      {:ok, position}
    else
      _ -> {:error, :invalid_scan}
    end
  end

  defp digest(position, store, namespace, query) do
    :crypto.hash(
      :sha256,
      :erlang.term_to_binary({query, store, namespace, position}, [:deterministic])
    )
  end
end
