defmodule ExAgent.Tool.Result do
  @moduledoc false
  # The closed `ExAgent.Tool.result()` contract, shared by the run loop and Jobs.
  # A shape outside the contract is never a success: a new tag added by a later
  # release was previously an invalid result, so extensions stay additive.

  alias ExAgent.Message.Usage

  @type normalized ::
          {:ok, term(), Usage.t() | nil}
          | {:tool_error, String.t(), Usage.t() | nil}
          | {:retry, String.t()}
          | {:error, term()}
          | {:unknown, term()}
          | {:unknown, term(), Usage.t()}
          | {:defer, map()}
          | {:invalid, :unsupported_return}
          | {:invalid, :unsupported_return, Usage.t()}

  @invalid {:invalid, :unsupported_return}
  @defer_kinds [:external, :input]
  @schema_error "The tool completed, but its result did not match its schema. Do not repeat the operation."
  @withheld "The tool completed, but its result was withheld. Do not repeat the operation."

  def schema_error, do: @schema_error
  def withheld, do: @withheld

  def rejection_notice?(content), do: content in [@schema_error, @withheld]

  @spec normalize(term()) :: normalized()
  def normalize({:ok, value, %Usage{} = usage}), do: {:ok, value, usage}
  def normalize({:ok, value}), do: {:ok, value, nil}
  def normalize({:content, parts}), do: {:ok, %ExAgent.Tool.Content{parts: parts}, nil}

  def normalize({:content, parts, %Usage{} = usage}),
    do: {:ok, %ExAgent.Tool.Content{parts: parts}, usage}

  def normalize({:tool_error, message}), do: tool_error(message, nil)
  def normalize({:tool_error, message, %Usage{} = usage}), do: tool_error(message, usage)
  def normalize({:retry, message}), do: if(text?(message), do: {:retry, message}, else: @invalid)
  # A returned ModelRetry was an undocumented synonym of `{:retry, message}`.
  def normalize({:error, %ExAgent.ModelRetry{}}), do: @invalid

  def normalize({:error, reason}) do
    if ExAgent.Tool.unconfirmed_error?(reason), do: {:unknown, reason}, else: {:error, reason}
  end

  def normalize({:unknown, reason}), do: {:unknown, reason}
  def normalize({:unknown, reason, %Usage{} = usage}), do: {:unknown, reason, usage}
  def normalize({:defer, meta}), do: defer(meta, :external)

  def normalize({:defer, meta, [kind: kind]}) when kind in @defer_kinds,
    do: defer(meta, kind)

  def normalize({:defer, meta, [{_, _}, {_, _}] = opts}) do
    case Map.new(opts) do
      %{kind: :timer, wake_at: at} -> defer(meta, :timer, %{"wake_at" => at})
      _ -> @invalid
    end
  end

  def normalize(%ExAgent.ModelRetry{}), do: @invalid
  def normalize(:error), do: @invalid
  def normalize(value) when is_tuple(value), do: @invalid
  def normalize(value), do: {:ok, value, nil}

  # A reported Usage is known accounting even when the message is invalid.
  defp tool_error(message, usage) do
    cond do
      text?(message) -> {:tool_error, message, usage}
      usage -> {:invalid, :unsupported_return, usage}
      true -> @invalid
    end
  end

  defp text?(message), do: is_binary(message) and String.valid?(message)

  # Host-only metadata of a deferred call: a JSON object of at most 64 KiB.
  defp defer(meta, kind, fields \\ %{}) do
    with true <- is_map(meta) and not is_struct(meta),
         {:ok, meta} <- ExAgent.Tool.JSON.normalize(meta),
         data = Map.merge(fields, %{"kind" => Atom.to_string(kind), "meta" => meta}),
         true <- ExAgent.Continuation.Outcome.deferral_spec?(data) do
      {:defer, data}
    else
      _ -> @invalid
    end
  end
end
