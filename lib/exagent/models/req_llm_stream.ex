defmodule ExAgent.Models.ReqLLMStream do
  @moduledoc false
  alias ExAgent.Model
  alias ExAgent.Message.Part.Text
  alias ExAgent.Models.ReqLLM.ResponsesPhase
  alias ExAgent.Observability.OpenTelemetry
  alias ReqLLM.{StreamChunk, StreamResponse}
  require Model

  @chunk_bytes 65_536
  @response_bytes 1_048_576
  @chunks 4096
  @shutdown_grace 100

  # A demand acknowledges the previous delta, not receipt in an unbounded mailbox.
  # The producer owns creation and consumption so death before handle registration
  # still uses the backend's ordinary linked-owner lifecycle.
  def new(operation, timeout, run_deadline) do
    Stream.resource(
      fn -> open(operation, min(run_deadline || :infinity, now() + timeout)) end,
      &next/1,
      &close/1
    )
  end

  def process(stream, emit, profile) do
    key = make_ref()
    Process.put(key, {0, 0, false})

    try do
      StreamResponse.process_stream(stream,
        on_chunk: fn chunk ->
          {count, bytes, finish?} = Process.get(key)
          size = :erlang.external_size(chunk)

          cond do
            size > @chunk_bytes -> fail!({:stream_limit, :chunk_bytes})
            count + 1 > @chunks -> fail!({:stream_limit, :chunks})
            bytes + size > @response_bytes -> fail!({:stream_limit, :response_bytes})
            true -> Process.put(key, {count + 1, bytes + size, finish? or finish_chunk?(chunk)})
          end

          emit_content(chunk, emit, profile)
        end,
        on_thinking: fn text -> emit.({:thinking_delta, text}) end,
        on_tool_call: fn chunk -> emit_tool_start(chunk, emit) end,
        on_meta: fn chunk -> emit_tool_fragment(chunk, emit) end
      )
      |> reject_inferred_finish(elem(Process.get(key), 2))
      |> unwrap_http_error()
    after
      Process.delete(key)
      close_backend(stream)
    end
  end

  defp emit_content(%StreamChunk{type: :content, text: text, metadata: meta}, emit, profile)
       when is_binary(text) do
    phase = if profile == :openai_responses_v1, do: ResponsesPhase.phase(meta)
    emit.({Text.delta_type(phase), text})
  end

  defp emit_content(_, _, _), do: :ok

  # Stock can synthesize :stop on [DONE] without a model finish. Keep success
  # only when a public decoded chunk supplied a finish reason.
  defp finish_chunk?(%{type: :meta, metadata: %{finish_reason: finish}}), do: not is_nil(finish)
  defp finish_chunk?(_), do: false

  defp reject_inferred_finish({:ok, %{finish_reason: finish} = response}, false)
       when Model.complete_finish?(finish),
       do: {:ok, %{response | finish_reason: nil}}

  defp reject_inferred_finish(result, _), do: result

  # Only the stock wrapper carrying a direct HTTP failure has a known status.
  def unwrap_http_error(
        {:error,
         %ReqLLM.Error.API.Stream{
           cause: %ReqLLM.Error.API.Request{status: status, cause: nil} = cause
         }}
      )
      when is_integer(status) and status in 400..599,
      do: {:error, cause}

  def unwrap_http_error(result), do: result

  # A tool call opens with its name; providers that stream arguments then send
  # meta chunks with raw JSON fragments. A call delivered whole carries its
  # arguments at once.
  defp emit_tool_start(%{name: name, arguments: args, metadata: meta}, emit)
       when is_binary(name) do
    fragment =
      if is_map(args) and map_size(args) > 0 and
           not Map.get(meta || %{}, :expects_arg_fragments, false),
         do: Jason.encode!(args),
         else: ""

    emit.(
      {:tool_call_delta,
       %{
         index: tool_index(meta),
         name: name,
         fragment: fragment,
         arguments_codec: :arguments_envelope
       }}
    )
  end

  defp emit_tool_start(_chunk, _emit), do: :ok

  defp emit_tool_fragment(
         %{metadata: %{tool_call_args: %{index: index, fragment: fragment}}},
         emit
       )
       when is_binary(fragment) and fragment != "" do
    emit.({:tool_call_delta, %{index: index, name: nil, fragment: fragment}})
  end

  defp emit_tool_fragment(_chunk, _emit), do: :ok

  defp tool_index(%{index: index}) when is_integer(index), do: index
  defp tool_index(_), do: 0

  defp open(operation, deadline) do
    owner = self()
    ref = make_ref()
    context = OpenTelemetry.capture_context()

    {guardian, monitor} =
      spawn_monitor(fn ->
        Process.flag(:trap_exit, true)
        owner_monitor = Process.monitor(owner)
        guardian = self()

        worker =
          spawn_link(fn ->
            receive do
              {^ref, :start} ->
                register = fn stream ->
                  send(guardian, {ref, :register, stream})
                  receive do: ({^ref, :registered} -> :ok)
                end

                emit = fn event ->
                  send(owner, {ref, :delta, event})
                  receive do: ({^ref, :demand} -> :ok)
                end

                result =
                  try do
                    OpenTelemetry.with_context(context, fn -> operation.(register, emit) end)
                  catch
                    _, _ -> error(:model_request_failed)
                  end

                send(guardian, {ref, :result, result, now()})
            end
          end)

        send(owner, {ref, :ready, worker})

        guard(%{
          owner: owner,
          owner_monitor: owner_monitor,
          worker: worker,
          ref: ref,
          deadline: deadline,
          stream: nil,
          result: nil
        })
      end)

    receive do
      {^ref, :ready, worker} ->
        %{
          guardian: guardian,
          monitor: monitor,
          worker: worker,
          ref: ref,
          first: true,
          done: false
        }

      {:DOWN, ^monitor, :process, ^guardian, _} ->
        %{guardian: guardian, monitor: nil, ref: ref, done: false, failed: true}
    end
  end

  defp next(%{done: true} = state), do: {:halt, state}
  defp next(%{failed: true} = state), do: {[error(:model_request_failed)], %{state | done: true}}

  defp next(state) do
    %{ref: ref, guardian: guardian, monitor: monitor} = state
    cancel_ref = ExAgent.Run.StreamGuard.pull_ref()

    if state.first,
      do: send(guardian, {ref, :start}),
      else: send(state.worker, {ref, :demand})

    receive do
      {^cancel_ref, :close} when is_reference(cancel_ref) ->
        # The guard's pull is waiting on the stock bridge. Return control to
        # the enumerable so its usual cleanup can close the HTTP request.
        send(self(), {cancel_ref, :close})
        {[error(:cancelled)], %{state | done: true}}

      {^ref, :delta, event} ->
        {[event], %{state | first: false}}

      {^ref, :terminal, event} ->
        {[event], %{state | done: true}}

      {:DOWN, ^monitor, :process, ^guardian, _} ->
        {[error(:model_request_failed)], %{state | done: true, monitor: nil}}
    end
  end

  defp guard(state) do
    %{ref: ref, owner: owner, owner_monitor: owner_monitor, worker: worker} = state

    receive do
      {^ref, :start} ->
        if Process.alive?(owner) and remaining(state.deadline) > 0 do
          send(worker, {ref, :start})
          guard(state)
        else
          finish(state, error({:timeout, :total}))
        end

      {^ref, :register, stream} ->
        send(worker, {ref, :registered})
        guard(%{state | stream: stream})

      {^ref, :result, result, completed_at} ->
        result = if completed_at < state.deadline, do: result, else: error({:timeout, :total})
        guard(%{state | result: result})

      {:EXIT, ^worker, reason} ->
        close_backend(state.stream)

        result =
          if reason == :normal and state.result,
            do: state.result,
            else: error(:model_request_failed)

        send(owner, {ref, :terminal, result})

      {^ref, :close} ->
        stop(state)

      {:DOWN, ^owner_monitor, :process, ^owner, _} ->
        stop(state)
    after
      remaining(state.deadline) -> finish(state, error({:timeout, :total}))
    end
  end

  defp finish(state, result) do
    stop(state)
    send(state.owner, {state.ref, :terminal, result})
  end

  defp stop(state) do
    Process.exit(state.worker, :shutdown)

    receive do
      {:EXIT, worker, _} when worker == state.worker -> :ok
    after
      @shutdown_grace ->
        stop_stream_servers(state.worker)
        Process.exit(state.worker, :kill)
        receive do: ({:EXIT, worker, _} when worker == state.worker -> :ok)
    end

    close_backend(state.stream)
  end

  defp stop_stream_servers(worker) do
    # Stock ReqLLM starts its StreamServer linked to the producer, before it
    # exposes a response handle. A parent exit of :killed makes that GenServer
    # report its request state. Freeze the producer so it cannot start another
    # server between the link check and the untrappable kill.
    :erlang.suspend_process(worker)

    case Process.info(worker, :links) do
      {:links, links} ->
        for pid <- links,
            is_pid(pid),
            :proc_lib.translate_initial_call(pid) == {ReqLLM.StreamServer, :init, 1},
            do: stop_stream_server(pid)

      nil ->
        :ok
    end
  catch
    # The original shutdown can have already reaped the producer.
    :error, :badarg -> :ok
  end

  defp stop_stream_server(pid) do
    GenServer.stop(pid, :shutdown, @shutdown_grace)
  catch
    :exit, _ ->
      # A busy StreamServer may miss the grace period. A direct kill bypasses
      # its GenServer error report and releases its linked transport.
      monitor = Process.monitor(pid)
      Process.exit(pid, :kill)
      receive do: ({:DOWN, ^monitor, :process, ^pid, _} -> :ok)
  end

  defp close(%{monitor: nil} = state), do: flush(state.ref)

  defp close(state) do
    send(state.guardian, {state.ref, :close})
    monitor = state.monitor
    receive do: ({:DOWN, ^monitor, :process, _, _} -> :ok)
    flush(state.ref)
  end

  defp close_backend(nil), do: :ok

  defp close_backend(stream) do
    StreamResponse.close(stream)
  catch
    :exit, _ -> :ok
  end

  defp flush(ref) do
    receive do
      {^ref, _, _} -> flush(ref)
    after
      0 -> :ok
    end
  end

  defp error(reason), do: {:error, %ExAgent.RequestError{provider: :req_llm, reason: reason}}
  defp fail!(reason), do: throw({:req_llm_adapter, reason})
  defp now, do: System.monotonic_time(:millisecond)
  defp remaining(deadline), do: max(deadline - now(), 0)
end
