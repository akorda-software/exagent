defmodule ExAgent.MCP.Server.Exchange do
  @moduledoc false
  alias ExAgent.Retention

  # The HTTP process samples this counter. Slow readers cannot build up a
  # mailbox of events or retain tool data, prompts or model output.
  def progress(nil), do: nil
  def progress(token), do: {token, :atomics.new(1, [])}

  def valid_token?(%{"progressToken" => token}, limit) when is_binary(token) or is_integer(token),
    do: Retention.bytes(notification({token, nil}, Retention.max_measurement())) <= limit

  def valid_token?(meta, _) when is_map(meta), do: not Map.has_key?(meta, "progressToken")
  def valid_token?(_, _), do: false

  # June clients advertise an empty object. A newer client can negotiate June
  # while still declaring only the URL mode, which cannot serve a boolean form.
  def form?(%{"form" => form}) when is_map(form), do: true
  def form?(cap) when is_map(cap) and map_size(cap) == 0, do: true
  def form?(_), do: false
  def advance(nil), do: :ok
  def advance({_, counter}), do: :atomics.add(counter, 1, 1)
  def count({_, counter}), do: :atomics.get(counter, 1)

  def notification({token, _}, count) do
    %{
      "jsonrpc" => "2.0",
      "method" => "notifications/progress",
      "params" => %{"progressToken" => token, "progress" => count}
    }
  end

  def sink(nil), do: nil

  def sink(progress) do
    fn
      %{type: type} when type in [:run_step_started, :tool_data] -> advance(progress)
      _ -> :ok
    end
  end

  def approval(false, _, _, _), do: :ask

  def approval(true, false, _, _),
    do: {:deny, "Human approval requires a client with elicitation capability."}

  def approval(true, true, nil, _), do: {:deny, "Human approval requires an SSE request."}

  def approval(true, true, _, owner),
    do: fn name, args, limit ->
      id = Base.url_encode64(:crypto.strong_rand_bytes(24), padding: false)

      msg = %{
        "jsonrpc" => "2.0",
        "id" => id,
        "method" => "elicitation/create",
        "params" => approval_form(name, args)
      }

      if Retention.bytes(msg) <= limit do
        GenServer.call(owner, {:elicit, msg}, :infinity)
      else
        {:deny, "Approval request exceeds the payload limit."}
      end
    end

  def approval_form(name, args) do
    %{
      "message" =>
        "Approve one call to #{Jason.encode!(name)} with arguments #{Jason.encode!(args, maps: :strict)}?",
      "requestedSchema" => %{
        "type" => "object",
        "properties" => %{"approve" => %{"type" => "boolean", "title" => "Approve this call"}},
        "required" => ["approve"]
      }
    }
  end

  def decision(%{"result" => %{"action" => "accept", "content" => %{"approve" => true}}} = msg)
      when not is_map_key(msg, "error"), do: :allow

  def decision(_), do: {:deny, "Human approval was not granted."}
end
