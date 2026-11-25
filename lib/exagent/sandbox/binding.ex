defmodule ExAgent.Sandbox.Binding do
  @moduledoc false
  alias ExAgent.Continuation.Record

  @actions ~w(execute start read capture)

  def new(action, target_hash) do
    %{
      "binding_version" => 1,
      "adapter" => "sandbox",
      "action" => action,
      "target_hash" => target_hash
    }
  end

  def valid?(data) do
    Record.exact?(data, ~w(binding_version adapter action target_hash)) and
      data["binding_version"] === 1 and data["adapter"] === "sandbox" and
      data["action"] in @actions and hash?(data["target_hash"])
  end

  def effect?(%{"adapter" => "sandbox", "action" => action}), do: action in ~w(execute start)
  def effect?(_), do: false

  def operation_id?(id), do: is_binary(id) and Regex.match?(~r/\Atool-[0-9a-f]{64}\z/, id)

  defp hash?(value), do: is_binary(value) and Regex.match?(~r/\A[0-9a-f]{64}\z/, value)
end
