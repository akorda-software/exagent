defmodule ExAgent.Sandbox.Tools do
  @moduledoc false
  alias ExAgent.{Jobs, Model, Options, Sandbox, Tool}
  alias ExAgent.Continuation.ToolEvidence
  alias ExAgent.Run.ToolBatch
  alias ExAgent.Sandbox.Binding

  @operation_id %{"type" => "string", "pattern" => "^tool-[0-9a-f]{64}$", "maxLength" => 69}
  @receipt %{
    "operation_id" => @operation_id,
    "status" => %{"enum" => ["exited", "timed_out", "output_limit"]},
    "exit_code" => %{"type" => ["integer", "null"], "minimum" => 0, "maximum" => 255},
    "truncated" => %{"type" => "boolean"}
  }
  @result_wait_overhead 12_000
  @query_timeout 5_000

  def build(sandbox, opts) do
    opts = Options.validate!(opts, "Sandbox.tools", jobs: nil, model: nil)
    jobs = opts[:jobs]
    model = opts[:model]
    Options.check!(server?(jobs), "Sandbox.tools", :jobs, "a Jobs process address or nil")

    Options.check!(
      is_nil(model) or is_struct(model),
      "Sandbox.tools",
      :model,
      "a model struct or nil"
    )

    timeout = sandbox.policy.limits.time_ms + @result_wait_overhead

    code =
      object(%{
        "code" => %{"type" => "string", "minLength" => 1, "maxLength" => Sandbox.max_code_bytes()}
      })

    ref = object(%{"operation_id" => @operation_id})

    tools = [
      tool(sandbox, "execute",
        description:
          "Execute code once in the isolated environment. Use sandbox_read with the returned operation_id.",
        parameters_json_schema: code,
        result_schema: object(@receipt),
        requires_approval: true,
        timeout: timeout,
        call: fn ctx, %{"code" => source} -> execute(sandbox, operation_id(ctx), source) end
      ),
      tool(sandbox, "read",
        description: "Get a confirmed execution's bounded text and exit status in this scope.",
        parameters_json_schema: ref,
        result_schema: object(Map.put(@receipt, "text", %{"type" => "string"})),
        effect: :read,
        call: fn _, %{"operation_id" => id} -> query(sandbox, :read, id) end
      )
    ]

    tools ++ capture_tools(sandbox, model, ref) ++ job_tools(sandbox, jobs, code, timeout)
  end

  defp capture_tools(sandbox, model, ref) do
    if images?(model) do
      [
        tool(sandbox, "capture",
          description: "Read the optional image from a confirmed execution in this scope.",
          parameters_json_schema: ref,
          result_mode: :multimodal,
          effect: :read,
          call: fn ctx, %{"operation_id" => id} -> capture(sandbox, ctx.model, id) end
        )
      ]
    else
      []
    end
  end

  defp job_tools(_, nil, _, _), do: []

  defp job_tools(sandbox, jobs, code, timeout) do
    [
      tool(sandbox, "start",
        description:
          "Submit long-running code once. Use operation_id as the job ID, then use sandbox_read for the result.",
        parameters_json_schema: code,
        result_schema:
          object(%{"operation_id" => @operation_id, "status" => %{"const" => "submitted"}}),
        requires_approval: true,
        timeout: 6_000,
        call: fn ctx, %{"code" => source} ->
          submit(sandbox, jobs, operation_id(ctx), source, timeout)
        end
      )
    ]
  end

  defp server?(server) do
    is_pid(server) or (is_atom(server) and server not in [false, true, :undefined]) or
      match?({:via, module, _} when is_atom(module), server) or match?({:global, _}, server) or
      match?({name, node} when is_atom(name) and is_atom(node), server)
  end

  defp tool(sandbox, action, opts) do
    tool =
      Tool.new(
        [
          name: "sandbox_" <> action,
          max_retries: 0,
          call: Tool.JSON.with_string_keys(opts[:call])
        ] ++ Keyword.delete(opts, :call)
      )

    %{tool | execution_binding: Binding.new(action, sandbox.target_hash)}
  end

  defp object(properties) do
    %{
      "type" => "object",
      "properties" => properties,
      "required" => Enum.sort(Map.keys(properties)),
      "additionalProperties" => false
    }
  end

  defp operation_id(%{run_id: run, model_request_id: request, tool_call_id: call})
       when is_binary(run) and is_binary(request) and is_binary(call),
       do: ToolEvidence.effect_id(run, request, call)

  defp operation_id(_), do: Sandbox.new_id()

  defp execute(sandbox, id, source) do
    case Sandbox.execute(sandbox, id, source) do
      {:error, {tag, ^id} = reason} when tag in [:operation_exists, :result_unconfirmed] ->
        {:unknown, reason}

      result ->
        tool_result(result)
    end
  end

  defp submit(sandbox, jobs, id, source, timeout) do
    with :ok <- Sandbox.check_code(source) do
      source = :binary.copy(source)
      work = fn -> execute(sandbox, id, source) end

      case Jobs.start(jobs, "sandbox_start", work, id: id, timeout: timeout) do
        {:ok, %{id: ^id}} -> {:ok, %{"operation_id" => id, "status" => "submitted"}}
        {:error, reason} when reason in [:busy, :unavailable] -> tool_result({:error, reason})
        _ -> {:unknown, {:result_unconfirmed, id}}
      end
    else
      error -> tool_result(error)
    end
  end

  defp capture(sandbox, model, id) do
    if images?(model),
      do: query(sandbox, :capture, id),
      else: {:tool_error, "The model profile does not accept image tool results."}
  end

  defp query(sandbox, action, id) do
    timeout =
      case ToolBatch.remaining_tool_time() do
        :infinity -> @query_timeout
        # Leave time to confirm the query outcome before the tool task expires.
        remaining -> min(@query_timeout, div(remaining, 2))
      end

    result =
      if timeout > 0 do
        [reply] =
          Task.Supervisor.async_stream_nolink(
            ExAgent.TaskSupervisor,
            [id],
            &apply(Sandbox, action, [sandbox, &1]),
            max_concurrency: 1,
            timeout: timeout,
            on_timeout: :kill_task
          )
          |> Enum.to_list()

        case reply do
          {:ok, result} -> result
          {:exit, _} -> {:error, {:unavailable, id}}
        end
      else
        {:error, {:unavailable, id}}
      end

    tool_result(result)
  end

  defp images?(%_{} = model), do: Model.profile(model).supports_image_tool_results == true
  defp images?(_), do: false

  defp tool_result({:ok, %Tool.Content{parts: parts}}), do: {:content, parts}
  defp tool_result({:ok, _} = receipt), do: receipt
  defp tool_result({:error, reason}), do: {:tool_error, error_message(reason)}

  defp error_message({:unavailable, _}),
    do: "The sandbox is unavailable. Try this query again later."

  defp error_message({:result_unconfirmed, _}),
    do: "The execution outcome is unconfirmed. Ask the host to reconcile this operation."

  defp error_message(:invalid_code), do: "Code must be UTF-8 and fit in 65,536 bytes."

  defp error_message(:not_found),
    do: "No retained result for this operation in the current scope."

  defp error_message(:capture_unavailable),
    do: "There is no valid bounded image for this operation."

  defp error_message(:busy), do: "The sandbox or job store is busy."
  defp error_message(_), do: "The sandbox could not service this request."
end
