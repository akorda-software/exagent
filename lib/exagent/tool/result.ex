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
          | {:invalid, :unsupported_return}
          | {:invalid, :unsupported_return, Usage.t()}

  @invalid {:invalid, :unsupported_return}

  @spec normalize(term()) :: normalized()
  def normalize({:ok, value, %Usage{} = usage}), do: {:ok, value, usage}
  def normalize({:ok, value}), do: {:ok, value, nil}
  def normalize({:tool_error, message}), do: tool_error(message, nil)
  def normalize({:tool_error, message, %Usage{} = usage}), do: tool_error(message, usage)
  def normalize({:retry, message}), do: if(text?(message), do: {:retry, message}, else: @invalid)
  # A returned ModelRetry was an undocumented synonym of `{:retry, message}`.
  def normalize({:error, %ExAgent.ModelRetry{}}), do: @invalid

  def normalize({:error, reason}) do
    if ExAgent.Tool.unconfirmed_error?(reason), do: {:unknown, reason}, else: {:error, reason}
  end

  def normalize({:unknown, reason}), do: {:unknown, reason}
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
end
