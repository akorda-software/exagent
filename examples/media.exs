# EXAGENT_OFFLINE=1 MIX_ENV=test mix run examples/media.exs

defmodule ExAgent.MediaExample do
  alias ExAgent.{Media, Models.Test, RateLimiter}
  alias ExAgent.Message.Part.{ToolCall, ToolReturn}
  alias ExAgent.Tool.ResultStore

  @png "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGNgaGAAAAEEAIFw9selAAAAAElFTkSuQmCC"

  def run do
    {:ok, results} = ResultStore.ETS.start_link()
    {:ok, quota} = RateLimiter.start_link(name: __MODULE__.Quota, limits: %{"openai" => [rpm: 3]})
    store = {ResultStore.ETS, results}
    req = [api_key: "fixture-only", req_http_options: [adapter: __MODULE__]]
    clip = {:binary, wav(), "audio/wav"}

    tools =
      Media.tools(
        result_store: store,
        generate_image: [model: "openai:gpt-image-2", req_llm: req],
        speak: [model: "openai:tts-1", req_llm: [output_format: :wav] ++ req],
        transcribe: [model: "openai:whisper-1", req_llm: req],
        resolve_input: fn
          _ctx, "sample" -> {:ok, clip}
          _ctx, _ref -> {:error, :unavailable}
        end
      )

    calls = [
      call("media_generate_image", %{"prompt" => "A green lantern"}),
      call("media_speak", %{"text" => "A green lantern"}),
      call("media_transcribe", %{"input_ref" => "sample"})
    ]

    agent =
      ExAgent.new(
        model: %Test{script: [{:tool_calls, calls}, "Media ready"]},
        tools: tools,
        rate_limiter: quota
      )

    {:ok, run} = ExAgent.run(agent, "Create the media and transcribe the sample.")

    artifacts =
      for message <- run.new_messages, %ToolReturn{content: %{"ref" => ref}} <- message.parts do
        {:ok, %{"operation" => operation, "result" => result}} =
          Media.fetch(store, run.run_id, ref)

        {operation, result}
      end
      |> Map.new()

    %{
      "generate_image" => %{
        "images" => [%{"data" => @png, "media_type" => "image/png", "url" => nil}]
      },
      "speak" => %{"audio" => audio},
      "transcribe" => %{"text" => "A green lantern"}
    } = artifacts

    true = Base.decode64!(audio) == wav()
    IO.inspect(run.usage.units, label: "Qualified media units")
    :ok = GenServer.stop(results)
    :ok = GenServer.stop(quota)
  end

  def run(%Req.Request{url: %{path: "/v1/images/generations"}} = request),
    do: {request, Req.Response.json(%{"created" => 1, "data" => [%{"b64_json" => @png}]})}

  def run(%Req.Request{url: %{path: "/v1/audio/speech"}} = request),
    do: {request, Req.Response.new(body: wav(), headers: [{"content-type", "audio/wav"}])}

  def run(%Req.Request{url: %{path: "/v1/audio/transcriptions"}} = request),
    do: {request, Req.Response.json(%{"text" => "A green lantern", "duration" => 0.01})}

  defp call(name, args), do: %ToolCall{tool_name: name, tool_call_id: name, args: args}

  defp wav do
    samples = :binary.copy(<<0, 0>>, 160)
    size = byte_size(samples)

    <<"RIFF", size + 36::little-32, "WAVEfmt ", 16::little-32, 1::little-16, 1::little-16,
      16_000::little-32, 32_000::little-32, 2::little-16, 16::little-16, "data", size::little-32,
      samples::binary>>
  end
end

ExAgent.MediaExample.run()
