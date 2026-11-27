defmodule ExAgent.Store.Format do
  @moduledoc false

  alias ExAgent.Options
  alias ExAgent.Continuation.Record

  @initial 1
  @latest 1

  def initial, do: @initial
  def latest, do: @latest

  def change!(opts) do
    keys = [:from, :to, :actor]
    opts = Options.validate!(opts, "Store.finalize_format", keys, keys)

    Options.check!(known?(opts[:from]), "Store.finalize_format", :from, "a known level")

    Options.check!(
      known?(opts[:to]) and opts[:to] == opts[:from] + 1,
      "Store.finalize_format",
      :to,
      "the next level supported by this release"
    )

    Options.check!(Record.text?(opts[:actor]), "Store.finalize_format", :actor, "a bounded ID")
    Map.new(opts)
  end

  defp known?(level), do: is_integer(level) and level in @initial..@latest

  def finalized(%{from: level} = change, level, now), do: {:ok, Map.put(change, :at, now)}
  def finalized(_, level, _), do: {:error, {:format_level_conflict, level}}

  # A writer introducing a feature must check its level before it emits that feature.
  def writable(_feature, required, active) when required <= active, do: :ok

  def writable(feature, required, active),
    do: {:error, {:format_level_required, feature, required, active}}

  def readable(_feature, required, known) when required <= known, do: :ok

  def readable(feature, required, known),
    do: {:error, {:unsupported_store_format, feature, required, known}}

  # Individual codecs already have their own version numbers. For an unknown
  # revision the diagnostic can only report the minimum future Store level.
  def read_version(feature, version, latest_version)
      when is_integer(version) and version > latest_version,
      do: readable(feature, @latest + 1, @latest)

  def read_version(_, _, _), do: :ok
end
