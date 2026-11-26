defmodule ExAgent.Tool.OutputLimit do
  @moduledoc stability: :candidate
  @moduledoc """
  Capability that shortens large successful and `:tool_error` results before the model sees them.

  **Stability — Candidate.**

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

  An oversized `ExAgent.Tool.Content` becomes an omission notice with its image
  count. The UTF-8 ResultStore and `:on_truncate` handle text and JSON only.

      ExAgent.new(model: model, tools: tools, capabilities: [ExAgent.Tool.OutputLimit.new(max_bytes: 16_000)])

  Options (struct fields):

    * `:max_bytes` — largest result kept whole, in bytes (default `32_768`,
      minimum `256`). The shortened result, notice included, fits within it.
    * `:keep` — `:head_tail` (default), `:head` or `:tail`.
    * `:tools` — `:all` (default), a list of names to limit, or
      `{:except, names}` to limit every tool whose name is outside that list.
    * `:offload` — optional `{ExAgent.Tool.ResultStore.ETS, server}` or
      another `ExAgent.Tool.ResultStore` implementation. Adds `read_result`
      and `grep_result` to the inventory. Only the originating run may read
      a reference. The preview begins with the reference and full byte size.
      If storage fails, the preview says so. Readers enforce their own limits.
      Choose either this option or `:on_truncate`.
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

  With offload, a schema-free callable's retained return becomes a preview
  before the runtime confirms its outcome. Later hooks see that preview.
  For a tool with `:result_schema`, result hooks and validation see the full
  business value before this capability projects it. A continuation can retain
  the raw version of that return. A delegated child's terminal output and an
  externally supplied result also have independently recorded sources.
  """

  use ExAgent.Capability

  alias ExAgent.Message.Part
  alias ExAgent.Options
  alias ExAgent.Tool.{ResultStore, Selection}

  defstruct max_bytes: 32_768, keep: :head_tail, tools: :all, on_truncate: nil, offload: nil

  @type t :: %__MODULE__{
          max_bytes: pos_integer(),
          keep: :head_tail | :head | :tail,
          tools: :all | [String.t()] | {:except, [String.t()]},
          offload: ResultStore.t() | nil,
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
  def tools(%__MODULE__{offload: nil}), do: []
  def tools(%__MODULE__{} = limit), do: ResultStore.Tools.build(validate!(limit).offload)

  @impl true
  def after_tool_call(%__MODULE__{} = limit, %Part.ToolReturn{} = part, call, ctx) do
    validate!(limit)
    {:ok, transform(limit, part, call.tool_name, ctx)}
  end

  @doc false
  def offload_retained(
        {%Part.ToolReturn{payload_omitted: nil} = part, false, nil} = outcome,
        caps,
        ctx,
        retain
      )
      when part.status in [:succeeded, :tool_error] do
    selected =
      Enum.reduce(caps, nil, fn
        %__MODULE__{offload: store} = cap, current when not is_nil(store) ->
          if Selection.member?(cap.tools, part.tool_name) and
               (is_nil(current) or cap.max_bytes < current.max_bytes), do: cap, else: current

        _, current ->
          current
      end)

    case selected do
      nil ->
        outcome

      limit ->
        preview = transform(limit, part, part.tool_name, ctx)

        if preview === part do
          outcome
        else
          case retain.({preview, false, nil}) do
            {_, false, {:retention_limit_exceeded, _}} ->
              # Escaping JSON into a string can expand even a shortened result.
              # Keep a usable reference when the full preview does not fit.
              header = reference_header(preview.content)
              minimal = if header == "", do: "Full result unavailable.", else: header
              retain.({%{part | content: minimal}, false, nil})

            retained ->
              retained
          end
        end
    end
  end

  def offload_retained(outcome, _, _, _), do: outcome

  defp transform(limit, part, name, ctx) do
    if part.status in [:succeeded, :tool_error] and Selection.member?(limit.tools, name) and
         (is_nil(limit.offload) or name not in ["read_result", "grep_result"]) do
      case oversized_text(part.content, limit.max_bytes) do
        {:ok, text} -> %{part | content: preview(text, part, limit, ctx)}
        :omit_images -> %{part | content: ExAgent.Tool.Content.preview(part.content)}
        :skip -> part
      end
    else
      part
    end
  end

  defp preview(text, part, %{offload: nil} = limit, _ctx),
    do: shorten(text, limit, hint(limit, part, byte_size(text)))

  defp preview(text, _part, limit, ctx) do
    case ResultStore.write(limit.offload, ctx.run_id, text) do
      {:ok, ref} ->
        header = "[exagent-result #{ref} #{byte_size(text)} bytes]\n"
        header <> shorten(text, %{limit | max_bytes: limit.max_bytes - byte_size(header)})

      {:error, _} ->
        shorten(text, limit, "Full result unavailable.")
    end
  end

  @doc false
  def reference_header(<<"[exagent-result ", _::binary>> = text) do
    case Regex.run(~r/\A\[exagent-result [0-9a-f]{32} [0-9]{1,20} bytes\]\n/, text) do
      [header] -> header
      nil -> ""
    end
  end

  def reference_header(_), do: ""

  @doc "Extract the opaque reference from an offloaded result preview, or return nil."
  @spec reference(term()) :: String.t() | nil
  def reference(text) do
    case reference_header(text) do
      <<"[exagent-result ", ref::binary-size(32), _::binary>> -> :binary.copy(ref)
      "" -> nil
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

  defp oversized_text(%ExAgent.Tool.Content{} = content, max),
    do: if(ExAgent.Retention.bytes(content) > max, do: :omit_images, else: :skip)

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
      is_nil(limit.offload) or (ResultStore.valid?(limit.offload) and is_nil(fun)),
      label,
      :offload,
      "a ResultStore {module, handle} used without :on_truncate"
    )

    Options.check!(
      is_nil(fun) or is_function(fun, 1),
      label,
      :on_truncate,
      "nil or a function of arity 1"
    )

    limit
  end
end
