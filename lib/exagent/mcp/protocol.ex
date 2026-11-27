defmodule ExAgent.MCP.Protocol do
  @moduledoc stability: :stable
  @moduledoc """
  Pure JSON-RPC 2.0 encoding and decoding for the Model Context Protocol.
  Use `ExAgent.MCP.Client` to discover and call tools.

  **Stability — Stable.**
  """

  alias ExAgent.Tool

  @type decoded ::
          {:response, id :: term(), result :: map()}
          | {:error_response, id :: term(),
             error :: map() | :invalid_jsonrpc | :duplicate_json_key}
          | {:ping, integer() | String.t()}
          | {:unsupported_request, integer() | String.t()}
          | {:invalid_request, integer() | String.t() | nil}
          | {:notification, method :: String.t(), params :: map()}
          | :ignore

  @version Mix.Project.config()[:version]

  @doc false
  # The ExAgent version reported as `clientInfo.version` in `initialize`.
  def client_version, do: @version

  @doc false
  def unconfirmed_effect_code, do: -32004

  # Stdio and the legacy HTTP Plug request the June revision. An unbound
  # client accepts a supported legacy revision; a bound client pins one.
  @http_protocol_version "2025-06-18"
  @stdio_protocol_versions [@http_protocol_version, "2025-03-26", "2024-11-05"]
  @legacy_http_versions ["2025-11-25", @http_protocol_version, "2025-03-26"]

  @doc false
  def stdio_protocol_version, do: hd(@stdio_protocol_versions)

  @doc false
  def stdio_protocol_versions, do: @stdio_protocol_versions

  @doc false
  def http_protocol_version, do: @http_protocol_version

  @doc false
  def legacy_http_versions, do: @legacy_http_versions

  @doc false
  def http_protocol_versions, do: [ExAgent.MCP.Modern.version() | @legacy_http_versions]

  @doc false
  def initialize_params?(params), do: match?({:ok, _}, handshake(params, "clientInfo"))

  @doc false
  # Shared `initialize` result check: `:invalid_initialize` for a malformed
  # result, `:unsupported_protocol_version` for a well-formed one in another revision.
  def initialize_result(params, accepted) do
    with {:ok, version} <- handshake(params, "serverInfo") do
      if version in accepted, do: {:ok, version}, else: {:error, :unsupported_protocol_version}
    end
  end

  defp handshake(%{"protocolVersion" => version, "capabilities" => caps} = params, key)
       when is_binary(version) and is_map(caps) do
    case params[key] do
      %{"name" => name, "version" => peer_version}
      when is_binary(name) and is_binary(peer_version) ->
        {:ok, version}

      _ ->
        {:error, :invalid_initialize}
    end
  end

  defp handshake(_, _), do: {:error, :invalid_initialize}

  @doc "Encode a JSON-RPC request (with an `id`) as a newline-terminated binary."
  @spec encode_request(term(), String.t(), map()) :: iodata()
  def encode_request(id, method, params) when is_binary(method) do
    Jason.encode_to_iodata!(
      %{
        "jsonrpc" => "2.0",
        "id" => id,
        "method" => method,
        "params" => params
      },
      maps: :strict
    ) ++
      "\n"
  end

  @doc "Encode a JSON-RPC notification (no `id`, no reply expected)."
  @spec encode_notification(String.t(), map()) :: iodata()
  def encode_notification(method, params) when is_binary(method) do
    Jason.encode_to_iodata!(%{"jsonrpc" => "2.0", "method" => method, "params" => params},
      maps: :strict
    ) ++ "\n"
  end

  @doc false
  def server_request_response(:ping, id), do: %{"jsonrpc" => "2.0", "id" => id, "result" => %{}}

  def server_request_response(:unsupported_request, id),
    do: %{
      "jsonrpc" => "2.0",
      "id" => id,
      "error" => %{"code" => -32601, "message" => "Method not found"}
    }

  def server_request_response(:invalid_request, id),
    do: %{
      "jsonrpc" => "2.0",
      "id" => id,
      "error" => %{"code" => -32600, "message" => "Invalid Request"}
    }

  @doc """
  Decode one complete JSON-RPC line.

    * a response with a `result` → `{:response, id, result}`
    * a response with an error object with integer `code` and string `message` → `{:error_response, id, error}`
    * a response with a malformed `error` or both members → `{:error_response, id, :invalid_jsonrpc}`
    * duplicate JSON keys in a response with a single valid ID → `{:error_response, id, :duplicate_json_key}`
    * a server ping request → `{:ping, id}`
    * another well-formed server request → `{:unsupported_request, id}`
    * a server request with non-object `params` or an invalid ID →
      `{:invalid_request, id}`. The ID is `nil` when it is unusable in MCP.
    * a JSON-RPC 2.0 notification with a string method and no `id` →
      `{:notification, method, params}`, with an object for `params` (default `%{}`)
    * a message with `method` and either response member → `:ignore`
    * anything unparseable / unrelated → `:ignore`
  """
  @spec decode(binary()) :: decoded()
  def decode(line) when is_binary(line) do
    line = String.trim(line)

    case Jason.decode(line, objects: :ordered_objects) do
      {:ok, value} ->
        case unique_objects(value) do
          {:ok, message} -> decode_message(message)
          {:error, :duplicate_json_key} -> duplicate_response(value)
        end

      {:error, _} ->
        :ignore
    end
  end

  defp decode_message(message) do
    case message do
      %{"method" => _} = message
      when is_map_key(message, "result") or is_map_key(message, "error") ->
        :ignore

      %{"jsonrpc" => "2.0", "method" => method, "id" => id} when is_binary(method) ->
        cond do
          not (is_integer(id) or (is_binary(id) and String.valid?(id))) ->
            {:invalid_request, nil}

          not is_map(Map.get(message, "params", %{})) or not String.valid?(method) ->
            {:invalid_request, id}

          method == "ping" ->
            {:ping, id}

          true ->
            {:unsupported_request, id}
        end

      %{"id" => id, "result" => _, "error" => _} when id != nil ->
        {:error_response, id, :invalid_jsonrpc}

      %{"jsonrpc" => "2.0", "id" => id, "result" => result} when id != nil and is_map(result) ->
        {:response, id, result}

      %{"jsonrpc" => "2.0", "id" => id, "error" => %{"code" => code, "message" => text} = error}
      when id != nil and is_integer(code) and is_binary(text) ->
        {:error_response, id, error}

      %{"id" => id}
      when id != nil and (is_map_key(message, "error") or is_map_key(message, "result")) ->
        {:error_response, id, :invalid_jsonrpc}

      %{"jsonrpc" => "2.0", "method" => method}
      when is_binary(method) and not is_map_key(message, "id") ->
        params = Map.get(message, "params", %{})

        if is_map(params) and String.valid?(method),
          do: {:notification, method, params},
          else: :ignore

      _ ->
        :ignore
    end
  end

  defp duplicate_response(%Jason.OrderedObject{values: pairs}) do
    # Server-initiated requests have their own ID space.
    ids = for {"id", id} <- pairs, do: id

    with [id] when is_integer(id) or is_binary(id) <- ids,
         false <- List.keymember?(pairs, "method", 0),
         true <- List.keymember?(pairs, "result", 0) or List.keymember?(pairs, "error", 0) do
      {:error_response, id, :duplicate_json_key}
    else
      _ -> :ignore
    end
  end

  defp duplicate_response(_), do: :ignore

  @doc false
  def unique_objects(%Jason.OrderedObject{values: pairs}) do
    if Tool.JSON.unique_keys?(pairs) do
      Enum.reduce_while(pairs, {:ok, %{}}, fn {key, value}, {:ok, acc} ->
        case unique_objects(value) do
          {:ok, value} -> {:cont, {:ok, Map.put(acc, key, value)}}
          error -> {:halt, error}
        end
      end)
    else
      {:error, :duplicate_json_key}
    end
  end

  def unique_objects(values) when is_list(values) do
    Enum.reduce_while(values, {:ok, []}, fn value, {:ok, acc} ->
      case unique_objects(value) do
        {:ok, value} -> {:cont, {:ok, [value | acc]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, values} -> {:ok, Enum.reverse(values)}
      error -> error
    end
  end

  def unique_objects(value), do: {:ok, value}

  @doc false
  def tasks_extension, do: "io.modelcontextprotocol/tasks"

  @doc false
  def tasks_advertised?(%{"capabilities" => %{"extensions" => extensions}})
      when is_map(extensions),
      do: is_map(extensions[tasks_extension()])

  def tasks_advertised?(_), do: false

  @doc false
  def task_id?(id) when is_binary(id) and byte_size(id) in 1..512, do: String.valid?(id)
  def task_id?(_), do: false

  @task_statuses ~w(working input_required completed cancelled failed)
  @task_fields ~w(taskId status createdAt lastUpdatedAt ttlMs pollIntervalMs)

  @doc false
  def created_task(%{"resultType" => "task"} = result), do: task_header(result)
  def created_task(_), do: {:error, :invalid_task_result}

  @doc false
  def task_state(%{"resultType" => "complete", "taskId" => id} = result, id) do
    with {:ok, task} <- task_header(result),
         {:ok, detail} <- task_detail(result) do
      {:ok, Map.merge(task, ExAgent.Retention.detach_slices(detail))}
    end
  end

  def task_state(_, _), do: {:error, :invalid_task_result}

  defp task_header(
         %{
           "taskId" => id,
           "status" => status,
           "createdAt" => created,
           "lastUpdatedAt" => updated,
           "ttlMs" => ttl
         } = result
       )
       when status in @task_statuses and is_binary(created) and is_binary(updated) and
              (is_nil(ttl) or (is_integer(ttl) and ttl >= 0)) do
    interval = Map.get(result, "pollIntervalMs", 0)

    if task_id?(id) and is_integer(interval) and interval >= 0 do
      {:ok, result |> Map.take(@task_fields) |> ExAgent.Retention.detach_slices()}
    else
      {:error, :invalid_task_result}
    end
  end

  defp task_header(_), do: {:error, :invalid_task_result}

  defp task_detail(%{"status" => "completed", "result" => result}) when is_map(result) do
    if Map.get(result, "resultType", "complete") == "complete",
      do: {:ok, %{"result" => result}},
      else: {:error, :invalid_task_result}
  end

  defp task_detail(%{"status" => "failed", "error" => %{"code" => code, "message" => message}})
       when is_integer(code) and is_binary(message),
       do: {:ok, %{"error" => %{"code" => code}}}

  defp task_detail(%{"status" => "input_required", "inputRequests" => input}) when is_map(input),
    do: {:ok, %{"inputRequests" => input}}

  defp task_detail(%{"status" => status}) when status in ["working", "cancelled"], do: {:ok, %{}}
  defp task_detail(_), do: {:error, :invalid_task_result}

  @doc false
  def task_cancel_ack(%{"resultType" => "complete"} = result) do
    if is_map(Map.get(result, "_meta", %{})) and Map.drop(result, ["resultType", "_meta"]) == %{},
      do: :ok,
      else: {:error, {:result_unconfirmed, :invalid_task_result}}
  end

  def task_cancel_ack(_), do: {:error, {:result_unconfirmed, :invalid_task_result}}

  @doc false
  def to_tool(spec, call_fun, execution_binding \\ :unbound, reconcile \\ nil)
      when is_function(call_fun, 2) or is_function(call_fun, 3) do
    name = spec["name"]
    schema = Map.get(spec, "inputSchema", %{type: "object", properties: %{}})
    result_schema = spec["outputSchema"]
    takes_ctx = is_function(call_fun, 3)

    call =
      if takes_ctx,
        do: fn ctx, args -> call_fun.(name, ctx, args) end,
        else: fn args -> call_fun.(name, args) end

    tool =
      Tool.new(
        name: name,
        description: spec["description"] || "MCP tool #{name}",
        parameters_json_schema: schema,
        result_schema: result_schema,
        effect: if(takes_ctx, do: :write, else: tool_effect(spec)),
        reconcile: reconcile,
        takes_ctx: takes_ctx,
        call: call
      )

    %{
      tool
      | execution_binding: if(is_nil(execution_binding), do: :unbound, else: execution_binding)
    }
  end

  # The other risk hints describe writes. They cannot certify a read or
  # authorize another write, and the host must vet the server's claims.
  defp tool_effect(%{"annotations" => %{"readOnlyHint" => true}}), do: :read
  defp tool_effect(_), do: :write

  @doc false
  def legacy_result_tool(
        %Tool{
          mcp_legacy_result: {schema, current, legacy, mode},
          result_mode: :json,
          call: current
        } = tool
      ) do
    %{
      tool
      | result_schema: if(tool.result_schema === schema, do: nil, else: tool.result_schema),
        result_mode: mode,
        call: legacy,
        mcp_input:
          case tool.mcp_input do
            {^current, input} -> {legacy, input}
            other -> other
          end,
        execution_binding: ExAgent.MCP.Binding.without_output_schema(tool.execution_binding),
        mcp_legacy_result: nil,
        prepared_result_validator: nil
    }
  end

  def legacy_result_tool(%Tool{}), do: nil

  @doc false
  def project_tool_result(%{"content" => content} = result, image?, modern?, validator)
      when is_list(content) do
    if Enum.all?(content, &block?/1) do
      case {Map.get(result, "isError", false), validator} do
        {false, validator} when not is_nil(validator) ->
          structured_result(result, validator)

        {true, validator} when not is_nil(validator) ->
          result_to_text(Map.delete(result, "structuredContent"))

        {flag, nil} when is_boolean(flag) ->
          legacy_result(result, image?, modern?)

        _ ->
          {:error, :invalid_tool_result}
      end
    else
      {:error, :invalid_tool_result}
    end
  end

  def project_tool_result(_, _, _, _), do: {:error, :invalid_tool_result}

  defp structured_result(%{"structuredContent" => value}, validator) when is_map(value),
    do: {:structured, ExAgent.Retention.detach_slices(value), validator}

  defp structured_result(%{"structuredContent" => _}, _),
    do: {:tool_result_schema_error, :invalid_structured_content}

  defp structured_result(_, _), do: {:tool_result_schema_error, :missing_structured_content}

  # Validation runs in the caller after the transport owner has matched the ID.
  @doc false
  def validate_tool_result({:structured, value, validator}) do
    case Tool.Validator.validate(value, validator) do
      {:ok, value} -> {:ok, value}
      {:error, _} -> {:tool_result_schema_error, :schema_mismatch}
    end
  end

  def validate_tool_result(reply), do: reply

  defp legacy_result(%{"content" => [], "structuredContent" => value} = result, _, true),
    do: text_result(result, fn -> Jason.encode!(value) end)

  defp legacy_result(result, true, _), do: image_result(result)
  defp legacy_result(result, false, _), do: result_to_text(result)

  defp block?(%{"type" => "text", "text" => text}), do: is_binary(text)

  defp block?(%{"type" => type, "data" => data} = block) when type in ["image", "audio"],
    do: is_binary(data) and is_binary(block["mimeType"])

  defp block?(%{"type" => "resource", "resource" => %{"uri" => uri} = resource}),
    do: is_binary(uri) and (is_binary(resource["text"]) or is_binary(resource["blob"]))

  defp block?(%{"type" => "resource_link", "uri" => uri}), do: is_binary(uri)
  defp block?(_block), do: false

  @doc """
  Extract the text of an MCP `tools/call` result.

  Text blocks are concatenated. In this text projection, other blocks
  become explicit notices instead of raw payloads: images and audio name their
  MIME type and size, embedded text resources contribute their text, binary
  resources and resource links are named by URI. An empty content list with
  `structuredContent` returns that object as JSON. If it is the only content
  and is not an object, the result is `{:error, :invalid_tool_result}`.
  The optional boolean `isError` selects `{:tool_error, text}` or `{:ok, text}`.
  A missing or non-list `content` or a non-boolean `isError` returns
  `{:error, :invalid_tool_result}`.
  """
  @spec result_to_text(map()) :: {:ok, String.t()} | {:tool_error, String.t()} | {:error, term()}
  def result_to_text(%{"content" => [], "structuredContent" => value}) when not is_map(value),
    do: {:error, :invalid_tool_result}

  def result_to_text(%{"content" => content} = result) when is_list(content) do
    text_result(result, fn -> extract_text(result) end)
  end

  def result_to_text(_), do: {:error, :invalid_tool_result}

  defp text_result(result, render) do
    case Map.get(result, "isError", false) do
      true -> {:tool_error, render.()}
      false -> {:ok, render.()}
      _ -> {:error, :invalid_tool_result}
    end
  end

  @doc false
  def image_result(%{"content" => blocks} = result) when is_list(blocks) do
    if Map.get(result, "isError", false) === false and
         Enum.any?(blocks, &match?(%{"type" => "image"}, &1)) do
      parts =
        Enum.map(blocks, fn
          %{"type" => "image", "mimeType" => mime, "data" => data} ->
            %{"type" => "image", "media_type" => mime, "data" => data}

          %{"type" => "text", "text" => text} ->
            %{"type" => "text", "text" => text}

          _ ->
            :unsupported
        end)

      case Tool.Content.validate(%Tool.Content{parts: parts}) do
        {:ok, _} -> {:content, Enum.map(parts, &detach_part/1)}
        _ -> {:error, :invalid_tool_result}
      end
    else
      result_to_text(result)
    end
  end

  def image_result(other), do: result_to_text(other)

  # The parser can return slices of the entire JSON-RPC message. Detach only
  # the fields that passed the content size and format checks.
  defp detach_part(part) do
    Map.new(part, fn {key, value} -> {key, ExAgent.Retention.detach_binary(value)} end)
  end

  defp extract_text(%{"content" => [], "structuredContent" => structured})
       when is_map(structured),
       do: Jason.encode!(structured)

  defp extract_text(%{"content" => content}) when is_list(content),
    do: content |> Enum.map_join(&block_text/1) |> ExAgent.Retention.detach_binary()

  defp block_text(%{"type" => "text", "text" => text}) when is_binary(text), do: text

  defp block_text(%{"type" => type} = block) when type in ["image", "audio"],
    do: notice("#{type} #{mime(block)}#{size(block["data"])} not shown: tool results are text")

  defp block_text(%{"type" => "resource", "resource" => %{"text" => text} = resource})
       when is_binary(text),
       do: "\n[resource #{uri(resource)}]\n" <> text <> "\n"

  defp block_text(%{"type" => "resource", "resource" => %{} = resource}),
    do:
      notice(
        "binary resource #{uri(resource)} #{mime(resource)}#{size(resource["blob"])} not shown"
      )

  defp block_text(%{"type" => "resource_link"} = link),
    do:
      notice("resource link #{uri(link)}#{if is_binary(link["name"]), do: " (#{link["name"]})"}")

  defp block_text(%{"text" => text}) when is_binary(text), do: text

  defp block_text(%{"type" => type}) when is_binary(type),
    do: notice("#{String.slice(type, 0, 64)} content not shown")

  defp block_text(_block), do: notice("unrecognized content not shown")

  defp notice(text), do: "\n[" <> text <> "]\n"

  defp mime(%{"mimeType" => mime}) when is_binary(mime), do: String.slice(mime, 0, 128)
  defp mime(_), do: "(unknown type)"

  defp uri(%{"uri" => uri}) when is_binary(uri), do: String.slice(uri, 0, 2_048)
  defp uri(_), do: "(no uri)"

  # Base64 payload size in decoded bytes, approximately.
  defp size(data) when is_binary(data), do: ", about #{div(byte_size(data) * 3, 4)} bytes"
  defp size(_), do: ""
end
