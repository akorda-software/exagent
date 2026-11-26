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
  @close_grace_ms 100

  def pull_ref, do: Process.get({__MODULE__, :pull_ref})

  def new(state) do
    case Enum.filter(state.guardrails, &(&1.stage == :stream)) do
      [] ->
        nil

      rules ->
        %{
          checks: %{guardrails: rules, execution_scope: state.execution_scope},
          bytes: rules |> Enum.map(& &1.window.max_bytes) |> Enum.min(),
          ms: rules |> Enum.map(& &1.window.max_ms) |> Enum.min(),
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
      digest: Map.new(@channels, &{&1, :crypto.hash_init(:sha256)})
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
  defp next(%{chunk: {type, text}} = state), do: buffer(state, type, text)

  defp next(state) do
    case remaining(state.window.deadline) do
      0 -> flush(state)
      timeout -> pull(state, timeout)
    end
  end

  defp pull(%{ref: ref, monitor: monitor} = state, timeout) do
    state =
      if state.waiting? do
        state
      else
        send(state.pid, {ref, :pull})
        %{state | waiting?: true}
      end

    receive do
      {^ref, :event, event} ->
        event(event, %{state | waiting?: false})

      {:DOWN, ^monitor, :process, _, _} ->
        event({:error, :incomplete_stream}, %{state | monitor: nil})
    after
      timeout -> flush(state)
    end
  end

  defp event({type, text}, state) when type in @channels and is_binary(text) do
    cond do
      byte_size(text) > @chunk_limit ->
        terminate(state, rejected(Retention.error(:stream, byte_size(text), @chunk_limit)))

      not String.valid?(text) ->
        terminate(state, rejected(:invalid_stream_event))

      text == "" ->
        {[], state}

      true ->
        text = Retention.detach_binary(text)
        state = %{state | digest: Map.update!(state.digest, type, &:crypto.hash_update(&1, text))}
        buffer(state, type, text)
    end
  end

  defp event({:response, %Response{} = response, _model} = terminal, state) do
    deliver_terminal(
      state,
      fn ->
        with :ok <- Retention.check(response, state.guard.payload_limit, :response),
             :ok <- check_terminal(state, response) do
          terminal
        else
          {:error, reason} -> rejected(reason, response, true)
        end
      end,
      response
    )
  end

  defp event({:error, error}, state) do
    error = RequestError.wrap(error)
    response = if is_struct(error.partial_response, Response), do: error.partial_response

    complete? =
      match?({:incomplete_response, _}, error.reason) or error.reason == :context_overflow

    deliver_terminal(state, fn -> check_error(state.guard, error) end, response, complete?)
  end

  defp event(other, state), do: {[other], state}

  defp deliver_terminal(state, terminal, response, complete? \\ true) do
    case check(state.guard, state.window) do
      :ok ->
        %{window: window} = state
        terminate(state, terminal.(), Enum.reverse(window.events))

      {:error, reason} ->
        terminate(state, rejected(reason, response, complete?))
    end
  end

  defp check_terminal(state, response) do
    # Adapters can coalesce deltas or replace the terminal entirely. Compare
    # each phase without retaining a second copy of the earlier windows.
    initial = Map.new(@channels, &{&1, :crypto.hash_init(:sha256)})

    with {:ok, digests} <- digest_parts(response.parts, initial) do
      if Enum.all?(
           @channels,
           &(:crypto.hash_final(digests[&1]) == :crypto.hash_final(state.digest[&1]))
         ),
         do: :ok,
         else: response(state.guard, response)
    end
  end

  defp digest_parts(parts, initial) do
    Enum.reduce_while(parts, {:ok, initial}, fn
      %Part.Text{content: content, phase: phase}, {:ok, digests} when is_binary(content) ->
        next =
          Map.update!(digests, Part.Text.delta_type(phase), &:crypto.hash_update(&1, content))

        {:cont, {:ok, next}}

      %Part.Text{}, _ ->
        {:halt, {:error, :invalid_stream_event}}

      _, acc ->
        {:cont, acc}
    end)
  end

  defp buffer(state, type, text) do
    if remaining(state.window.deadline) == 0 do
      flush(%{state | chunk: {type, text}})
    else
      {window, rest} = add(state.guard, state.window, type, text)
      state = %{state | window: window, chunk: if(rest != "", do: {type, rest})}

      if rest != "" or window.bytes == state.guard.bytes,
        do: flush(state),
        else: {[], state}
    end
  end

  defp flush(state) do
    case check(state.guard, state.window) do
      :ok -> {Enum.reverse(state.window.events), %{state | window: empty()}}
      {:error, reason} -> terminate(state, rejected(reason))
    end
  end

  defp terminate(state, event, earlier \\ []) do
    # Cancel before offering the terminal downstream, where demand can pause.
    close(state)
    {earlier ++ [event], %{state | done?: true, monitor: nil, window: empty(), chunk: nil}}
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

  defp add(_guard, window, _type, ""), do: {window, ""}

  defp add(guard, window, type, text) do
    size = utf8_prefix(text, guard.bytes - window.bytes)

    if size == 0 do
      {window, text}
    else
      {part, rest} = :erlang.split_binary(text, size)
      part = Retention.detach_binary(part)

      {%{
         bytes: window.bytes + size,
         deadline: window.deadline || now() + guard.ms,
         events: [{type, part} | window.events]
       }, rest}
    end
  end

  defp utf8_prefix(text, limit) when byte_size(text) <= limit, do: byte_size(text)
  defp utf8_prefix(_text, 0), do: 0

  defp utf8_prefix(text, limit) do
    if band(:binary.at(text, limit), 0xC0) == 0x80,
      do: utf8_prefix(text, limit - 1),
      else: limit
  end

  defp validate_content(guard, window, type, text) do
    if is_binary(text) and String.valid?(text) do
      case check_content(guard, window, type, text) do
        {:ok, window} -> {:cont, {:ok, window}}
        error -> {:halt, error}
      end
    else
      {:halt, {:error, :invalid_stream_event}}
    end
  end

  defp check_content(guard, window, type, text) do
    {window, rest} = add(guard, window, type, text)

    if rest == "" do
      {:ok, window}
    else
      with :ok <- check(guard, window), do: check_content(guard, empty(), type, rest)
    end
  end

  defp check(_guard, %{bytes: 0}), do: :ok

  defp check(guard, %{events: events}) do
    {text, commentary} =
      Enum.reduce(events, {[], []}, fn
        {:text_delta, chunk}, {text, commentary} -> {[chunk | text], commentary}
        {:commentary_delta, chunk}, {text, commentary} -> {text, [chunk | commentary]}
      end)

    value = %{text: IO.iodata_to_binary(text), commentary: IO.iodata_to_binary(commentary)}

    case Capabilities.check_guardrails(guard.checks, :stream, value, false) do
      {:error, {:guardrail_tripped, _, :stream, _} = reason} ->
        {:error, %Rejection{reason: reason, hash: GuardrailEvidence.output_hash(value)}}

      {:error, {:capability_failed, Guardrail, :stream, _}} ->
        reason = {:capability_failed, Guardrail, :stream, :guardrail_check_failed}
        {:error, %Rejection{reason: reason, hash: GuardrailEvidence.output_hash(value)}}

      decision ->
        decision
    end
  end
end
