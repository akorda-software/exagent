defmodule ExAgent.Chat.AGUI.Input do
  @moduledoc stability: :candidate
  @moduledoc """
  Decode an AG-UI 1.0 run request into a prompt or C7 commands.

  **Stability — Candidate.**

  Authenticate the request and authorize the conversation before decoding.
  The second argument is a host-owned map with the expected `:thread_id` and
  fresh wire `:run_id`. To resume, also pass `:resume` with `:id` (the Server's
  conversation ID), `:namespace`, `:record_id`, `:revision` and `:pending`.
  Bind this data to the paused attempt on the authorized thread and read
  the full inbox from `ExAgent.Server.pending/1`. Every item must match the
  supplied scope and revision. Send one answer per approval, input request
  and deferral for a declared frontend tool. Timers and other external
  deferrals stay in the inbox for the host or Recovery to resolve.

  A new run returns `message: %{id: id, text: text}` from the final user message.
  A resume returns `message: nil` and ordered commands:

    * `{:decide, request, decision}` for approval payloads
      `%{"approved" => boolean}`. Approval can include `"editedArgs"` as a
      full replacement. Denial can include a short `"reason"`.
    * `{:input, call, supplied}` for MCP forms keyed by request ID or
      input values `%{"result" => value}`. Frontend tool receipts use
      `%{"result" => value}` or `%{"error" => value}`.

  Cancellation denies an approval or closes an input request locally.
  An external effect requires a result receipt. The host applies
  commands with `ExAgent.Server.decide/4` and `ExAgent.Server.supply_result/4`
  under its own authorizer, keeping the original items for retries. Resume
  with the exact ready reference when the inbox has settled.

  Wire history before the last message is discarded. A resumed run uses the
  Server's history and can discard a final reasoning message as well.
  `:allow` optionally maps `:state` and `:forwarded_props` to
  lists of permitted string keys, and `:context` to permitted descriptions.
  Selected values are returned under `:client` for application use.
  Request data never supplies actor identity or run options.

  Pass host-declared `frontend_tool/1` values in `:frontend_tools` to offer
  them by name. The result's `:tools` holds those host definitions. They
  leave an external deferral in C7. The application handles the work and
  authorizes its receipt after the confirmed interruption.
  """

  alias ExAgent.{Options, Retention, Tool}
  alias ExAgent.Continuation.{Approval, ApprovalRequest, DeferredCall}
  alias ExAgent.MCP.Input, as: MCPInput

  @max_id_bytes 256
  @max_text_bytes 65_536
  @max_messages 512
  @max_items 32
  @max_depth 16
  @frontend_meta %{"agui_frontend" => 1}

  @type command ::
          {:decide, ApprovalRequest.t(), ExAgent.Permissions.decision()}
          | {:input, DeferredCall.t(), ExAgent.Continuation.supplied()}

  @doc "Declare a host-owned frontend tool that waits for a C7 result."
  @spec frontend_tool(keyword()) :: Tool.t()
  def frontend_tool(opts) do
    required = [:name, :description, :parameters_json_schema]

    opts =
      Options.validate!(
        opts,
        "Chat.AGUI.Input.frontend_tool",
        [:result_schema | required],
        required
      )

    Tool.new(opts ++ [call: &defer_frontend/1, takes_ctx: false, requires_deferral: true])
  end

  defp defer_frontend(_args), do: {:defer, @frontend_meta, kind: :external}

  @doc "Decode a JSON object with string keys against an authorized host binding."
  @spec decode(map(), map()) :: {:ok, map()} | {:error, atom()}
  def decode(
        %{"threadId" => thread, "runId" => run, "messages" => messages} = input,
        %{thread_id: thread, run_id: run} = binding
      ) do
    frontend = Map.get(binding, :frontend_tools, [])

    with true <- id?(thread) and id?(run),
         :ok <- frontend_list(frontend),
         {:ok, last} <- last(messages, @max_messages),
         {:ok, commands} <- commands(Map.get(input, "resume", []), binding, frontend),
         {:ok, message} <- message(last, commands),
         {:ok, tools} <- tools(Map.get(input, "tools", []), frontend),
         {:ok, client} <- client_data(input, Map.get(binding, :allow, %{})) do
      {:ok,
       %{
         thread_id: thread,
         run_id: run,
         message: message,
         commands: commands,
         tools: tools,
         client: Retention.detach_slices(client)
       }}
    else
      false -> {:error, :invalid_identity}
      {:error, _} = error -> error
    end
  end

  def decode(%{"threadId" => _, "runId" => _, "messages" => _}, _),
    do: {:error, :invalid_identity}

  def decode(_, _), do: {:error, :invalid_run_input}

  defp last(items, limit, last \\ :empty)
  defp last([], _limit, last), do: {:ok, last}
  defp last([item | rest], limit, _last) when limit > 0, do: last(rest, limit - 1, item)
  defp last(_, _, _), do: {:error, :invalid_messages}

  defp message(%{"role" => "user", "id" => id, "content" => content}, commands) do
    with true <- id?(id), {:ok, text} <- prompt_text(content) do
      {:ok, if(commands == [], do: Retention.detach_slices(%{id: id, text: text}))}
    else
      _ -> {:error, :invalid_message}
    end
  end

  defp message(:empty, [_ | _]), do: {:ok, nil}
  defp message(%{"role" => "reasoning"}, [_ | _]), do: {:ok, nil}

  defp message(%{"role" => "assistant", "id" => id} = message, [_ | _]) do
    tail = Map.take(message, ["content", "toolCalls"])

    if id?(id) and json?(tail) and
         (not Map.has_key?(tail, "content") or is_binary(tail["content"])) and
         (not Map.has_key?(tail, "toolCalls") or is_list(tail["toolCalls"])),
       do: {:ok, nil},
       else: {:error, :invalid_message}
  end

  defp message(%{"role" => "tool", "id" => id, "toolCallId" => ref, "content" => content}, [_ | _]) do
    if id?(id) and id?(ref) and text?(content, @max_text_bytes),
      do: {:ok, nil},
      else: {:error, :invalid_message}
  end

  defp message(_, _), do: {:error, :invalid_message}

  defp prompt_text(text) when is_binary(text) do
    if text?(text, @max_text_bytes) and String.trim(text) != "",
      do: {:ok, text},
      else: :error
  end

  defp prompt_text([_ | _] = parts) do
    with {:ok, _} <- last(parts, @max_items),
         {:ok, texts} <-
           collect(parts, fn
             %{"type" => "text", "text" => text} when is_binary(text) ->
               if text?(text, @max_text_bytes), do: {:ok, text}, else: :error

             _ ->
               :error
           end),
         true <- IO.iodata_length(texts) <= @max_text_bytes do
      texts |> IO.iodata_to_binary() |> prompt_text()
    else
      _ -> :error
    end
  end

  defp prompt_text(_), do: :error

  defp commands([], binding, _frontend) do
    if is_nil(binding[:resume]), do: {:ok, []}, else: {:error, :invalid_resume}
  end

  defp commands(wire, %{resume: %{pending: pending} = scope}, frontend) do
    with {:ok, _} <- last(wire, @max_items),
         {:ok, _} <- last(pending, @max_items),
         {:ok, pairs} <- collect(pending, &pending_item(&1, scope)),
         all <- Map.new(pairs),
         true <- map_size(all) == length(pairs),
         inbox <- Map.filter(all, fn {_, item} -> client_answer?(item, frontend) end),
         true <- length(wire) == map_size(inbox),
         {:ok, ids} <- collect(wire, &interrupt_id/1),
         true <- MapSet.new(ids) == MapSet.new(Map.keys(inbox)),
         {:ok, commands} <- collect(wire, &command(&1, inbox, frontend)) do
      {:ok, commands}
    else
      _ -> {:error, :invalid_resume}
    end
  end

  defp commands(_, _, _), do: {:error, :invalid_resume}

  defp pending_item(
         %module{id: id, namespace: ns, record_id: record, revision: revision} = item,
         %{id: id, namespace: ns, record_id: record, revision: revision}
       )
       when module == ApprovalRequest or
              (module == DeferredCall and item.kind in [:input, :external, :timer]) do
    key = if module == ApprovalRequest, do: item.approval_id, else: item.deferral_id
    if id?(key), do: {:ok, {key, item}}, else: :error
  end

  defp pending_item(_, _), do: :error

  defp client_answer?(%ApprovalRequest{}, _), do: true
  defp client_answer?(%DeferredCall{kind: :input}, _), do: true

  defp client_answer?(
         %DeferredCall{kind: :external, meta: @frontend_meta, tool_name: name},
         frontend
       ),
       do: match?({:ok, _}, frontend_tool(frontend, name))

  defp client_answer?(_, _), do: false

  defp interrupt_id(%{"interruptId" => id, "status" => status})
       when status in ["resolved", "cancelled"],
       do: if(id?(id), do: {:ok, id}, else: :error)

  defp interrupt_id(_), do: :error

  defp command(%{"interruptId" => id, "status" => status} = wire, inbox, frontend) do
    payload = wire["payload"]

    if json?(payload) do
      answer(Map.fetch!(inbox, id), status, Retention.detach_slices(payload), frontend)
    else
      :error
    end
  end

  defp answer(%ApprovalRequest{} = item, status, payload, _) do
    with {:ok, action, decision} <- decision(status, payload),
         true <- action in item.decisions,
         do: {:ok, {:decide, item, decision}}
  end

  defp answer(
         %DeferredCall{kind: :input, meta: %{"mcp_input_version" => 1}} = item,
         "resolved",
         payload,
         _
       ) do
    with true <- input_responses?(payload),
         {:ok, responses} <- MCPInput.answers(item.meta, payload),
         do: {:ok, {:input, item, {:input, responses}}}
  end

  defp answer(%DeferredCall{kind: :input} = item, "resolved", %{"result" => value} = payload, _)
       when map_size(payload) == 1,
       do: {:ok, {:input, item, {:succeeded, value}}}

  defp answer(%DeferredCall{kind: :input} = item, "cancelled", nil, _),
    do: {:ok, {:input, item, {:not_executed, "Input request cancelled."}}}

  defp answer(%DeferredCall{kind: :external, meta: meta} = item, "resolved", payload, frontend)
       when meta == @frontend_meta do
    with {:ok, _tool} <- frontend_tool(frontend, item.tool_name),
         {:ok, result} <- frontend_result(payload),
         do: {:ok, {:input, item, result}}
  end

  defp answer(_, _, _, _), do: :error

  defp input_responses?(payload) when is_map(payload) do
    Enum.all?(payload, fn
      {_, %{"action" => "accept", "content" => content} = response} ->
        map_size(response) == 2 and is_map(content)

      {_, %{"action" => action} = response} ->
        map_size(response) == 1 and action in ["decline", "cancel"]

      _ ->
        false
    end)
  end

  defp input_responses?(_), do: false

  defp decision("cancelled", nil), do: {:ok, :deny, :deny}

  defp decision("resolved", %{"approved" => true} = payload) when map_size(payload) == 1,
    do: {:ok, :approve, :approve}

  defp decision("resolved", %{"approved" => false} = payload) when map_size(payload) == 1,
    do: {:ok, :deny, :deny}

  defp decision("resolved", %{"approved" => true, "editedArgs" => args} = payload)
       when is_map(args) and map_size(payload) == 2,
       do: {:ok, :edit, {:approve, [args: args]}}

  defp decision("resolved", %{"approved" => false, "reason" => reason} = payload)
       when map_size(payload) == 2,
       do:
         if(Approval.message?(reason), do: {:ok, :deny, {:deny, [message: reason]}}, else: :error)

  defp decision(_, _), do: :error

  defp frontend_result(%{"result" => value} = payload) when map_size(payload) == 1,
    do: {:ok, {:succeeded, value}}

  defp frontend_result(%{"error" => value} = payload) when map_size(payload) == 1,
    do: {:ok, {:failed, value}}

  defp frontend_result(_), do: :error

  defp frontend_list(frontend) do
    case last(frontend, @max_items) do
      {:ok, _} -> :ok
      _ -> {:error, :invalid_frontend_tools}
    end
  end

  defp tools(wire, frontend) do
    with {:ok, _} <- last(wire, @max_items),
         {:ok, tools} <-
           collect(wire, fn
             %{"name" => name, "description" => description, "parameters" => parameters}
             when is_binary(description) and is_map(parameters) ->
               frontend_tool(frontend, name)

             _ ->
               :error
           end),
         true <- Enum.uniq_by(tools, & &1.name) == tools do
      {:ok, tools}
    else
      _ -> {:error, :invalid_frontend_tools}
    end
  end

  defp frontend_tool(frontend, name) do
    if id?(name) do
      case Enum.find(frontend, &match?(%Tool{name: ^name}, &1)) do
        %Tool{call: call, requires_deferral: true, takes_ctx: false} = tool ->
          if call == (&defer_frontend/1), do: {:ok, tool}, else: :error

        _ ->
          :error
      end
    end
  end

  defp client_data(input, allow) when is_map(allow) do
    selected = %{
      state: take_keys(input["state"], Map.get(allow, :state, [])),
      forwarded_props: take_keys(input["forwardedProps"], Map.get(allow, :forwarded_props, []))
    }

    with {:ok, context} <- context(input["context"], Map.get(allow, :context, [])),
         true <- Enum.all?(selected, fn {_, value} -> json?(value) end),
         true <- json?(context) do
      {:ok, Map.put(selected, :context, context)}
    else
      _ -> {:error, :invalid_client_data}
    end
  end

  defp client_data(_, _), do: {:error, :invalid_client_data}

  defp take_keys(value, keys) when is_map(value), do: Map.take(value, keys)
  defp take_keys(_, _), do: %{}

  defp context(nil, _), do: {:ok, []}
  defp context(_, []), do: {:ok, []}

  defp context(entries, allowed) do
    with {:ok, _} <- last(entries, @max_items) do
      selected =
        for %{"description" => description, "value" => value} <- entries,
            description in allowed and is_binary(value),
            do: %{"description" => description, "value" => value}

      {:ok, selected}
    end
  end

  defp collect(items, fun) do
    Enum.reduce_while(items, {:ok, []}, fn item, {:ok, acc} ->
      case fun.(item) do
        {:ok, result} -> {:cont, {:ok, [result | acc]}}
        _ -> {:halt, :error}
      end
    end)
    |> case do
      {:ok, reversed} -> {:ok, Enum.reverse(reversed)}
      :error -> :error
    end
  end

  defp id?(value), do: value != "" and text?(value, @max_id_bytes)

  defp text?(value, limit),
    do: is_binary(value) and byte_size(value) <= limit and String.valid?(value)

  defp json?(value), do: json_budget(value, @max_depth, @max_text_bytes) >= 0

  defp json_budget(_, depth, budget) when depth < 0 or budget <= 0, do: -1

  defp json_budget(value, _, budget) when is_binary(value),
    do: if(text?(value, budget - 1), do: budget - byte_size(value) - 1, else: -1)

  defp json_budget(value, _, budget) when is_nil(value) or is_boolean(value) or is_float(value),
    do: budget - 8

  defp json_budget(value, _, budget)
       when is_integer(value) and abs(value) <= 9_007_199_254_740_991,
       do: budget - 8

  defp json_budget(value, depth, budget) when is_map(value) and map_size(value) <= 128 do
    Enum.reduce_while(value, budget - 1, fn
      {key, value}, left when is_binary(key) ->
        left = json_budget(value, depth - 1, json_budget(key, depth - 1, left))
        if left >= 0, do: {:cont, left}, else: {:halt, -1}

      _, _ ->
        {:halt, -1}
    end)
  end

  defp json_budget(value, depth, budget) when is_list(value),
    do: json_list_budget(value, depth - 1, budget - 1)

  defp json_budget(_, _, _), do: -1

  defp json_list_budget([], _, budget), do: budget

  defp json_list_budget([item | rest], depth, budget) when budget > 0,
    do: json_list_budget(rest, depth, json_budget(item, depth, budget))

  defp json_list_budget(_, _, _), do: -1
end
