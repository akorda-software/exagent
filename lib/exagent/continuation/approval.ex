defmodule ExAgent.Continuation.Approval do
  @moduledoc false
  alias ExAgent.Permissions
  alias ExAgent.Continuation.Record
  alias ExAgent.Store.Format
  alias ExAgent.Tool.JSON

  @binding ~w(approval_version id run_id call_id tool_name args schema_hash definition policy requested_revision)
  @outcome ~w(payload_hash decision)

  @default_denial "The reviewer denied this tool call."
  @max_message_bytes 4096
  @version 2

  def new(attributes) do
    with {:ok, attributes} when is_map(attributes) <- JSON.normalize(attributes),
         binding =
           attributes
           |> Map.put_new("permission_rule", nil)
           |> Map.put("approval_version", @version),
         true <- binding?(binding),
         {:ok, hash} <- Record.digest(binding) do
      {:ok, Map.merge(binding, %{"payload_hash" => hash, "decision" => nil})}
    else
      _ -> {:error, :invalid_approval}
    end
  end

  def bind_rule(attributes, nil), do: attributes
  def bind_rule(attributes, rule), do: Map.put(attributes, "permission_rule", rule)

  def matches_binding?(approval, attributes) do
    saved = Map.take(approval, ~w(approval_version requested_revision permission_rule))

    with {:ok, binding} <- JSON.normalize(Map.merge(attributes, saved)),
         true <- binding?(binding) do
      Record.digest(binding) == {:ok, approval["payload_hash"]}
    else
      _ -> false
    end
  end

  def valid?(approval) when is_map(approval) do
    keys = binding_keys(approval)
    binding = Map.take(approval, keys)

    Record.exact?(approval, keys ++ @outcome) and binding?(binding) and
      Record.digest(binding) == {:ok, approval["payload_hash"]} and
      decision?(approval["decision"])
  end

  def valid?(_), do: false

  def collection?(approvals) when is_map(approvals) and map_size(approvals) in 1..256,
    do: Enum.all?(approvals, fn {id, approval} -> valid?(approval) and approval["id"] == id end)

  def collection?(_), do: false

  def read_versions(approvals) when is_map(approvals) do
    Enum.reduce_while(approvals, :ok, fn
      {_, %{"approval_version" => version}}, :ok ->
        case Format.read_version(:approval, version, @version) do
          :ok -> {:cont, :ok}
          {:error, _} = error -> {:halt, error}
        end

      _, :ok ->
        {:cont, :ok}
    end)
  end

  def read_versions(_), do: :ok

  def pending_count(progress) do
    case Map.get(progress, "approvals", %{}) do
      approvals when is_map(approvals) ->
        Enum.count(approvals, fn {_, approval} ->
          is_map(approval) and is_nil(approval["decision"])
        end)

      _ ->
        0
    end
  end

  def approved?(approval), do: match?(%{"action" => "approve"}, approval["decision"])
  def denied?(approval), do: match?(%{"action" => "deny"}, approval["decision"])
  def decided?(approval), do: is_map(approval) and not is_nil(approval["decision"])

  # Arguments the reviewer approved: an edit replaces the model's arguments,
  # which stay bound by the approval's payload hash.
  def approved_args(%{"decision" => %{"action" => "approve", "args" => args}}), do: args
  def approved_args(approval), do: approval["args"]

  def edited?(approval), do: match?(%{"action" => "approve", "args" => _}, approval["decision"])

  def denial_message(%{"decision" => %{"action" => "deny", "message" => message}}), do: message
  def denial_message(_), do: @default_denial

  def message?(message),
    do:
      is_binary(message) and byte_size(message) in 1..@max_message_bytes and
        String.valid?(message)

  # A 3.0 decision adds edited `args`/`args_hash` or a denial `message`; 2.x
  # readers accept only the plain three keys and reject these exactly.
  def decision(action, actor_id, at, extra \\ %{})

  def decision("approve", actor_id, at, %{"args" => args}) do
    with {:ok, hash} <- Record.digest(args),
         do:
           {:ok,
            %{
              "action" => "approve",
              "actor_id" => actor_id,
              "at" => at,
              "args" => args,
              "args_hash" => hash
            }}
  end

  def decision("deny", actor_id, at, %{"message" => message}),
    do: {:ok, %{"action" => "deny", "actor_id" => actor_id, "at" => at, "message" => message}}

  def decision(action, actor_id, at, extra) when extra == %{},
    do: {:ok, %{"action" => action, "actor_id" => actor_id, "at" => at}}

  defp binding_keys(%{"approval_version" => @version}), do: ["permission_rule" | @binding]
  defp binding_keys(_), do: @binding

  defp binding?(b) do
    Record.exact?(b, binding_keys(b)) and rule_binding?(b) and
      Enum.all?(~w(id run_id call_id tool_name), &Record.text?(b[&1])) and
      is_map(b["args"]) and Record.reference?(b["definition"]) and
      Record.reference?(b["policy"]) and Record.positive?(b["requested_revision"]) and
      is_binary(b["schema_hash"]) and Regex.match?(~r/\A[0-9a-f]{64}\z/, b["schema_hash"])
  end

  defp rule_binding?(%{"approval_version" => 1}), do: true

  defp rule_binding?(%{"approval_version" => @version, "permission_rule" => rule}),
    do: is_nil(rule) or Permissions.rule_ref?(rule)

  defp rule_binding?(_), do: false

  defp decision?(nil), do: true

  defp decision?(%{"action" => "approve", "args" => args} = decision),
    do:
      Record.exact?(decision, ~w(action actor_id at args args_hash)) and is_map(args) and
        actor?(decision) and Record.digest(args) == {:ok, decision["args_hash"]}

  defp decision?(%{"action" => "deny", "message" => message} = decision),
    do:
      Record.exact?(decision, ~w(action actor_id at message)) and message?(message) and
        actor?(decision)

  defp decision?(decision),
    do:
      Record.exact?(decision, ~w(action actor_id at)) and
        decision["action"] in ~w(approve deny) and actor?(decision)

  defp actor?(decision),
    do: Record.text?(decision["actor_id"]) and Record.timestamp?(decision["at"])
end
