defmodule G3.MediaSupport do
  alias ExAgent.{Media, Message, RequestError, RunError, UsageLimits}
  alias ExAgent.Message.Usage

  @billable [:transcriptions, :speech, :images, :responses, :messages]

  def fixture(name), do: File.read!(Path.join([__DIR__, "fixtures", name]))

  def check!(true, _), do: :ok
  def check!(false, stage), do: fail!(stage, :assertion_failed)

  def ok!({:ok, result}, _), do: result
  def ok!({:error, reason}, stage), do: fail!(stage, reason)
  def ok!(:error, stage), do: fail!(stage, :invalid_data)

  def fail!(stage, reason), do: throw({:media_qualification_failed, stage, failure(reason)})

  defp failure(%RunError{reason: {:model_request_failed, %RequestError{} = error}}),
    do: failure(error)

  defp failure(%RunError{reason: reason}), do: failure(reason)

  defp failure(%struct{status: status, reason: reason})
       when struct in [Media.Error, RequestError],
       do: Map.put(failure(reason), :status, status)

  defp failure({name, detail}) when is_atom(name) and is_atom(detail),
    do: %{reason: name, detail: detail}

  defp failure({name, _}) when is_atom(name), do: failure(name)
  defp failure({name, _, _}) when is_atom(name), do: failure(name)
  defp failure(name) when is_atom(name), do: %{reason: name}
  defp failure(_), do: %{reason: :unclassified}

  def run_case(name, artifacts, run) do
    {:ok, trace} = Agent.start_link(fn -> %{requests: [], estimates: []} end)
    handler = {__MODULE__, make_ref()}
    :ok = :telemetry.attach(handler, [:finch, :request, :start], &__MODULE__.observe/4, trace)

    outcome =
      try do
        %{accepted: true, checks: run.(trace, artifacts)}
      rescue
        error ->
          [{module, function, _, location} | _] = __STACKTRACE__

          %{
            accepted: false,
            failure: %{
              reason: error.__struct__,
              at: "#{inspect(module)}.#{function}:#{location[:line]}"
            }
          }
      catch
        {:media_qualification_failed, stage, reason} ->
          %{accepted: false, failure: Map.put(reason, :stage, stage)}
      after
        :telemetry.detach(handler)
      end

    state = Agent.get(trace, & &1)
    Agent.stop(trace)
    counts = Enum.frequencies_by(state.requests, &elem(&1, 0))
    billed = state.requests |> Enum.count(&(elem(&1, 0) in @billable))

    Map.merge(outcome, %{
      name: name,
      requests: counts,
      estimated_subtotal_usd: Float.round(Enum.sum(state.estimates) + 0.0, 8),
      unpriced_requests: max(billed - length(state.estimates), 0)
    })
  end

  # Requests are observed in memory only. Files API IDs are
  # needed to compare history and clean up uploads. They never enter a receipt.
  def observe([:finch, :request, :start], _, %{request: request}, trace) do
    if route = route(request) do
      projection = project(route, request.body)

      Agent.update(
        trace,
        &update_in(&1.requests, fn requests -> [{route, projection} | requests] end)
      )
    end
  end

  defp route(%Finch.Request{host: "api.openai.com", path: path}) do
    case path do
      "/v1/audio/transcriptions" -> :transcriptions
      "/v1/audio/speech" -> :speech
      "/v1/images/generations" -> :images
      "/v1/responses" -> :responses
      _ -> :other
    end
  end

  defp route(%Finch.Request{host: "api.anthropic.com", method: method, path: path}) do
    case {method, path} do
      {"POST", "/v1/messages"} -> :messages
      {"POST", "/v1/files"} -> :uploads
      {"DELETE", "/v1/files/" <> _} -> :deletes
      _ -> :other
    end
  end

  defp route(_), do: nil

  defp project(:transcriptions, body) when is_binary(body) or is_list(body) do
    body = IO.iodata_to_binary(body)

    %{
      wav_mime:
        :binary.match(body, "content-type: audio/wav") != :nomatch or
          :binary.match(body, "Content-Type: audio/wav") != :nomatch,
      same_clip: :binary.match(body, fixture("lantern.wav")) != :nomatch
    }
  end

  defp project(route, body)
       when route in [:speech, :images, :messages] and (is_binary(body) or is_list(body)) do
    case Jason.decode(body) do
      {:ok, payload} -> project_json(route, payload)
      _ -> nil
    end
  end

  defp project(_, _), do: nil

  defp project_json(:speech, payload), do: Map.take(payload, ~w(input response_format))
  defp project_json(:images, payload), do: Map.take(payload, ~w(n size quality output_format))

  defp project_json(:messages, payload) do
    refs =
      for %{"role" => "user", "content" => content} <- Map.get(payload, "messages", []),
          is_list(content),
          %{"type" => type, "source" => %{"type" => "file", "file_id" => id}} <- content,
          do: {type, id}

    %{stream: payload["stream"] == true, refs: refs}
  end

  def requests(trace), do: Agent.get(trace, &Enum.reverse(&1.requests))

  def charge(trace, usd) when is_number(usd),
    do: Agent.update(trace, &update_in(&1.estimates, fn estimates -> [usd | estimates] end))

  def charge(_, nil), do: :ok

  def stock_usd(usage) do
    case Usage.estimated_cost(usage) do
      cents when is_number(cents) -> cents / 100
      nil -> nil
    end
  end

  def model_charges(trace, messages, model) do
    rates = ReqLLM.model!(model).cost

    for %Message.Response{usage: %Usage{} = usage} <- messages do
      charge(trace, stock_usd(usage) || uncached_usd(usage, rates))
    end
  end

  # The Anthropic test has no cache breakpoints. The short Luna prompts
  # are below its automatic caching minimum.
  defp uncached_usd(%Usage{input_tokens: input, output_tokens: output}, %{input: i, output: o})
       when is_integer(input) and is_integer(output),
       do: (input * i + output * o) / 1_000_000

  defp uncached_usd(_, _), do: nil

  def key(provider), do: System.fetch_env!(provider)

  def model(spec, key, opts) do
    ExAgent.Models.ReqLLM.new([model: spec, api_key: key, total_timeout: 30_000] ++ opts)
  end

  def agent(model, requests, tools \\ []) do
    ExAgent.new(
      model: model,
      tools: tools,
      output_retries: 0,
      model_settings: [max_tokens: 512],
      usage_limits: %UsageLimits{request_limit: requests, tool_calls_limit: length(tools)}
    )
  end

  def decode!(file, format) do
    path = System.find_executable("ffmpeg")
    check!(is_binary(path), :ffmpeg_installed)

    {_, status} =
      System.cmd(
        path,
        [
          "-nostdin",
          "-v",
          "error",
          "-xerror",
          "-abort_on",
          "empty_output",
          "-f",
          format,
          "-i",
          file,
          "-threads",
          "1",
          "-f",
          "null",
          "-"
        ],
        stderr_to_stdout: true
      )

    check!(status == 0, :decode_artifact)
  end

  # TTS-1 can return an open-ended PCM WAV. Finalize only its two explicit
  # size sentinels for the decoder copy. Keep the original result verbatim.
  def finalize_wav(
        <<"RIFF", 0xFFFFFFFF::little-32, "WAVEfmt ", 16::little-32, 1::little-16,
          format::binary-size(14), "data", 0xFFFFFFFF::little-32, pcm::binary>>
      )
      when byte_size(pcm) > 0 do
    bytes = byte_size(pcm)

    <<"RIFF", bytes + 36::little-32, "WAVEfmt ", 16::little-32, 1::little-16, format::binary,
      "data", bytes::little-32, pcm::binary>>
  end

  def finalize_wav(wav), do: wav

  def write_json(path, data), do: File.write!(path, Jason.encode!(data, pretty: true) <> "\n")
end
