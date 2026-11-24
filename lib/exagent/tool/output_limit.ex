defmodule ExAgent.Tool.OutputLimit do
  @moduledoc """
  Capability that shortens large successful and `:tool_error` results before the model sees them.

  A tool result stays in the conversation and is sent again on every later step,
  so one large file read or command log can dominate the context window and the
  bill. Before result hooks run, ExAgent checks the whole tool return against
  its reservation. Each return gets at most `:max_payload_bytes` (1 MiB by
  default). Calls in the same step share the remaining history space, so each
  reservation can be smaller. If a return exceeds it, the run fails after
  the tool executes and `:on_truncate` never receives that result.

  Results larger than `:max_bytes` are replaced by their beginning and end with a
  notice saying how much was omitted, so the model can ask for a narrower read
  instead of guessing. Text is cut on UTF-8 character boundaries. Non-string
  results are measured and cut as their JSON encoding, so the model receives a
  string. A `{:tool_error, message}` result (for example an MCP `isError`
  reply) is shortened the same way. Results within the limit, fatal failures
  and retries are left unchanged.

      ExAgent.new(model: model, tools: tools, capabilities: [ExAgent.Tool.OutputLimit.new(max_bytes: 16_000)])

  Options (struct fields):

    * `:max_bytes` — largest result kept whole, in bytes (default `32_768`,
      minimum `256`). The shortened result, notice included, fits within it.
    * `:keep` — `:head_tail` (default), `:head` or `:tail`.
    * `:tools` — `:all` (default), a list of names to limit, or
      `{:except, names}` to limit every tool whose name is outside that list.
    * `:on_truncate` — optional `fn info -> String.t() | nil end`, called with
      `%{tool_name, tool_call_id, content, bytes}` holding the full result, before
      it is shortened. Use it to keep the full output elsewhere; a returned string
      is added to the notice when it fits in full (for example, how to page
      through the stored copy). An oversized hint leaves the usual preview
      intact. A hint that fits exactly can occupy all the preview space.
      A tool call ID correlates the result with a call in one model response.
      When storing full results, return a fresh storage reference after each
      successful write, or `nil` to show just the omission notice.
      Return the hint as valid UTF-8 text. Encode opaque binary references in
      the host, for example with `Base.url_encode64(ref, padding: false)`.
      A malformed hint leaves the preview and its omission notice intact.

  After-tool hooks run in reverse list order, so list this capability
  **before** the capabilities whose `after_tool_call/4` should see the full
  result. In an ordinary
  run, progress uses the shortened result once the runtime observes completion
  of the tool task. A Server interrupted after that update retains the shortened
  result in its history. Snapshots taken earlier, including runs interrupted
  during `:on_truncate`, and a persisted continuation's effect record can hold
  the full result. Filter sensitive data before returning it from the tool and
  keep `:on_truncate` fast.
  """

  use ExAgent.Capability

  alias ExAgent.Message.Part
  alias ExAgent.Options
  alias ExAgent.Tool.Selection

  defstruct max_bytes: 32_768, keep: :head_tail, tools: :all, on_truncate: nil

  @type t :: %__MODULE__{
          max_bytes: pos_integer(),
          keep: :head_tail | :head | :tail,
          tools: :all | [String.t()] | {:except, [String.t()]},
          on_truncate: (map() -> String.t() | nil) | nil
        }

  @doc """
  Build a validated limit. Supply each option once. Duplicate options and
  invalid field values raise `ArgumentError`.
  """
  @spec new(keyword()) :: t()
  def new(opts \\ []) do
    __MODULE__ |> Options.struct!(opts, "Tool.OutputLimit") |> validate!()
  end

  @impl true
  def after_tool_call(%__MODULE__{} = limit, %Part.ToolReturn{} = part, call, _ctx) do
    validate!(limit)

    with true <-
           part.status in [:succeeded, :tool_error] and
             Selection.member?(limit.tools, call.tool_name),
         {:ok, text} <- oversized_text(part.content, limit.max_bytes) do
      hint = hint(limit, part, byte_size(text))
      {:ok, %{part | content: shorten(text, limit, hint)}}
    else
      _ -> {:ok, part}
    end
  end

  @doc false
  def shorten(
        text,
        %__MODULE__{max_bytes: max, keep: keep},
        hint \\ nil,
        source \\ " from this tool result."
      ) do
    total = byte_size(text)
    hint = fit_hint(hint, max - byte_size(notice(total, total, nil, source)) - 1)
    # Reserve room for the notice with the largest omitted count it can show.
    budget = max - byte_size(notice(total, total, hint, source))
    {head, tail} = split(keep, max(budget, 0))
    head = valid_prefix(binary_part(text, 0, head))
    tail = valid_suffix(binary_part(text, total - tail, tail))
    omitted = total - byte_size(head) - byte_size(tail)
    head <> notice(omitted, total, hint, source) <> tail
  end

  defp split(:head_tail, budget), do: {div(budget, 2), budget - div(budget, 2)}
  defp split(:head, budget), do: {budget, 0}
  defp split(:tail, budget), do: {0, budget}

  defp notice(omitted, total, hint, source) do
    "\n\n[... #{omitted} of #{total} bytes omitted#{source}" <>
      if(hint, do: " " <> hint, else: "") <> " ...]\n\n"
  end

  # A recovery hint can contain a lookup key that requires every byte.
  defp fit_hint(hint, room) when is_binary(hint) and hint != "" and byte_size(hint) <= room,
    do: if(String.valid?(hint), do: hint)

  defp fit_hint(_hint, _room), do: nil

  defp hint(%__MODULE__{on_truncate: nil}, _part, _bytes), do: nil

  defp hint(%__MODULE__{on_truncate: fun}, part, bytes) when is_function(fun, 1) do
    info = %{
      tool_name: part.tool_name,
      tool_call_id: part.tool_call_id,
      content: part.content,
      bytes: bytes
    }

    fun.(info)
  end

  defp oversized_text(content, max) when is_binary(content) do
    if byte_size(content) > max and String.valid?(content), do: {:ok, content}, else: :skip
  end

  defp oversized_text(content, max) do
    with {:ok, data} <- Jason.encode_to_iodata(content),
         true <- IO.iodata_length(data) > max do
      {:ok, IO.iodata_to_binary(data)}
    else
      _ -> :skip
    end
  end

  # Drop an incomplete trailing character from a byte-cut prefix.
  defp valid_prefix(binary) do
    case :unicode.characters_to_binary(binary) do
      valid when is_binary(valid) -> valid
      {_, valid, _rest} -> valid
    end
  end

  # Drop continuation bytes left at the start of a byte-cut suffix.
  defp valid_suffix(<<0b10::2, _::6, rest::binary>>), do: valid_suffix(rest)
  defp valid_suffix(binary), do: binary

  defp validate!(%__MODULE__{max_bytes: max, keep: keep, tools: tools, on_truncate: fun} = limit) do
    label = "Tool.OutputLimit"

    Options.check!(
      is_integer(max) and max >= 256,
      label,
      :max_bytes,
      "an integer of at least 256"
    )

    Options.check!(keep in [:head_tail, :head, :tail], label, :keep, ":head_tail, :head or :tail")
    Options.check!(Selection.valid?(tools), label, :tools, Selection.expectation())

    Options.check!(
      is_nil(fun) or is_function(fun, 1),
      label,
      :on_truncate,
      "nil or a function of arity 1"
    )

    limit
  end
end
