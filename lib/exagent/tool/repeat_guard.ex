defmodule ExAgent.Tool.RepeatGuard do
  @moduledoc stability: :candidate
  @moduledoc """
  Capability that tells the model when it keeps repeating an identical tool call.

  **Stability — Candidate.**

  Models sometimes call the same tool with the same arguments until the step
  budget runs out. Before each model request this capability counts the calls
  made since the latest user message. When the model's latest response repeats a call (same tool name and
  equal decoded arguments) for the `:warn_at`-th time or more, the request gets
  a short runtime note asking it to review the latest tool result and use it
  if it answers the request. A stateful tool can return a different value
  on each call.

  If one response calls the same tool with different arguments, the note
  identifies each repeated set by its latest matching call's position in
  that response. Positions start at one and count all tool calls in model order.

  The guard decodes JSON argument strings and compares the resulting Elixir
  terms. A custom model that alternates `%{id: 7}` and `%{"id" => 7}` gets
  separate counts in memory. Saving and loading the same history as JSON
  turns both keys into strings. For consistent counts, emit JSON objects with
  string keys at every level when your tools accept string-keyed arguments.

      ExAgent.new(
        model: model,
        tools: tools,
        capabilities: [compaction, ExAgent.Tool.RepeatGuard.new(warn_at: 3)]
      )

  The note exists only in the projection sent to the model, like the final-step
  instruction: the canonical history and events never contain it (a persisted
  continuation's request record captures the projection actually sent). It is rebuilt from the history at the same position in every later
  request of the task, so the request prefix stays stable for provider prompt
  caches and for providers that check signed reasoning against it. It never
  blocks a call; use `ExAgent.Permissions`, `:max_steps` or usage limits
  to bound execution. List it after capabilities that rewrite the projection,
  such as compaction, so they do not treat the note as the user's request.

  When multiple responses are identical, a trimmed projection is matched to
  their most recent occurrences after the original user request. Custom
  projections should keep the most recent equal exchanges. If they add more
  copies of a response than occurred, that response receives no note.

  Options (struct fields):

    * `:warn_at` — repetition count that triggers the note (default `3`,
      minimum `2`).
    * `:tools` — `:all` (default), the names to watch, or `{:except, names}`.
      For example, `{:except, ["job_status"]}` watches every tool except that poll.
  """

  use ExAgent.Capability

  alias ExAgent.Message.{Part, Request, Response}
  alias ExAgent.Options
  alias ExAgent.Tool.Selection

  defstruct warn_at: 3, tools: :all

  @type t :: %__MODULE__{
          warn_at: pos_integer(),
          tools: :all | [String.t()] | {:except, [String.t()]}
        }

  @doc "Build a guard. Duplicate options or invalid field values raise `ArgumentError`."
  @spec new(keyword()) :: t()
  def new(opts \\ []) do
    __MODULE__ |> Options.struct!(opts, "Tool.RepeatGuard") |> validate!()
  end

  @impl true
  def before_model_request(%__MODULE__{} = guard, req, _ctx) do
    validate!(guard)

    {active, earlier} = Enum.split_while(Enum.reverse(req.history), &(not user_request?(&1)))

    active = Enum.reverse(active)
    slots = note_slots(guard, active)

    cond do
      Enum.all?(slots, fn {_, _, text} -> is_nil(text) end) ->
        {:ok, req}

      req.messages !== req.history ->
        positions = projected_notes(req.messages, earlier, slots)
        {:ok, %{req | messages: insert(req.messages, positions)}}

      true ->
        # The unmodified history already gives every response an exact position.
        positions = for {index, _, text} <- slots, text != nil, into: %{}, do: {index, text}
        {:ok, %{req | messages: Enum.reverse(earlier, insert(active, positions))}}
    end
  end

  # Keep watched occurrences newest first, including those below the threshold.
  defp note_slots(guard, messages) do
    messages
    |> Enum.reduce({%{}, [], 0}, fn message, {counts, slots, index} ->
      batch = calls(guard, message)

      case Enum.filter(batch, fn {_name, args} -> is_map(args) end) do
        [] ->
          {counts, slots, index + 1}

        calls ->
          counts = Enum.reduce(calls, counts, &Map.update(&2, &1, 1, fn count -> count + 1 end))

          repeats =
            calls
            |> Enum.uniq()
            |> Enum.map(&{&1, Map.fetch!(counts, &1)})
            |> Enum.filter(fn {_call, count} -> count >= guard.warn_at end)

          text = if repeats != [], do: note(repeats, batch)
          {counts, [{index, message, text} | slots], index + 1}
      end
    end)
    |> elem(1)
  end

  defp projected_notes(projection, earlier, slots) do
    user = List.first(earlier)

    notes =
      slots
      |> Enum.group_by(&elem(&1, 1), &elem(&1, 2))
      |> Map.reject(fn {_response, texts} -> Enum.all?(texts, &is_nil/1) end)

    {recent, prefix} =
      projection
      |> Enum.with_index()
      |> Enum.reverse()
      |> Enum.split_while(fn {message, _index} -> message !== user end)

    # A custom projection may rewrite the user message. Only responses that
    # also occurred in an earlier task then have an ambiguous task boundary.
    notes =
      if user && prefix == [],
        do: Map.drop(notes, Enum.filter(earlier, &is_struct(&1, Response))),
        else: notes

    indices =
      recent
      |> Enum.filter(fn {message, _} ->
        is_struct(message, Response) and is_map_key(notes, message)
      end)
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

    # Both lists are newest first, including when compaction retains a suffix.
    for {response, positions} <- indices,
        texts = Map.fetch!(notes, response),
        length(positions) <= length(texts),
        {index, text} <- Enum.zip(positions, texts),
        text != nil,
        into: %{},
        do: {index, text}
  end

  # Each note follows the requests that answer its response, before the next
  # response, so it never splits a tool exchange. Responses a compactor already
  # summarized are absent from the projection and get no note.
  defp insert(projection, notes) do
    {messages, pending} =
      Enum.reduce(Enum.with_index(projection), {[], nil}, fn {message, index}, {acc, pending} ->
        acc = if pending && match?(%Response{}, message), do: [pending | acc], else: acc
        pending = if match?(%Response{}, message), do: note_request(notes[index]), else: pending
        {[message | acc], pending}
      end)

    Enum.reverse(if(pending, do: [pending | messages], else: messages))
  end

  defp note_request(nil), do: nil

  defp note_request(text), do: %Request{parts: [%Part.User{content: text}]}

  defp calls(guard, %Response{parts: parts}) when is_list(parts) do
    for %Part.ToolCall{tool_name: name} = call <- parts do
      {name, if(Selection.member?(guard.tools, name), do: args(call))}
    end
  end

  defp calls(_guard, _message), do: []

  defp args(call) do
    case Part.ToolCall.args_as_map(call) do
      :empty -> %{}
      {:ok, map} when is_map(map) -> map
      _ -> nil
    end
  end

  defp user_request?(%Request{parts: parts}) when is_list(parts),
    do: Enum.any?(parts, &Part.turn_input?/1)

  defp user_request?(_message), do: false

  defp ambiguous_positions([_call]), do: %{}

  defp ambiguous_positions(batch) do
    # A later occurrence replaces the earlier ordinal for the same arguments.
    positions = batch |> Enum.with_index(1) |> Map.new()
    groups_per_tool = positions |> Map.keys() |> Enum.frequencies_by(&elem(&1, 0))
    Map.filter(positions, fn {{name, _args}, _position} -> groups_per_tool[name] > 1 end)
  end

  defp note(repeats, batch) do
    positions = ambiguous_positions(batch)

    calls =
      Enum.map_join(repeats, ", ", fn {{name, _args} = call, count} ->
        label = "`#{name}` #{count} times"

        case Map.fetch(positions, call) do
          {:ok, i} -> "#{label} (latest was tool call #{i} in the preceding response)"
          :error -> label
        end
      end)

    "Runtime note (not from the user): since the last user message you have called " <>
      calls <>
      " with identical arguments. Review the latest tool result before calling again. " <>
      "If it answers the request, use it. Otherwise consider different arguments, " <>
      "another approach, or explain what is blocking you."
  end

  defp validate!(%__MODULE__{warn_at: warn_at, tools: tools} = guard) do
    label = "Tool.RepeatGuard"

    Options.check!(
      is_integer(warn_at) and warn_at >= 2,
      label,
      :warn_at,
      "an integer of at least 2"
    )

    Options.check!(Selection.valid?(tools), label, :tools, Selection.expectation())
    guard
  end
end
