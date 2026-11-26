defmodule ExAgent.Compaction.ClearToolResults do
  @moduledoc stability: :candidate
  @moduledoc """
  Replaces older tool return content with short markers in the model request.
  Run history and checkpoints retain the original returns. A marker retains
  the reference issued by `ExAgent.Tool.OutputLimit`, when present.

  **Stability — Candidate.**

  Set `:threshold_tokens` (default 4000) to trigger above an estimated request
  size, including advertised schemas. `:keep_recent` (default 3) counts the
  most recent successful and tool-error results, including parallel calls.
  `:exclude_tools` and `:keep_call_ids` are lists of names and call IDs to
  retain verbatim. Reused IDs protect every matching occurrence.

  Instructions, user messages, retries and failed outcomes stay intact.
  The entire prefix through an exchange carrying thinking, signatures or
  opaque provider continuation data is pinned. Only shorter replacements
  are applied. A later Summary capability sees the edited projection and
  applies its own independent policy.
  """
  @behaviour ExAgent.Compaction
  alias ExAgent.Compaction.{Estimate, Projection}
  alias ExAgent.Message.{Part, Request}
  alias ExAgent.Options
  alias ExAgent.Tool.OutputLimit

  @impl true
  @doc "Validate the token threshold, recent window, pinned names and call IDs."
  def validate(opts) do
    label = "Compaction.ClearToolResults"

    opts =
      Options.validate!(opts, label,
        threshold_tokens: 4000,
        keep_recent: 3,
        exclude_tools: [],
        keep_call_ids: []
      )

    for key <- [:threshold_tokens, :keep_recent] do
      Options.check!(
        is_integer(opts[key]) and opts[key] >= 0,
        label,
        key,
        "a non-negative integer"
      )
    end

    for key <- [:exclude_tools, :keep_call_ids] do
      Options.check!(
        is_list(opts[key]) and Enum.all?(opts[key], &(is_binary(&1) and &1 != "")),
        label,
        key,
        "a list of nonempty names"
      )
    end

    :ok
  end

  @impl true
  @doc "Clear eligible results when the estimated request exceeds the configured threshold."
  def compact(messages, opts, ctx) do
    estimate =
      Estimate.messages(messages) + Estimate.request_parameters(Map.get(ctx, :params, %{}))

    if estimate > Keyword.get(opts, :threshold_tokens, 4000) do
      with {:ok, groups} <- Projection.groups(messages) do
        {suffix, pinned} = groups |> Enum.reverse() |> Projection.unsigned_suffix()
        editable = suffix |> Enum.reverse() |> List.flatten()
        pinned_tools = MapSet.new(Keyword.get(opts, :exclude_tools, []))
        pinned_ids = MapSet.new(Keyword.get(opts, :keep_call_ids, []))
        keep = Keyword.get(opts, :keep_recent, 3)

        {edited, _} =
          editable
          |> Enum.reverse()
          |> Enum.map_reduce(keep, &edit_message(&1, &2, pinned_tools, pinned_ids))

        edited = Enum.reverse(edited)

        if edited === editable,
          do: {:no_change},
          else: {:ok, (pinned |> Enum.reverse() |> List.flatten()) ++ edited}
      end
    else
      {:no_change}
    end
  end

  # Walk parallel returns from newest to oldest so the window counts results,
  # including pinned occurrences, rather than messages or distinct call IDs.
  defp edit_message(%Request{} = msg, keep, tools, ids) do
    mixed =
      msg.instructions != nil or
        Enum.any?(msg.parts, &(Part.turn_input?(&1) or match?(%Part.System{}, &1)))

    {parts, left} =
      msg.parts
      |> Enum.reverse()
      |> Enum.map_reduce(keep, fn part, left ->
        cond do
          not result?(part) ->
            {part, left}

          left > 0 ->
            {part, left - 1}

          mixed or MapSet.member?(tools, part.tool_name) or MapSet.member?(ids, part.tool_call_id) ->
            {part, 0}

          true ->
            {mark(part), 0}
        end
      end)

    {%{msg | parts: Enum.reverse(parts)}, left}
  end

  defp edit_message(msg, keep, _, _), do: {msg, keep}

  defp result?(%Part.ToolReturn{status: s, payload_omitted: nil}),
    do: s in [:succeeded, :tool_error]

  defp result?(_), do: false

  defp mark(part) do
    marker = OutputLimit.reference_header(part.content) <> "[Earlier tool result cleared]"

    if Estimate.content(part.content) > Estimate.content(marker),
      do: %{part | content: marker},
      else: part
  end
end
