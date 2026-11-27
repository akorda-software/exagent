defmodule ExAgent.Run.StreamGuard do
  @moduledoc false

  import Bitwise, only: [band: 2]
  alias ExAgent.{Guardrail, RequestError, Retention}
  alias ExAgent.Continuation.GuardrailEvidence
  alias ExAgent.Message.{Part, Response}
  alias ExAgent.Observability.OpenTelemetry, as: OTel
  alias ExAgent.Run.Capabilities

  defmodule Rejection do
    @moduledoc false
    defstruct [:reason, :hash, terminal?: false]
  end

  @channels [:text_delta, :commentary_delta]
  @chunk_limit 65_536
  @digest_batch_bytes 256
  @close_grace_ms 100

  def pull_ref, do: Process.get({__MODULE__, :pull_ref})

  def new(state) do
    case Enum.filter(state.guardrails, &(&1.stage == :stream)) do
      [] ->
        nil

      [first | rest] = rules ->
        %{max_bytes: bytes, max_ms: ms} = first.window

        {bytes, ms} =
          Enum.reduce(rest, {bytes, ms}, fn %{window: window}, {bytes, ms} ->
            {min(bytes, window.max_bytes), min(ms, window.max_ms)}
          end)

        %{
          checks: %{guardrails: rules, execution_scope: state.execution_scope},
          bytes: bytes,
          ms: ms,
          payload_limit: state.max_payload_bytes
        }
    end
  end

  def filter(nil, _kind, result), do: result

  def filter(guard, :sync, {:ok, %Response{} = response, _model} = result) do
    case response(guard, response) do
      :ok -> result
      {:error, reason} -> rejected(reason, response, true)
    end
  end

  def filter(guard, :sync, {:error, error}), do: check_error(guard, error)

  def filter(guard, :stream, source) do
    Stream.resource(fn -> open(guard, source) end, &next/1, &close/1)
  end

  def response(nil, _response), do: :ok

  def response(guard, %Response{} = response) do
    with :ok <- Retention.check(response, guard.payload_limit, :response) do
      response.parts
      |> Enum.reduce_while({:ok, empty()}, fn
        %Part.Text{content: content, phase: phase}, {:ok, window} ->
          validate_content(guard, window, Part.Text.delta_type(phase), content)

        _, acc ->
          {:cont, acc}
      end)
      |> case do
        {:ok, window} -> check(guard, window)
        error -> error
      end
    end
  end

  def rewritten_response(_guard, %Response{parts: parts}, %Response{parts: parts}), do: :ok
  def rewritten_response(guard, _, response), do: response(guard, response)

  # Recording callbacks can replace the live value before it reaches the
  # cassette and the caller. Review replacements before retaining either.
  def rewritten_event(nil, _event, _replacement), do: :ok
  def rewritten_event(_guard, event, event), do: :ok

  def rewritten_event(guard, _, {type, text}) when type in @channels do
    case validate_content(guard, empty(), type, text) do
      {:cont, {:ok, window}} -> check(guard, window)
      {:halt, error} -> error
    end
  end

  def rewritten_event(_guard, _, _), do: :ok

  def rejected(reason, response \\ nil, terminal? \\ false) do
    reason =
      case reason do
        %Rejection{} -> %{reason | terminal?: terminal?}
        _ -> reason
      end

    # The provider's reply can supply accounting independent of the withheld text.
    partial = if response && response.usage, do: %Response{parts: [], usage: response.usage}

    {:error, %RequestError{provider: nil, reason: reason, partial_response: partial}}
  end

  defp check_error(guard, error) do
    error = RequestError.wrap(error)

    case error.partial_response do
      %Response{} = response ->
        case response(guard, response) do
          :ok ->
            {:error, diagnostic_error(error)}

          {:error, reason} ->
            terminal? = match?({:incomplete_response, _}, error.reason)
            rejected(reason, response, terminal?)
        end

      _ ->
        {:error, diagnostic_error(%{error | partial_response: nil})}
    end
  end

  # Provider diagnostics may echo generated text outside the response envelope.
  defp diagnostic_error(error),
    do: %{error | body: nil, details: nil, model: nil, reason: diagnostic_reason(error.reason, 0)}

  defp diagnostic_reason(reason, _) when is_atom(reason) or is_number(reason), do: reason

  defp diagnostic_reason(reason, depth)
       when is_tuple(reason) and tuple_size(reason) <= 8 and depth < 4 do
    reason |> Tuple.to_list() |> Enum.map(&diagnostic_reason(&1, depth + 1)) |> List.to_tuple()
  end

  defp diagnostic_reason(_, _), do: :model_request_failed

  defp open(guard, source) do
    owner = self()
    ref = make_ref()
    context = OTel.capture_context()

    {pid, monitor} =
      :erlang.spawn_opt(fn -> produce(source, owner, ref, context) end, [:link, :monitor])

    %{
      guard: guard,
      pid: pid,
      monitor: monitor,
      ref: ref,
      waiting?: false,
      done?: false,
      chunk: nil,
      window: empty(),
      digest: {nil, nil}
    }
  end

  # The producer has at most one outstanding pull. Review stays in the run's
  # process even if the adapter blocks waiting for its next event.
  defp produce(source, owner, ref, context) do
    owner_monitor = Process.monitor(owner)
    Process.put({__MODULE__, :pull_ref}, ref)

    OTel.with_context(context, fn ->
      case demand(ref, owner_monitor) do
        {:cont, _} ->
          Enum.reduce_while(source, :ok, fn event, _ ->
            send(owner, {ref, :event, event})
            demand(ref, owner_monitor)
          end)

        {:halt, _} ->
          :ok
      end
    end)
  catch
    _, _ -> send(owner, {ref, :event, {:error, :model_request_failed}})
  end

  defp demand(ref, monitor) do
    receive do
      {^ref, :pull} -> {:cont, :ok}
      {^ref, :close} -> {:halt, :ok}
      {:DOWN, ^monitor, :process, _, _} -> {:halt, :ok}
    end
  end

  defp next(%{done?: true} = state), do: {:halt, state}
  defp next(%{chunk: nil, window: window} = state), do: collect(state, window)

  defp next(%{chunk: chunk, window: window} = state),
    do: buffer(%{state | chunk: nil}, window, chunk)

  # Keep the window in the collecting loop until there is a delivery.
  defp collect(state, window) do
    case remaining(window.deadline) do
      0 -> flush(state, window)
      timeout -> pull(state, window, timeout)
    end
  end

  defp pull(%{ref: ref, monitor: monitor} = state, window, timeout) do
    unless state.waiting?, do: send(state.pid, {ref, :pull})

    receive do
      {^ref, :event, event} ->
        state = if state.waiting?, do: %{state | waiting?: false}, else: state
        event(event, state, window)

      {:DOWN, ^monitor, :process, _, _} ->
        event({:error, :incomplete_stream}, %{state | monitor: nil}, window)
    after
      timeout -> flush(%{state | waiting?: true}, window)
    end
  end

  defp event({type, text} = event, state, window) when type in @channels and is_binary(text) do
    cond do
      byte_size(text) > @chunk_limit ->
        terminate(state, [rejected(Retention.error(:stream, byte_size(text), @chunk_limit))])

      not String.valid?(text) ->
        terminate(state, [rejected(:invalid_stream_event)])

      text == "" ->
        collect(state, window)

      true ->
        buffer(state, window, event)
    end
  end

  defp event({:response, %Response{} = response, _model} = terminal, state, window) do
    deliver_terminal(
      state,
      window,
      fn accepted ->
        with :ok <- Retention.check(response, state.guard.payload_limit, :response),
             :ok <- check_terminal(state.guard, digest_window(state.digest, accepted), response) do
          terminal
        else
          {:error, reason} -> rejected(reason, response, true)
        end
      end,
      response
    )
  end

  defp event({:error, error}, state, window) do
    error = RequestError.wrap(error)
    response = if is_struct(error.partial_response, Response), do: error.partial_response

    complete? =
      match?({:incomplete_response, _}, error.reason) or error.reason == :context_overflow

    deliver_terminal(
      state,
      window,
      fn _ -> check_error(state.guard, error) end,
      response,
      complete?
    )
  end

  defp event(other, state, window), do: {[other], %{state | window: window}}

  defp deliver_terminal(state, window, terminal, response, complete? \\ true) do
    case review(state.guard, window) do
      {:ok, value} ->
        terminate(state, :lists.reverse(window.events, [terminal.(value)]))

      {:error, reason} ->
        terminate(state, [rejected(reason, response, complete?)])
    end
  end

  defp check_terminal(guard, digest, response) do
    # Adapters can coalesce deltas or replace the terminal entirely. Compare
    # each phase without retaining a second copy of the earlier windows.
    with {:ok, terminal_digest} <- digest_parts(response.parts) do
      if same_digest?(digest, terminal_digest), do: :ok, else: response(guard, response)
    end
  end

  defp digest_parts(parts) do
    Enum.reduce_while(parts, {:ok, {nil, nil}}, fn
      %Part.Text{phase: :commentary, content: content}, {:ok, {text, commentary}}
      when is_binary(content) ->
        {:cont, {:ok, {text, hash_update(commentary, content)}}}

      %Part.Text{content: content}, {:ok, {text, commentary}} when is_binary(content) ->
        {:cont, {:ok, {hash_update(text, content), commentary}}}

      %Part.Text{}, _ ->
        {:halt, {:error, :invalid_stream_event}}

      _, acc ->
        {:cont, acc}
    end)
  end

  # Reuse each accepted phase binary. Small windows share a SHA-256 update.
  # The digest keeps less than one batch per phase, independent of the window.
  defp digest_window({text, commentary}, value),
    do: {digest_bytes(text, value.text), digest_bytes(commentary, value.commentary)}

  defp digest_bytes(digest, ""), do: digest
  defp digest_bytes(nil, bytes), do: digest_bytes({nil, 0, []}, bytes)

  defp digest_bytes({context, size, chunks}, bytes) do
    size = size + byte_size(bytes)

    if size >= @digest_batch_bytes do
      data = if chunks == [], do: bytes, else: :lists.reverse(chunks, [bytes])
      {hash_update(context, data), 0, []}
    else
      {context, size, [bytes | chunks]}
    end
  end

  defp hash_update(digest, ""), do: digest
  defp hash_update(nil, bytes), do: :crypto.hash_update(:crypto.hash_init(:sha256), bytes)
  defp hash_update(digest, bytes), do: :crypto.hash_update(digest, bytes)

  defp same_digest?({text, commentary}, {terminal_text, terminal_commentary}),
    do:
      digest_final(text) == hash_final(terminal_text) and
        digest_final(commentary) == hash_final(terminal_commentary)

  defp hash_final(nil), do: nil
  defp hash_final(digest), do: :crypto.hash_final(digest)

  defp digest_final(nil), do: nil
  defp digest_final({context, 0, []}), do: hash_final(context)
  defp digest_final({nil, _, chunks}), do: :crypto.hash(:sha256, :lists.reverse(chunks))

  defp digest_final({context, _, chunks}),
    do: context |> hash_update(:lists.reverse(chunks)) |> hash_final()

  defp buffer(state, window, event) do
    if remaining(window.deadline) == 0 do
      flush(%{state | chunk: pending_chunk(event)}, window)
    else
      {window, rest} = add(state.guard, window, event)

      if rest != nil or window.bytes == state.guard.bytes,
        do: flush(%{state | chunk: pending_chunk(rest)}, window),
        else: collect(state, window)
    end
  end

  defp pending_chunk(nil), do: nil

  # The remainder may share a single admitted delta across pulls. It must
  # release a larger adapter buffer before downstream demand can suspend us.
  defp pending_chunk(event), do: detach(event, @chunk_limit)

  defp detach({type, text} = event, limit) do
    if :binary.referenced_byte_size(text) > limit, do: {type, :binary.copy(text)}, else: event
  end

  defp flush(state, window) do
    case review(state.guard, window) do
      {:ok, value} ->
        {ordered(window.events),
         %{state | window: empty(), digest: digest_window(state.digest, value)}}

      {:error, reason} ->
        terminate(state, [rejected(reason)])
    end
  end

  defp ordered([_] = events), do: events
  defp ordered(events), do: :lists.reverse(events)

  defp terminate(state, events) do
    # Cancel before offering the terminal downstream, where demand can pause.
    close(state)

    {events,
     %{state | done?: true, monitor: nil, window: empty(), chunk: nil, digest: {nil, nil}}}
  end

  defp close(%{monitor: nil}), do: :ok

  defp close(%{pid: pid, ref: ref, monitor: monitor}) do
    Process.unlink(pid)
    send(pid, {ref, :close})

    receive do
      {:DOWN, ^monitor, :process, ^pid, _} -> :ok
    after
      @close_grace_ms ->
        Process.exit(pid, :kill)
        receive do: ({:DOWN, ^monitor, :process, ^pid, _} -> :ok)
    end

    receive do
      {^ref, :event, _} -> :ok
    after
      0 -> :ok
    end
  end

  defp remaining(nil), do: :infinity
  defp remaining(deadline), do: max(deadline - now(), 0)
  defp now, do: System.monotonic_time(:millisecond)
  defp empty, do: %{bytes: 0, deadline: nil, events: []}

  defp add(_guard, window, {_, ""}), do: {window, nil}

  defp add(guard, window, {_, text} = event) when byte_size(text) <= guard.bytes - window.bytes,
    do: {append(guard, window, event), nil}

  defp add(guard, window, {type, text} = event) do
    size = utf8_prefix(text, guard.bytes - window.bytes)

    if size == 0 do
      {window, event}
    else
      {part, rest} = :erlang.split_binary(text, size)
      {append(guard, window, {type, part}), {type, rest}}
    end
  end

  defp append(guard, window, {_, text} = event) do
    %{
      bytes: window.bytes + byte_size(text),
      deadline: window.deadline || now() + guard.ms,
      events: [detach(event, byte_size(text)) | window.events]
    }
  end

  defp utf8_prefix(_text, 0), do: 0

  defp utf8_prefix(text, limit) do
    if band(:binary.at(text, limit), 0xC0) == 0x80,
      do: utf8_prefix(text, limit - 1),
      else: limit
  end

  defp validate_content(guard, window, type, text) do
    if is_binary(text) and String.valid?(text) do
      case check_content(guard, window, {type, text}) do
        {:ok, window} -> {:cont, {:ok, window}}
        error -> {:halt, error}
      end
    else
      {:halt, {:error, :invalid_stream_event}}
    end
  end

  defp check_content(guard, window, event) do
    {window, rest} = add(guard, window, event)

    if rest == nil do
      {:ok, window}
    else
      with :ok <- check(guard, window), do: check_content(guard, empty(), rest)
    end
  end

  defp check(guard, window) do
    with {:ok, _} <- review(guard, window), do: :ok
  end

  defp review(_guard, %{bytes: 0}), do: {:ok, %{text: "", commentary: ""}}

  defp review(guard, %{events: events}) do
    value = window_value(events)

    case Capabilities.check_guardrails(guard.checks, :stream, value, false) do
      :ok ->
        {:ok, value}

      {:error, {:guardrail_tripped, _, :stream, _} = reason} ->
        {:error, %Rejection{reason: reason, hash: GuardrailEvidence.output_hash(value)}}

      {:error, {:capability_failed, Guardrail, :stream, _}} ->
        reason = {:capability_failed, Guardrail, :stream, :guardrail_check_failed}
        {:error, %Rejection{reason: reason, hash: GuardrailEvidence.output_hash(value)}}

      decision ->
        decision
    end
  end

  defp window_value([{:text_delta, chunk}]), do: %{text: chunk, commentary: ""}
  defp window_value([{:commentary_delta, chunk}]), do: %{text: "", commentary: chunk}
  defp window_value(events), do: window_value(events, [], [])

  defp window_value([{:text_delta, chunk} | events], text, commentary),
    do: window_value(events, [chunk | text], commentary)

  defp window_value([{:commentary_delta, chunk} | events], text, commentary),
    do: window_value(events, text, [chunk | commentary])

  defp window_value([], text, commentary),
    do: %{text: join(text), commentary: join(commentary)}

  defp join([]), do: ""
  defp join([chunk]), do: chunk
  defp join(chunks), do: IO.iodata_to_binary(chunks)
end
