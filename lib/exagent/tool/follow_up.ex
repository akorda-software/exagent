defmodule ExAgent.Tool.FollowUp do
  @moduledoc stability: :candidate
  @moduledoc """
  Tools for scheduling a new turn in the current durable Server conversation.

  **Stability — Candidate.**

  Add the tools to the agent definition and configure delivery with
  `ExAgent.Continuation.Recovery`. Execution uses the Server's scoped
  continuation Store. Tool permissions apply as usual. The tools accept
  root conversation turns and use the Store clock to enforce the due time.
  """

  alias ExAgent.{Options, Store, Tool}
  alias ExAgent.Continuation.Writer
  alias ExAgent.Retention.Subject
  alias ExAgent.Store.FollowUps

  @schedule "schedule_follow_up"
  @label "Tool.FollowUp.tools"
  @max_delay_ms 4_294_967_295
  @options [
    max_pending: 8,
    min_delay_ms: 1_000,
    max_delay_ms: 2_592_000_000,
    allow_chaining: false
  ]

  @doc """
  Return `schedule_follow_up`, `list_follow_ups` and `cancel_follow_up`.

  An unscoped ETS or PostgreSQL descriptor can build the same tool definitions
  for cataloguing. Execution requires the scoped Store of the current durable
  conversation. Tools built with an unscoped descriptor return a tool error.

  `:max_pending` is per conversation (1–100, default 8). Admission accepts
  a due time between `:min_delay_ms` (default 1000) and `:max_delay_ms`
  (default 30 days), up to 4,294,967,295 ms. Scheduling from a turn
  opened by a job notice requires `:allow_chaining`, which defaults
  to false.
  """
  @spec tools(Store.t(), keyword()) :: [Tool.t()]
  def tools(store, opts \\ []) do
    store = FollowUps.definition_store!(store, @label)
    opts = Options.validate!(opts, @label, @options)
    cap = opts[:max_pending]
    min = opts[:min_delay_ms]
    max = opts[:max_delay_ms]

    Options.check!(cap in 1..100, @label, :max_pending, "an integer in 1..100")

    Options.check!(
      is_integer(min) and min in 1..@max_delay_ms,
      @label,
      :min_delay_ms,
      "an integer in 1..#{@max_delay_ms}"
    )

    Options.check!(
      is_integer(max) and max in min..@max_delay_ms,
      @label,
      :max_delay_ms,
      "an integer in #{min}..#{@max_delay_ms}"
    )

    allow_chaining = opts[:allow_chaining]
    Options.check!(is_boolean(allow_chaining), @label, :allow_chaining, "a boolean")

    [
      Tool.new(
        name: @schedule,
        description: "Schedule a new turn in this conversation at a date and time.",
        effect: :write,
        parameters_json_schema:
          schema(%{
            "due_at" => %{
              "type" => "string",
              "description" =>
                "ISO 8601 date and time with a UTC offset, such as 2030-01-02T15:00:00Z.",
              "maxLength" => 64
            },
            "topic" => %{
              "type" => "string",
              "description" => "What to address when the follow-up is due.",
              "minLength" => 1,
              "maxLength" => FollowUps.max_topic_bytes()
            }
          }),
        reconcile: &reconcile(store, &1),
        call:
          Tool.JSON.with_string_keys(&schedule(store, &1, &2, cap, {min, max}, allow_chaining))
      ),
      Tool.new(
        name: "list_follow_ups",
        description: "List pending follow-ups in this conversation.",
        effect: :read,
        parameters_json_schema: schema(%{}),
        call: fn ctx, _args -> list(store, ctx) end
      ),
      Tool.new(
        name: "cancel_follow_up",
        description: "Cancel a pending follow-up in this conversation by ID.",
        effect: :write,
        parameters_json_schema:
          schema(%{"follow_up_id" => %{"type" => "string", "maxLength" => 53}}),
        call: Tool.JSON.with_string_keys(&cancel(store, &1, &2))
      )
    ]
  end

  defp schema(properties),
    do: %{
      "type" => "object",
      "properties" => properties,
      "required" => Enum.sort(Map.keys(properties)),
      "additionalProperties" => false
    }

  defp schedule(store, ctx, %{"due_at" => due, "topic" => topic}, cap, delays, allow_chaining) do
    with {:ok, conversation, source, job_notice_turn?} <- owner(store, ctx),
         true <- allow_chaining or not job_notice_turn? or {:error, :chaining},
         true <- FollowUps.topic?(topic) or {:error, :topic},
         {:ok, due, _} <- DateTime.from_iso8601(due),
         key when is_binary(key) <- ctx.idempotency_key,
         ref = FollowUps.reference(key),
         at = DateTime.to_unix(due, :millisecond),
         {:ok, row} <-
           FollowUps.access(store, {:schedule, conversation, ref, at, topic, source, cap, delays}) do
      scheduled(row)
    else
      {:error, :chaining} ->
        {:tool_error, "This job notice turn cannot schedule a follow-up."}

      {:error, :topic} ->
        {:retry, "Provide a nonempty topic of at most 2048 UTF-8 bytes."}

      {:error, :invalid_format} ->
        {:retry, "Use an ISO 8601 date and time with a UTC offset."}

      {:error, reason} when reason in [:invalid_date, :invalid_time, :missing_offset] ->
        {:retry, "Use a valid ISO 8601 date and time with a UTC offset."}

      {:error, :follow_up_time_out_of_range} ->
        {:retry, "Choose a due time within the configured scheduling window."}

      {:error, :follow_up_limit} ->
        {:tool_error, "This conversation has reached its pending follow-up limit."}

      {:error, reason} ->
        write_error(reason)

      nil ->
        write_error(:follow_up_requires_conversation)
    end
  end

  defp list(store, ctx) do
    with {:ok, conversation, _, _} <- owner(store, ctx),
         {:ok, rows} <- FollowUps.access(store, {:list, conversation}) do
      %{"follow_ups" => Enum.map(rows, &Map.put(scheduled(&1), "topic", &1.topic))}
    else
      {:error, :follow_up_requires_conversation} -> write_error(:follow_up_requires_conversation)
      {:error, :follow_up_migration_required} -> write_error(:follow_up_migration_required)
      _ -> {:tool_error, "Pending follow-ups are unavailable."}
    end
  end

  defp cancel(store, ctx, %{"follow_up_id" => ref}) do
    with true <- FollowUps.reference?(ref) or {:error, :invalid_id},
         {:ok, conversation, source, _} <- owner(store, ctx),
         {:ok, cancelled?} <- FollowUps.access(store, {:cancel, conversation, ref, source}) do
      %{"follow_up_id" => ref, "status" => if(cancelled?, do: "cancelled", else: "not_pending")}
    else
      {:error, :invalid_id} -> {:retry, "Use an ID from list_follow_ups."}
      {:error, reason} -> write_error(reason)
    end
  end

  defp owner(store, %{continuation: writer, run_id: run, parent_run_id: nil}) do
    with {:ok, store, _, namespace} <- Store.scope_parts(store),
         {:ok, {scoped, conversation, ^run, attempt, job_notice_turn?}} <-
           Writer.follow_up_owner(writer),
         true <- namespace == Store.namespace(scoped) and Subject.same_store?(store, scoped) do
      {:ok, conversation, {run, attempt}, job_notice_turn?}
    else
      _ -> {:error, :follow_up_requires_conversation}
    end
  end

  defp owner(_, _), do: {:error, :follow_up_requires_conversation}

  defp reconcile(store, key) do
    case FollowUps.access(store, {:find, FollowUps.reference(key)}) do
      {:ok, row} -> {:confirmed, %{"status" => "succeeded", "data" => scheduled(row)}}
      _ -> :unknown
    end
  end

  defp scheduled(row) do
    %{
      "follow_up_id" => row.id,
      "due_at" => row.retry_at |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601(),
      "status" => "scheduled"
    }
  end

  defp write_error(:follow_up_requires_conversation),
    do: {:tool_error, "Follow-ups require a root turn in the configured durable conversation."}

  defp write_error(:follow_up_migration_required),
    do: {:tool_error, "Follow-ups require ExAgent's unified PostgreSQL migration 1."}

  defp write_error(reason) when reason in [:follow_up_turn_closed, :subject_erased],
    do: {:tool_error, "This conversation turn has closed."}

  defp write_error(_), do: {:unknown, :follow_up_write_unconfirmed}
end
