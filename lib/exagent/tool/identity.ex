defmodule ExAgent.Tool.Identity do
  @moduledoc false

  def name(%{name: name}) when is_binary(name), do: name
  def name(_), do: "unknown_tool"

  # This is an observation reference scoped to a run. Journals and model
  # messages still need the original provider ID, including after a restore.
  def call_ref(run_id, call_id) when is_binary(run_id) and is_binary(call_id) do
    digest = :crypto.hash(:sha256, :erlang.term_to_binary({run_id, call_id}))
    "call_" <> Base.url_encode64(digest, padding: false)
  end

  def call_ref(_, _), do: nil

  def call_ref?(ref) when is_binary(ref) and byte_size(ref) == 48,
    do: Regex.match?(~r/\Acall_[A-Za-z0-9_-]{43}\z/, ref)

  def call_ref?(_), do: false
end
