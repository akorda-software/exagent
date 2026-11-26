defmodule ExAgent.Tool.Identity do
  @moduledoc false

  def name(%{name: name}) when is_binary(name), do: name
  def name(_), do: "unknown_tool"

  # The provider can reuse a call ID in another model request of the same run.
  def call_ref(run_id, request_id, call_id)
      when is_binary(run_id) and is_binary(request_id) and is_binary(call_id),
      do: reference("call_v2_", {run_id, request_id, call_id})

  def call_ref(_, _, _), do: nil

  # Historical evidence can lack a binding to a model request.
  def legacy_call_ref(run_id, call_id) when is_binary(run_id) and is_binary(call_id),
    do: reference("call_", {run_id, call_id})

  def legacy_call_ref(_, _), do: nil

  def call_ref?(ref) when is_binary(ref) and byte_size(ref) in [48, 51],
    do: Regex.match?(~r/\Acall_(?:v2_)?[A-Za-z0-9_-]{43}\z/, ref)

  def call_ref?(_), do: false

  defp reference(prefix, identity) do
    digest = :crypto.hash(:sha256, :erlang.term_to_binary(identity))
    prefix <> Base.url_encode64(digest, padding: false)
  end
end
