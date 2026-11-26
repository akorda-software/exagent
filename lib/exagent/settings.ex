defmodule ExAgent.ModelSettings do
  @moduledoc stability: :stable
  @moduledoc """
  Per-request model settings. Non-nil fields override agent defaults.
  Custom models can read `:extra`, which merges by top-level key with request
  values taking precedence. `ExAgent.Models.ReqLLM` rejects nonempty `:extra`
  and documents the provider options supported by each profile.

  **Stability — Stable.**

  For ReqLLM, `timeout` is receive inactivity: non-nil request
  settings override the instance HTTP default, then 60 seconds. This struct does
  not expose a total-call deadline or pool-checkout timeout; those are distinct
  transport budgets, not aliases for `timeout`. Stock ReqLLM nevertheless derives
  its pool default from the receive value. The adapter's separate per-instance
  `total_timeout` bounds a single operation, buffered or streamed, not the whole
  agent run.
  """
  @enforce_keys []
  defstruct max_tokens: nil,
            temperature: nil,
            top_p: nil,
            presence_penalty: nil,
            frequency_penalty: nil,
            timeout: nil,
            extra: %{}

  @type t :: %__MODULE__{
          max_tokens: pos_integer() | nil,
          temperature: number() | nil,
          top_p: number() | nil,
          presence_penalty: number() | nil,
          frequency_penalty: number() | nil,
          timeout: pos_integer() | :infinity | nil,
          extra: map()
        }

  @doc "Merge two settings, `overrides` winning on non-nil values."
  @spec merge(t(), t() | nil) :: t()
  def merge(%__MODULE__{} = base, nil), do: new(base)

  def merge(%__MODULE__{} = base, %__MODULE__{} = overrides) do
    base = new(base)
    overrides = new(overrides)
    fields = [:max_tokens, :temperature, :top_p, :presence_penalty, :frequency_penalty, :timeout]

    merged =
      Enum.reduce(fields, base, fn f, acc ->
        case Map.fetch(overrides, f) do
          {:ok, nil} -> acc
          {:ok, v} -> %{acc | f => v}
          :error -> acc
        end
      end)

    %{merged | extra: Map.merge(base.extra, overrides.extra)}
  end

  @doc """
  Build settings from a keyword list or map of fields, ignoring nils. A
  settings struct follows the same validation. Unknown or duplicate fields and values
  of the wrong type raise `ArgumentError`.
  """
  @spec new(keyword() | map() | t()) :: t()
  def new(%__MODULE__{} = settings), do: new(Map.from_struct(settings))

  def new(opts) when is_map(opts) and not is_struct(opts), do: new(Map.to_list(opts))

  def new(opts) do
    fields = Map.keys(Map.from_struct(%__MODULE__{}))
    opts = ExAgent.Options.validate!(opts, "model_settings", fields)
    {extra, kw} = opts |> Enum.reject(fn {_k, v} -> is_nil(v) end) |> Keyword.pop(:extra, [])

    for {key, value} <- kw do
      {valid?, expected} =
        case key do
          :max_tokens -> {is_integer(value) and value > 0, "a positive integer"}
          :timeout -> {timeout?(value), "a positive integer or :infinity"}
          _number -> {is_number(value), "a number"}
        end

      ExAgent.Options.check!(valid?, "model_settings", key, expected)
    end

    valid_extra? = (is_map(extra) and not is_struct(extra)) or Keyword.keyword?(extra)
    ExAgent.Options.check!(valid_extra?, "model_settings", :extra, "a map or keyword list")
    struct!(__MODULE__, Keyword.put(kw, :extra, Map.new(extra)))
  end

  defp timeout?(value), do: value == :infinity or (is_integer(value) and value > 0)
end
