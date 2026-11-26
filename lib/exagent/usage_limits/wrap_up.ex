defmodule ExAgent.UsageLimits.WrapUp do
  @moduledoc stability: :candidate
  @moduledoc """
  Use the next admissible request for a final answer when a run
  approaches a configured limit.

  **Stability — Candidate.**

      limits = %ExAgent.UsageLimits{request_limit: 4}
      wrap_up = ExAgent.UsageLimits.WrapUp.new()
      agent = ExAgent.new(model: model, usage_limits: limits, capabilities: [wrap_up])

  Add this capability after other request-shaping capabilities. It appends a
  host instruction to the outgoing messages and drops function tools. Any
  structured output tool remains available. The closing request goes through
  the usual model admission and output checks. The run stops if those checks
  would otherwise cause another model request.

  The capability supports buffered, streamed and standalone C7 runs. A
  closing request in durable Composition or Flow hits the workflow's existing
  request-projection gate. C7 records the closing projection with the model
  intent. Authorized recovery uses that projection, with the usual C7
  uncertainty rules. A retry needs another request slot, including when the
  lost closing request used the final slot.

  A delegated child shares its ancestor's request limit. In a single
  delegation chain, set `:remaining_requests` to one plus the number of
  ancestors that still need a final request.
  """
  use ExAgent.Capability

  alias ExAgent.{CallTimeout, ExecutionScope, Message, Options, Result, Telemetry}
  alias ExAgent.Continuation.Writer
  alias ExAgent.Message.{Part, Request, Response, Usage}

  @label "UsageLimits.WrapUp.new"
  @instruction "Give your best complete final answer using the information already available. " <>
                 "State any important work you could not complete. Do not request further actions."
  @options [
    remaining_requests: 1,
    remaining_tokens: 128,
    remaining_tool_calls: 0,
    remaining_budget_cents: 1,
    remaining_ms: 1_000,
    instruction: @instruction
  ]
  @reasons ~w(deadline request_limit input_tokens output_tokens total_tokens tool_calls budget_cents)a
  @notice "ExAgent wrap-up"
  @metadata "exagent_wrap_up"
  @scope_key {__MODULE__, :request}

  @enforce_keys [:margins, :instruction]
  defstruct @enforce_keys
  @opaque t :: %__MODULE__{}
  @type reason ::
          :deadline
          | :request_limit
          | :input_tokens
          | :output_tokens
          | :total_tokens
          | :tool_calls
          | :budget_cents

  @doc """
  Set the headroom that triggers wrap-up. Each margin can be `nil` to ignore
  that dimension. `:remaining_requests` defaults to 1 and accepts positive
  integers. `:remaining_tokens` (128) and `:remaining_tool_calls` (0) accept
  nonnegative integers. A token margin applies to each configured token bound.
  `:remaining_budget_cents` (1) accepts nonnegative cents, and
  `:remaining_ms` (1000) accepts nonnegative milliseconds before the deadline.
  The optional `:instruction` is UTF-8 text of at most 1,024 bytes.

  The capability uses the limits effective in the execution tree, including
  a tighter run override. A known subtotal can trigger an early finish.
  The regular hard limits still apply. A request that crosses a hard limit
  can fail before there is another opportunity to close.
  """
  @spec new(keyword()) :: t()
  def new(opts \\ []) do
    opts = Options.validate!(opts, @label, @options)
    {instruction, margins} = Keyword.pop!(opts, :instruction)

    text? =
      is_binary(instruction) and byte_size(instruction) in 1..1024 and
        String.valid?(instruction) and String.trim(instruction) != ""

    Options.check!(text?, @label, :instruction, "non-blank UTF-8 text of at most 1024 bytes")

    for {key, value} <- margins do
      Options.check!(valid_margin?(key, value), @label, key, margin_description(key))
    end

    %__MODULE__{margins: Map.new(margins), instruction: instruction}
  end

  @doc """
  Return the limit that prompted a closing response retained in the result,
  or `nil`. Telemetry reports selection of the closing request, even if
  admission or output processing later fails. It emits
  `[:exagent, :usage_limits, :wrap_up]` with `:run_id` and `:reason`.
  """
  @spec reason(Result.t()) :: reason() | nil
  def reason(%Result{new_messages: messages}) do
    Enum.find_value(messages, fn
      %Response{parts: parts} -> Enum.find_value(parts, &part_reason/1)
      _ -> nil
    end)
  end

  defp part_reason(%{metadata: %{@metadata => reason}}), do: decode_reason(reason)
  defp part_reason(_), do: nil

  @doc false
  @impl true
  def before_model_request(%__MODULE__{} = cap, request, ctx) do
    with :ok <- ready(ctx, request.step),
         {:ok, reason} <- select_reason(cap.margins, ctx) do
      case reason do
        nil ->
          {:ok, request}

        reason ->
          with :ok <-
                 ExecutionScope.working_put(
                   ctx.execution_scope,
                   @scope_key,
                   {request.step, 1},
                   :closing
                 ) do
            Telemetry.execute([:usage_limits, :wrap_up], %{count: 1}, %{
              reason: reason,
              run_id: ctx.run_id
            })

            notice = notice(ctx.run_id, reason, cap.instruction)
            {:ok, %{request | messages: request.messages ++ [notice], tools: []}}
          end
      end
    end
  end

  @doc false
  @impl true
  def after_model_request(%__MODULE__{}, response, request, ctx) do
    if reason = notice_reason(request.messages, ctx.run_id) do
      {parts, _} =
        Enum.map_reduce(response.parts, false, fn
          %part{metadata: metadata} = value, false when part in [Part.Text, Part.ToolCall] ->
            {%{value | metadata: Map.put(metadata, @metadata, Atom.to_string(reason))}, true}

          value, marked? ->
            {value, marked?}
        end)

      {:ok, %{response | parts: parts}}
    else
      {:ok, response}
    end
  end

  defp ready(ctx, step) do
    scope = ctx.execution_scope

    case ExecutionScope.working_get(scope, @scope_key) do
      {:ok, :ready} ->
        :ok

      {:ok, :closing} ->
        {:error, :wrap_up_exhausted}

      {:ok, nil} ->
        with :ok <- check_restored(ctx, step) do
          ExecutionScope.working_put(scope, @scope_key, {step, 0}, :ready)
        end

      {:error, _} = error ->
        error
    end
  end

  # On a fresh scope after C7 reconciliation, the accepted model response can
  # precede the first hook invocation. The intent contains the sent projection.
  defp check_restored(%{continuation: writer, run_id: run_id}, step)
       when is_pid(writer) and step > 1 do
    case Writer.confirmed_record(writer) do
      %{"execution" => %{"effects" => effects}} ->
        if Enum.any?(effects, &closing_intent?(&1, run_id)),
          do: {:error, :wrap_up_exhausted},
          else: :ok

      {:error, _} = error ->
        error
    end
  end

  defp check_restored(_, _), do: :ok

  defp closing_intent?({_, %{"intent" => %{"kind" => "model", "payload" => p}}}, run_id) do
    with ^run_id <- p["run_id"],
         %{"messages" => json, "tools" => tools} when map_size(tools) == 0 <- p["request_data"],
         true <- String.contains?(json, @notice),
         {:ok, messages} <- Message.from_json(json) do
      not is_nil(notice_reason(messages, run_id))
    else
      _ -> false
    end
  end

  defp closing_intent?(_, _), do: false

  defp notice(run_id, reason, instruction) do
    %Request{
      run_id: run_id,
      parts: [%Part.User{content: "#{@notice} (#{reason}): #{instruction}"}]
    }
  end

  defp notice_reason(messages, run_id) do
    messages
    |> Enum.take(-2)
    |> Enum.find_value(fn
      %Request{
        run_id: ^run_id,
        timestamp: nil,
        parts: [%Part.User{content: @notice <> " (" <> rest}]
      } ->
        rest |> String.split("): ", parts: 2) |> hd() |> decode_reason()

      _ ->
        nil
    end)
  end

  defp decode_reason(value), do: Enum.find(@reasons, &(Atom.to_string(&1) == value))

  defp select_reason(margins, %{execution_scope: scope, deadline: deadline}) do
    case deadline_reason(margins.remaining_ms, deadline) do
      nil -> ExecutionScope.wrap_up_reason(scope, margins)
      reason -> {:ok, reason}
    end
  end

  defp deadline_reason(margin, deadline) when is_integer(margin) and is_integer(deadline) do
    remaining = CallTimeout.remaining(deadline)
    if remaining > 0 and remaining <= margin, do: :deadline
  end

  defp deadline_reason(_, _), do: nil

  @doc false
  def near_limit(limits, total, margins) do
    tokens = Usage.known_measurements(total.usage)
    cost = total.usage.accounting["cost"]["subtotal_cents"]

    [
      {:request_limit, limits.request_limit, total.request_count, margins.remaining_requests},
      {:tool_calls, limits.tool_calls_limit, total.tool_calls, margins.remaining_tool_calls},
      {:input_tokens, limits.input_tokens_limit, tokens[:input_tokens], margins.remaining_tokens},
      {:output_tokens, limits.output_tokens_limit, tokens[:output_tokens],
       margins.remaining_tokens},
      {:total_tokens, limits.total_tokens_limit, token_subtotal(tokens),
       margins.remaining_tokens},
      {:budget_cents, limits.max_budget_cents, cost, margins.remaining_budget_cents}
    ]
    |> Enum.find_value(fn
      {reason, limit, used, margin}
      when is_number(limit) and is_number(used) and is_number(margin) ->
        if limit - used <= margin, do: reason

      _ ->
        nil
    end)
  end

  defp token_subtotal(%{input_tokens: input, output_tokens: output}), do: input + output
  defp token_subtotal(tokens), do: tokens[:input_tokens] || tokens[:output_tokens]

  defp valid_margin?(_, nil), do: true
  defp valid_margin?(:remaining_requests, value), do: is_integer(value) and value > 0
  defp valid_margin?(:remaining_budget_cents, value), do: is_number(value) and value >= 0
  defp valid_margin?(_, value), do: is_integer(value) and value >= 0

  defp margin_description(:remaining_requests), do: "a positive integer or nil"
  defp margin_description(:remaining_budget_cents), do: "nonnegative cents or nil"
  defp margin_description(_), do: "a nonnegative integer or nil"
end
