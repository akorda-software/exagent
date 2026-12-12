defmodule ExAgent.Tool.Execution do
  @moduledoc false
  alias ExAgent.{Options, Tool}
  alias ExAgent.Jobs.Durable.ToolModel
  alias ExAgent.Message.Part.{ToolCall, ToolReturn}
  alias ExAgent.Message.Usage
  alias ExAgent.Tool.{JSON, Receipt}

  @run_opts [:deps, :permissions, :approve, :deadline]
  @opts [:timeout, :attempts | @run_opts]
  @moduledoc validated_option_keys: @opts

  def options!(opts, extra \\ []) do
    opts = Options.validate!(opts, "Tool execution", @opts ++ extra)

    if Keyword.has_key?(opts, :timeout),
      do:
        Options.check!(
          is_integer(opts[:timeout]) and opts[:timeout] > 0,
          "Tool execution",
          :timeout,
          "positive milliseconds"
        )

    if Keyword.has_key?(opts, :attempts),
      do:
        Options.check!(
          is_integer(opts[:attempts]) and opts[:attempts] > 0,
          "Tool execution",
          :attempts,
          "a positive integer for a read"
        )

    ExAgent.run_options!(Keyword.take(opts, @run_opts))
    opts
  end

  def prepare!(%Tool{kind: :function, requires_deferral: false} = tool) do
    with true <- is_binary(tool.name) and tool.name != "" and String.valid?(tool.name),
         true <-
           is_nil(tool.description) or
             (is_binary(tool.description) and String.valid?(tool.description)),
         :ok <- Tool.validate_invocation(tool),
         {:ok, prepared} <- Tool.prepare(tool) do
      prepared
    else
      _ -> raise ArgumentError, "expected a named callable tool with valid controls and schemas"
    end
  end

  def prepare!(_),
    do: raise(ArgumentError, "expected a function tool without deferral")

  def agent!(tool, opts) do
    tool = prepare!(tool)

    if Keyword.has_key?(opts, :attempts) and tool.effect != :read,
      do: raise(ArgumentError, "attempts is only supported for read tools")

    timeout = opts[:timeout]
    tool = if timeout, do: %{tool | timeout: min(timeout, tool.timeout || timeout)}, else: tool
    ToolModel.agent(tool, :standalone)
  end

  def execute(tool, args, opts) do
    opts = options!(opts)
    run(agent!(tool, opts), args, opts)
  end

  def run(agent, args, opts) do
    start = System.monotonic_time(:millisecond)

    receipt =
      with true <- is_map(args) and not is_struct(args),
           {:ok, normalized} <- JSON.normalize(args),
           {:ok, prompt} <- Jason.encode(normalized) do
        attempt(agent, prompt, Keyword.take(opts, @run_opts), Keyword.get(opts, :attempts, 1))
      else
        _ -> %Receipt{status: :validation_error, reason: :invalid_arguments}
      end

    {:ok, %{receipt | duration_ms: System.monotonic_time(:millisecond) - start}}
  end

  defp attempt(agent, prompt, opts, limit) do
    Enum.reduce_while(1..limit, nil, fn n, previous ->
      receipt =
        case ExAgent.run(agent, prompt, opts) do
          {:ok, result} -> receipt(result, nil)
          {:error, error} -> receipt(error.partial, error.reason)
        end

      if previous && receipt.status == :not_executed do
        # A refused retry cannot undo an earlier dispatch. No additional
        # tool usage was incurred and this refusal ends the retry loop.
        {:halt, %{previous | attempts: n}}
      else
        usage = if previous, do: combine_usage(previous.usage, receipt.usage), else: receipt.usage
        receipt = %{receipt | attempts: n, usage: usage}
        if receipt.status in [:failed, :unknown], do: {:cont, receipt}, else: {:halt, receipt}
      end
    end)
  end

  defp combine_usage(nil, nil), do: nil
  defp combine_usage(nil, usage), do: Usage.partial(usage)
  defp combine_usage(usage, nil), do: Usage.partial(usage)
  defp combine_usage(a, b), do: Usage.add(a, b)

  defp receipt(%{output: "invalid_arguments"}, nil),
    do: %Receipt{status: :validation_error, reason: :invalid_arguments}

  defp receipt(result, reason) do
    parts = Enum.flat_map(result.messages, & &1.parts)

    case Enum.find(parts, &match?(%ToolReturn{tool_call_id: "job-tool"}, &1)) do
      %ToolReturn{} = part ->
        status = if part.status == :denied, do: :not_executed, else: part.status

        %Receipt{
          status: status,
          content: part.content,
          usage: part.usage,
          reason: reason,
          payload_omitted: part.payload_omitted
        }

      nil ->
        # Without a return, only absence of a proposed call proves no dispatch.
        proposed? = Enum.any?(parts, &match?(%ToolCall{tool_call_id: "job-tool"}, &1))
        %Receipt{status: if(proposed?, do: :unknown, else: :not_executed), reason: reason}
    end
  end
end
