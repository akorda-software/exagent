if Code.ensure_loaded?(Plug.Conn) do
  defmodule ExAgent.Chat.SSE do
    @moduledoc stability: :candidate
    @moduledoc """
    Optional Plug for an authorized Server chat. Mount at a conversation
    endpoint with the host's authentication and CSRF policy. The required
    `:authorize` function receives the connection on every request and
    returns `{:ok, owner_pid}` for the conversation or
    `{:error, :unauthorized | :forbidden | :not_found | :unavailable}`.

    **Stability — Candidate.**

      * GET opens a conversation event stream. An absent or expired
        `Last-Event-ID` starts with a bounded `snapshot`.
      * POST admits a turn from a JSON object with a string `"prompt"`.
        Pass the original `Idempotency-Key` header on each retry. Mint it
        with `ExAgent.Server.new_admission_key/0` and
        `ExAgent.Server.encode_admission_key/1` in the host before submission.
        The optional `:run_options` callback receives the authorized
        connection after key and prompt validation. Return server-side
        `:deps`, `:permissions` and optionally `:child_events` for this turn.
      * GET with `Idempotency-Key` reads that turn's admission receipt as JSON.
      * DELETE with a `run_id` query parameter asks the owner to cancel that
        turn. The JSON response reports whether the call was acknowledged.
        Read the matching event or receipt for the turn outcome.

    The stream sends `snapshot` on initial connection, replay gaps and
    changes to transcript or controls. A snapshot replaces the view, including
    C7 approval and deferral summaries, observed activities and eligible drafts.
    A retained cursor behind the head replays subsequent events before a
    replacement snapshot. A cursor at the head starts with that snapshot.
    Root Server events carry a restricted payload. An `activity` event upserts a
    child or job by kind and ID, and a root `run_started` resets the list and
    can carry the initial job activity. The host authorizes and submits C7
    decisions or deferred results through its application endpoints.
    A `cursor` event can advance the resume position without changing the view.
    The plug ends the connection on owner loss, write failure or
    `:stream_timeout` (default five minutes). Clients can reconnect to the
    current owner. Disconnecting leaves the turn running.

    `:heartbeat_ms` defaults to 15 seconds and `:max_body_bytes` to 1 MiB.
    A host that parses JSON upstream must also bound its parser; this Plug
    checks the prompt size in parsed bodies. Uses Plug when present.
    """

    @behaviour Plug
    import Plug.Conn
    alias ExAgent.{Chat, Event, Options, Retention, Server}
    alias ExAgent.Chat.{Activity, Reader, Review}
    alias ExAgent.Continuation.Record

    @read_only_errors [
      :unavailable,
      :result_unconfirmed,
      :event_buffer_disabled,
      :too_many_attachments,
      :superseded
    ]

    @conflicts [
      :checkpoint_pending,
      :continuation_pending,
      :idempotency_conflict,
      :idempotency_expired,
      :idempotency_expiry_out_of_range,
      :run_not_active,
      :continuation_abort_conflict
    ]

    @impl true
    def init(opts) do
      label = "Chat.SSE"

      opts =
        Options.validate!(
          opts,
          label,
          [
            :authorize,
            :run_options,
            heartbeat_ms: 15_000,
            stream_timeout: 300_000,
            max_body_bytes: 1_048_576
          ],
          [:authorize]
        )

      Options.check!(is_function(opts[:authorize], 1), label, :authorize, "a function of arity 1")

      if Keyword.has_key?(opts, :run_options) do
        Options.check!(
          is_function(opts[:run_options], 1),
          label,
          :run_options,
          "a function of arity 1"
        )
      end

      Options.check!(
        Retention.limit?(opts[:max_body_bytes]),
        label,
        :max_body_bytes,
        "1..67108864"
      )

      for key <- [:heartbeat_ms, :stream_timeout] do
        Options.check!(
          is_integer(opts[key]) and opts[key] in 1..4_294_967_295,
          label,
          key,
          "a positive relative timeout in milliseconds"
        )
      end

      Map.new(opts)
    end

    @impl true
    def call(conn, config) do
      conn = put_resp_header(conn, "cache-control", "no-store")

      case config.authorize.(conn) do
        {:ok, owner} when is_pid(owner) -> dispatch(conn, owner, config)
        {:error, :unauthorized} -> json(conn, 401, %{error: :unauthorized})
        {:error, :forbidden} -> json(conn, 403, %{error: :forbidden})
        {:error, :unavailable} -> failure(conn, :unavailable)
        _ -> json(conn, 404, %{error: :not_found})
      end
    end

    defp dispatch(%{method: "GET"} = conn, owner, config) do
      case get_req_header(conn, "idempotency-key") do
        [] ->
          open(conn, owner, config)

        _ ->
          with {:ok, key} <- admission_key(conn) do
            receipt(conn, Server.receipt(owner, key), 200)
          else
            {:error, reason} -> failure(conn, reason)
          end
      end
    end

    defp dispatch(%{method: "POST"} = conn, owner, config) do
      with {:ok, key} <- admission_key(conn),
           {:ok, prompt, conn} <- prompt(conn, config.max_body_bytes) do
        opts = turn_options(conn, config) ++ [idempotency_key: key, stream_text: true]
        result = Server.send_message(owner, prompt, opts)
        receipt(conn, result, 202)
      else
        {:error, reason, conn} -> failure(conn, reason)
        {:error, reason} -> failure(conn, reason)
      end
    end

    defp dispatch(%{method: "DELETE"} = conn, owner, _config) do
      conn = fetch_query_params(conn)
      run = conn.query_params["run_id"]

      if Record.text?(run) do
        case Server.abort_run(owner, run) do
          :ok ->
            json(conn, 202, %{run_id: run, status: :acknowledged})

          {:error, :result_unconfirmed} ->
            json(conn, 202, %{run_id: run, status: :cancellation_unconfirmed})

          {:error, reason} ->
            failure(conn, reason)
        end
      else
        failure(conn, :invalid_run_id)
      end
    end

    defp dispatch(conn, _owner, _config) do
      conn
      |> put_resp_header("allow", "GET, POST, DELETE")
      |> json(405, %{error: :method_not_allowed})
    end

    defp turn_options(conn, %{run_options: options}) do
      Options.validate!(options.(conn), "Chat.SSE run_options", [
        :deps,
        :permissions,
        :child_events
      ])
    end

    defp turn_options(_conn, _config), do: []

    defp admission_key(conn) do
      case get_req_header(conn, "idempotency-key") do
        [encoded] -> Server.decode_admission_key(encoded)
        _ -> {:error, :invalid_admission_key}
      end
    end

    defp prompt(%{body_params: %Plug.Conn.Unfetched{}} = conn, limit) do
      with [header] <- get_req_header(conn, "content-type"),
           {:ok, "application", "json", _} <- Plug.Conn.Utils.media_type(header) do
        case read_body(conn, length: limit, read_length: limit) do
          {:ok, body, conn} when byte_size(body) <= limit ->
            case Jason.decode(body) do
              {:ok, params} -> prompt_value(conn, params, limit)
              {:error, _} -> {:error, :invalid_prompt, conn}
            end

          {status, _body, conn} when status in [:ok, :more] ->
            {:error, :input_too_large, conn}

          {:error, _} ->
            {:error, :invalid_prompt, conn}
        end
      else
        _ -> {:error, :unsupported_media_type, conn}
      end
    end

    defp prompt(conn, limit), do: prompt_value(conn, conn.body_params, limit)

    defp prompt_value(conn, %{"prompt" => text}, limit) when is_binary(text) and text != "" do
      cond do
        byte_size(text) > limit -> {:error, :input_too_large, conn}
        String.valid?(text) -> {:ok, text, conn}
        true -> {:error, :invalid_prompt, conn}
      end
    end

    defp prompt_value(conn, _params, _limit), do: {:error, :invalid_prompt, conn}

    defp receipt(conn, {:ok, %{status: :cancelled_before_start} = receipt}, _status),
      do:
        json(conn, 200, Map.take(receipt, [:status, :run_id, :request_id, :reason, :persistence]))

    defp receipt(conn, {:ok, receipt}, status),
      do: json(conn, status, Map.take(receipt, [:status, :run_id, :request_id]))

    defp receipt(conn, {:error, {:delivery_unconfirmed, request_id}}, _status),
      do: json(conn, 202, %{status: :delivery_unconfirmed, request_id: request_id})

    defp receipt(conn, {:error, reason}, _status), do: failure(conn, reason)

    defp failure(conn, reason) when reason in @read_only_errors,
      do: json(conn, 503, %{error: reason})

    defp failure(conn, reason) when reason in @conflicts, do: json(conn, 409, %{error: reason})

    defp failure(conn, reason)
         when reason in [
                :invalid_prompt,
                :invalid_admission_key,
                :invalid_cursor,
                :invalid_run_id
              ],
         do: json(conn, 400, %{error: reason})

    defp failure(conn, reason) when reason in [:not_found, :receipt_not_durable],
      do: json(conn, 404, %{error: reason})

    defp failure(conn, :input_too_large), do: json(conn, 413, %{error: :input_too_large})

    defp failure(conn, :unsupported_media_type),
      do: json(conn, 415, %{error: :unsupported_media_type})

    defp failure(conn, _), do: json(conn, 409, %{error: :turn_unavailable})

    defp json(conn, status, data) do
      conn
      |> put_resp_content_type("application/json")
      |> send_resp(status, Jason.encode!(data))
      |> halt()
    end

    defp open(conn, owner, config) do
      case last_event_id(conn) do
        {:ok, cursor} -> stream(conn, owner, cursor, config)
        {:error, reason} -> failure(conn, reason)
      end
    end

    defp last_event_id(conn) do
      case get_req_header(conn, "last-event-id") do
        [] ->
          {:ok, nil}

        [cursor] ->
          with true <- safe_id?(cursor),
               {:ok, _, _} <- Event.parse_cursor(cursor),
               do: {:ok, cursor},
               else: (_ -> {:error, :invalid_cursor})

        _ ->
          {:error, :invalid_cursor}
      end
    end

    defp safe_id?(value), do: not String.contains?(value, ["\r", "\n", <<0>>])

    defp stream(conn, owner, cursor, config) do
      monitor = Process.monitor(owner)

      try do
        with :ok <- Server.attach(owner, self(), delivery: :demand),
             {:ok, %{namespace: namespace, agent_id: id}} <- Server.health(owner),
             {:ok, chat, {:reset, rows}} <- Reader.history(owner, Chat.new(namespace, id)) do
          conn =
            conn
            |> put_resp_content_type("text/event-stream")
            |> put_resp_header("x-accel-buffering", "no")
            |> send_chunked(200)
            |> halt()

          state = %{
            owner: owner,
            monitor: monitor,
            chat: Chat.source(chat),
            dirty?: false,
            deadline: now() + config.stream_timeout,
            heartbeat_ms: config.heartbeat_ms
          }

          if resumable?(cursor, chat.cursor) do
            loop(conn, %{state | chat: %{state.chat | cursor: cursor}, dirty?: true})
          else
            case chunk(conn, snapshot(chat, rows)) do
              {:ok, conn} -> loop(conn, state)
              {:error, _} -> conn
            end
          end
        else
          {:error, reason} -> failure(conn, reason)
        end
      after
        Server.detach(owner, self())
        Process.demonitor(monitor, [:flush])
      end
    end

    defp resumable?(cursor, head) do
      with {:ok, emitter, seq} <- Event.parse_cursor(cursor),
           {:ok, ^emitter, high} <- Event.parse_cursor(head),
           do: seq < high,
           else: (_ -> false)
    end

    defp loop(conn, state) do
      remaining = state.deadline - now()

      if remaining > 0,
        do: receive_notice(conn, state, min(remaining, state.heartbeat_ms)),
        else: conn
    end

    defp receive_notice(conn, %{owner: owner, monitor: monitor} = state, wait) do
      receive do
        {:exagent_events_ready, ^owner, notice} when is_reference(notice) ->
          case deliver(conn, state, notice) do
            {:ok, conn, state} -> loop(conn, state)
            {:closed, conn} -> conn
          end

        {:DOWN, ^monitor, :process, ^owner, _} ->
          conn
      after
        wait ->
          case chunk(conn, ": heartbeat\n\n") do
            {:ok, conn} -> loop(conn, state)
            {:error, _} -> conn
          end
      end
    end

    defp deliver(conn, state, notice) do
      case Server.events_since(state.owner, state.chat.cursor, notice: notice) do
        {:ok, batch} ->
          case write_batch(conn, state, batch) do
            {:ok, conn, state} -> acknowledge(conn, state, notice)
            {:closed, _} = closed -> closed
          end

        {:error, {reason, _}} when reason in [:cursor_expired, :event_too_large] ->
          case reload(conn, state, :gap) do
            {:ok, conn, state} -> acknowledge(conn, state, notice)
            {:closed, _} = closed -> closed
          end

        {:error, :stale_notice} ->
          {:ok, conn, state}

        {:error, _} ->
          {:closed, conn}
      end
    end

    defp write_batch(conn, state, %{items: [], cursor: cursor})
         when cursor == state.chat.cursor,
         do: {:ok, conn, state}

    defp write_batch(conn, state, batch) do
      chat = state.chat
      frames = for event <- batch.items, frame = event_frame(chat, event), do: frame

      # A skipped event still advances the retained position after the write.
      frames = [frames, frame(batch.cursor, "cursor", %{})]

      case chunk(conn, frames) do
        {:ok, conn} ->
          dirty? = state.dirty? or Chat.refresh(chat, batch.items) != nil
          next = %{state | chat: %{chat | cursor: batch.cursor}, dirty?: dirty?}
          if dirty?, do: reload(conn, next, :caught_up), else: {:ok, conn, next}

        {:error, _} ->
          {:closed, conn}
      end
    end

    defp reload(conn, state, mode) do
      case Reader.history(state.owner, state.chat, :reload) do
        {:ok, chat, {:reset, rows}} when mode == :gap or chat.cursor == state.chat.cursor ->
          case chunk(conn, snapshot(chat, rows)) do
            {:ok, conn} -> {:ok, conn, %{state | chat: Chat.source(chat), dirty?: false}}
            {:error, _} -> {:closed, conn}
          end

        {:ok, _chat, _rows} ->
          # Keep reading retained pages before publishing a newer snapshot.
          {:ok, conn, state}

        {:error, _} ->
          {:closed, conn}
      end
    end

    defp acknowledge(conn, state, notice) do
      cursor = state.chat.cursor

      case Server.ack_events(state.owner, notice, cursor) do
        :ok ->
          {:ok, conn, state}

        {:error, reason} when reason in [:unavailable, :result_unconfirmed] ->
          if now() < state.deadline and Server.ack_events(state.owner, notice, cursor) == :ok,
            do: {:ok, conn, state},
            else: {:closed, conn}

        {:error, _} ->
          {:closed, conn}
      end
    end

    defp event_frame(chat, event) do
      cond do
        Chat.root_event?(chat, event) ->
          case public_payload(chat, event) do
            %{} = payload -> scoped_frame(event, Atom.to_string(event.type), payload)
            nil -> activity_frame(event)
          end

        Chat.child_event?(chat, event, event.root_run_id) ->
          activity_frame(event)

        true ->
          nil
      end
    end

    defp activity_frame(event) do
      if activity = Activity.from_event(event),
        do: scoped_frame(event, "activity", %{activity: activity})
    end

    defp scoped_frame(event, name, payload) do
      data = Map.merge(payload, %{run_id: event.root_run_id, request_id: event.request_id})
      frame(Event.cursor(event), name, data)
    end

    defp public_payload(chat, %Event{type: type} = event)
         when type in [:text_delta, :commentary_delta] do
      case Chat.delta(chat, event) do
        {_, text} -> %{text: text}
        nil -> nil
      end
    end

    defp public_payload(_chat, %Event{type: :server_request_cancelled, payload: payload}),
      do: %{status: Chat.cancellation_confirmation(payload) || :unconfirmed}

    defp public_payload(_chat, %Event{type: :server_request_queued, payload: payload}),
      do: Map.take(payload, [:position])

    defp public_payload(_chat, %Event{type: :run_failed, payload: payload, run_id: run_id}),
      do: %{error: Chat.failure(run_id, payload).error}

    defp public_payload(_chat, %Event{type: :run_started} = event) do
      if activity = Activity.from_event(event), do: %{activity: activity}, else: %{}
    end

    defp public_payload(_chat, %Event{type: :approval_requested, payload: payload}),
      do: %{pending: Review.pending(payload)}

    defp public_payload(_chat, %Event{type: :approval_decided, payload: payload}),
      do: Review.decision(payload)

    defp public_payload(_chat, %Event{type: :deferred_result_supplied, payload: payload}),
      do: Review.supplied(payload)

    defp public_payload(_chat, %Event{type: type}) when type in [:run_finished, :run_paused],
      do: %{}

    defp public_payload(_chat, _event), do: nil

    defp snapshot(chat, rows) do
      answer = Chat.draft(chat)
      commentary = Chat.draft(chat, :commentary)

      frame(chat.cursor, "snapshot", %{
        rows: rows,
        status: chat.status,
        active_run_id: chat.active_run_id,
        blocked: chat.blocked,
        failure: chat.failure,
        output_guarded: chat.guarded?,
        draft: if(is_binary(answer), do: answer),
        draft_omitted: answer == :omitted,
        commentary: if(is_binary(commentary), do: commentary),
        commentary_omitted: commentary == :omitted,
        turns: Enum.map(chat.turns, &Map.take(&1, [:run_id, :request_id, :status])),
        approvals:
          Enum.map(chat.approvals, &Map.take(&1, [:run_id, :approval_id, :tool_name, :call_ref])),
        deferrals: chat.deferrals,
        activities: chat.activities
      })
    end

    defp frame(id, event, data),
      do: ["id: ", id, "\nevent: ", event, "\ndata: ", Jason.encode!(data), "\n\n"]

    defp now, do: System.monotonic_time(:millisecond)
  end
end
