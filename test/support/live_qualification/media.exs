Code.require_file("source.exs", __DIR__)
Code.require_file("media_support.exs", __DIR__)
Code.require_file("media_files.exs", __DIR__)

defmodule G3.MediaQualification do
  import G3.MediaSupport
  alias ExAgent.{Media, Model, Run}
  alias ExAgent.Message.{Part.ToolReturn, Usage}
  alias ExAgent.Tool.ResultStore
  alias G3.MediaFiles

  @openai "OPENAI_API_KEY"
  @text "openai:gpt-6-luna"
  @whisper "openai:whisper-1"
  @tts "openai:tts-1"
  @image "openai:gpt-image-2"
  @line "A small green lantern."
  @image_settings [n: 1, size: "1024x1024", quality: :low, output_format: :png]
  @whisper_usd_per_minute 0.006
  @tts_usd_per_character 0.000015

  # These margins cover fixed small fixtures, zero retries, at most 512 generated
  # tokens per chat request and one low-quality square image. Files API IO is free.
  @reservations %{"whisper" => 2, "tts" => 3, "gpt_image" => 10, "anthropic_files" => 4}
  @cases ~w(whisper tts gpt_image anthropic_files)

  def main(argv) do
    {opts, []} =
      OptionParser.parse!(argv,
        strict: [
          live: :boolean,
          offline_check: :boolean,
          artifacts: :string,
          budget_usd: :float,
          cases: :string
        ]
      )

    live = opts[:live] == true

    unless live != (opts[:offline_check] == true) do
      IO.puts(:stderr, "Select exactly one of --live and --offline-check.")
      System.halt(64)
    end

    selected = String.split(opts[:cases] || Enum.join(@cases, ","), ",")
    true = selected == Enum.uniq(selected) and Enum.all?(selected, &(&1 in @cases))
    reservation = Enum.sum(Enum.map(selected, &Map.fetch!(@reservations, &1))) / 100
    budget = opts[:budget_usd] || if(not live, do: 1.0)

    unless is_number(budget) and budget <= 1.0 and budget >= reservation do
      IO.puts(
        :stderr,
        "Set --budget-usd between the selected reservation (#{reservation}) and 1."
      )

      System.halt(64)
    end

    artifact = opts |> Keyword.fetch!(:artifacts) |> Path.expand()
    fingerprint = G3.Source.fingerprint()
    version = to_string(Application.spec(:req_llm, :vsn))
    true = version == "1.31.0"
    :ok = File.mkdir(artifact)
    :ok = File.chmod(artifact, 0o700)

    models = %{
      "whisper" => [@whisper, @text],
      "tts" => [@tts, @text],
      "gpt_image" => [@image],
      "anthropic_files" => [MediaFiles.model_id()]
    }

    manifest = %{
      live: live,
      source: fingerprint,
      time_utc: DateTime.utc_now(),
      runtime: %{
        elixir: System.version(),
        req_llm: version,
        otp: :erlang.system_info(:otp_release) |> to_string()
      },
      cases: Map.take(models, selected),
      budget_usd: budget,
      reserved_usd: reservation
    }

    write_json(Path.join(artifact, "manifest.json"), manifest)
    preflight!(selected, models, artifact, live)

    records =
      if live do
        for name <- selected do
          result = run_case(name, artifact, run(name))
          write_json(Path.join(artifact, name <> ".json"), result)
          result
        end
      else
        []
      end

    true = G3.Source.fingerprint() == fingerprint

    summary = %{
      live: live,
      accepted: Enum.all?(records, & &1.accepted),
      cases: records,
      reserved_usd: reservation,
      estimated_subtotal_usd:
        Float.round(Enum.sum(Enum.map(records, & &1.estimated_subtotal_usd)) + 0.0, 8),
      unpriced_requests: Enum.sum(Enum.map(records, & &1.unpriced_requests)),
      observed_billing_usd: nil,
      unavailable: %{
        vertex_ocr:
          "Stock requires an authorized regional Google Vertex model; the Gemini API has no stock OCR route."
      }
    }

    write_json(Path.join(artifact, "summary.json"), summary)
    IO.puts(Jason.encode!(summary, pretty: true))
    if not summary.accepted, do: System.halt(1)
  end

  defp preflight!(selected, models, artifacts, live) do
    for name <- selected, spec <- models[name], do: ReqLLM.model!(spec)

    if Enum.any?(["whisper", "tts"], &(&1 in selected)) do
      true = text_model("offline-fixture").profile == :openai_responses_v1
    end

    if "whisper" in selected, do: decode!(Path.join([__DIR__, "fixtures", "lantern.wav"]), "wav")

    if "anthropic_files" in selected do
      true = String.starts_with?(fixture("hosted.pdf"), "%PDF-")
      true = String.valid?(fixture("hosted.txt"))
      decode!(Path.join([__DIR__, "fixtures", "hosted.png"]), "png_pipe")
    end

    if Enum.any?(["tts", "gpt_image"], &(&1 in selected)) do
      true = is_binary(System.find_executable("ffmpeg"))
    end

    if not live and "tts" in selected do
      pcm = :binary.copy(<<1::little-16, -1::little-signed-16>>, 1_200)

      wav =
        <<"RIFF", 0xFFFFFFFF::little-32, "WAVEfmt ", 16::little-32, 1::little-16, 1::little-16,
          24_000::little-32, 48_000::little-32, 2::little-16, 16::little-16, "data",
          0xFFFFFFFF::little-32, pcm::binary>>

      finalized = finalize_wav(wav)

      true =
        match?(
          <<"RIFF", 4_836::little-32, _::binary-size(32), 4_800::little-32, ^pcm::binary>>,
          finalized
        )

      path = Path.join(artifacts, "speech-preflight.wav")
      File.write!(path, finalized)
      decode!(path, "wav")
    end
  end

  defp run("whisper"), do: &whisper/2
  defp run("tts"), do: &tts/2
  defp run("gpt_image"), do: &image/2
  defp run("anthropic_files"), do: &MediaFiles.run/2

  defp text_model(key), do: model(@text, key, reasoning_effort: "low")

  defp whisper(trace, _) do
    key = key(@openai)
    wav = fixture("lantern.wav")
    target = text_model(key)
    check!(Model.profile(target).supports_audio_input == false, :target_has_no_audio)

    opts = [
      max_input_bytes: byte_size(wav),
      max_output_bytes: 8_192,
      req_llm: [api_key: key, language: "en"]
    ]

    result =
      Media.transcribe(@whisper, {:binary, wav, "audio/wav"}, opts)
      |> ok!(:transcribe)

    charge(trace, 1.57 / 60 * @whisper_usd_per_minute)
    check!(spoken_line?(result.text), :transcript_matches_clip)

    check!(
      Enum.any?(result.segments, &(&1.end_second - &1.start_second > 0.1)) and
        is_number(result.duration_in_seconds) and abs(result.duration_in_seconds - 1.57) <= 0.4,
      :transcript_duration
    )

    milliseconds = round(result.duration_in_seconds * 1000)

    check!(
      unit?(result.usage, "audio_input_milliseconds", milliseconds, "normalized"),
      :transcript_usage
    )

    wave_request = {:transcriptions, %{wav_mime: true, same_clip: true}}
    check!(requests(trace) == [wave_request], :single_wav_request)

    before = %{
      "type" => "text",
      "text" => "From the following audio transcript, identify the lantern's color."
    }

    audio = %{"type" => "file", "media_type" => "audio/wav", "data" => Base.encode64(wav)}
    after_clip = %{"type" => "text", "text" => "Reply with only the lowercase color word."}

    {prepared, usage} =
      case Media.preprocess_audio(
             target,
             [before, audio, after_clip],
             @whisper,
             [max_clips: 1] ++ opts
           ) do
        {:ok, prepared, usage} -> {prepared, usage}
        {:error, reason} -> fail!(:preprocess_wav, reason)
      end

    charge(trace, 1.57 / 60 * @whisper_usd_per_minute)

    check!(
      match?(
        [^before, %{"type" => "text", "text" => "Audio transcript:\n" <> _}, ^after_clip],
        prepared
      ) and
        spoken_line?(Enum.at(prepared, 1)["text"]),
      :transcript_replaces_audio_in_place
    )

    check!(
      unit?(usage, "audio_input_milliseconds", milliseconds, "normalized"),
      :preprocessor_usage
    )

    check!(requests(trace) == [wave_request, wave_request], :preprocessor_one_wav_request)
    answer = ExAgent.run(agent(target, 1), prepared) |> ok!(:text_only_agent)
    model_charges(trace, answer.messages, @text)
    check!(String.trim(answer.output) == "green" and answer.request_count == 1, :text_only_answer)

    check!(
      requests(trace) == [wave_request, wave_request, {:responses, nil}],
      :whisper_total_requests
    )

    %{
      transcript_matches: true,
      input_mime: "audio/wav",
      voiced_segments: length(result.segments),
      audio_input_milliseconds: milliseconds,
      duration_coverage: "normalized",
      transcriptions_per_path: 1,
      passed_preprocessed_prompt_to: @text
    }
  end

  defp spoken_line?(text), do: String.match?(text, ~r/\bthe lantern is green\b/i)

  defp tts(trace, artifacts) do
    key = key(@openai)
    {:ok, result_store} = ResultStore.ETS.start_link([])
    store = {ResultStore.ETS, result_store}

    try do
      tools =
        Media.tools(
          result_store: store,
          speak: [
            model: @tts,
            max_input_bytes: 64,
            max_output_bytes: 524_288,
            req_llm: [api_key: key, output_format: :wav, voice: "alloy"]
          ]
        )

      result =
        text_model(key)
        |> agent(2, tools)
        |> ExAgent.run(
          ~s(Call media_speak exactly once with the exact text "#{@line}". After its successful result, reply only SPOKEN.)
        )
        |> ok!(:speech_tool_run)

      model_charges(trace, result.messages, @text)

      case requests(trace) do
        [responses: nil, speech: %{"input" => @line, "response_format" => "wav"}, responses: nil] ->
          charge(trace, String.length(@line) * @tts_usd_per_character)

        _ ->
          fail!(:speech_request, :expected_one_wav_request_between_two_responses)
      end

      check!(
        String.trim(result.output) == "SPOKEN" and result.tool_calls == 1,
        :speech_tool_answer
      )

      check!(
        unit?(result.usage, "input_characters", String.length(@line), "measured"),
        :speech_usage
      )

      returns =
        for message <- result.new_messages,
            %ToolReturn{tool_name: "media_speak", status: :succeeded, content: content} <-
              message.parts,
            do: content

      check!(match?([%{"ref" => _, "bytes" => _}], returns), :speech_tool_reference)
      [reference] = returns
      check!(map_size(reference) == 2, :reference_only_tool_output)
      ref = reference["ref"]
      stored = Media.fetch(store, result.run_id, ref) |> ok!(:fetch_scoped_media)

      check!(
        Media.fetch(store, Run.new_id("other"), ref) == {:error, :expired},
        :media_scope_isolation
      )

      check!(
        match?(
          %{
            "operation" => "speak",
            "result" => %{"format" => "wav", "media_type" => "audio/wav", "audio" => _}
          },
          stored
        ),
        :stored_wav
      )

      wav = stored["result"]["audio"] |> Base.decode64() |> ok!(:speech_base64)
      path = Path.join(artifacts, "speech.wav")
      File.write!(path, wav)
      finalized = finalize_wav(wav)
      open_ended? = finalized != wav

      decode_path =
        if open_ended? do
          path = Path.join(artifacts, "speech-finalized.wav")
          File.write!(path, finalized)
          path
        else
          path
        end

      decode!(decode_path, "wav")

      %{
        wav_decoded: true,
        open_ended_riff_sizes: open_ended?,
        wav_bytes: byte_size(wav),
        scoped_reference: true,
        input_characters: String.length(@line)
      }
    after
      GenServer.stop(result_store)
    end
  end

  defp image(trace, artifacts) do
    key = key(@openai)

    opts = [
      max_items: 1,
      max_input_bytes: 128,
      timeout: 90_000,
      req_llm: [api_key: key] ++ @image_settings
    ]

    result =
      Media.generate_image(@image, "One simple green lantern on a plain white background.", opts)
      |> ok!(:generate_image)

    price = stock_usd(result.usage)
    charge(trace, price)
    check!(unit?(result.usage, "output_images", 1, "measured"), :output_image_usage)

    check!(
      match?(
        [
          images: %{"n" => 1, "size" => "1024x1024", "quality" => "low", "output_format" => "png"}
        ],
        requests(trace)
      ),
      :single_low_quality_image_request
    )

    check!(
      match?([%Media.Image{media_type: "image/png", data: <<_, _::binary>>}], result.images),
      :one_inline_png
    )

    [%Media.Image{data: png}] = result.images
    path = Path.join(artifacts, "image.png")
    File.write!(path, png)
    decode!(path, "png_pipe")

    pricing = result.usage.accounting["cost"]
    model = ReqLLM.model!(@image)
    listed = Enum.any?([model.cost, model.pricing], &(is_map(&1) and map_size(&1) > 0))

    if listed do
      check!(
        is_number(price) and price > 0 and
          match?(
            %{"source" => "req_llm", "quality" => "estimated", "availability" => "available"},
            pricing
          ),
        :qualified_stock_image_price
      )
    end

    %{
      png_decoded: true,
      png_bytes: byte_size(png),
      output_images: 1,
      stock_cost_usd: price,
      stock_cost: pricing,
      input_tokens: result.usage.input_tokens,
      output_tokens: result.usage.output_tokens
    }
  end

  defp unit?(%Usage{units: units}, name, value, quality),
    do: units[name] == %{"value" => value, "availability" => "available", "quality" => quality}
end

G3.MediaQualification.main(System.argv())
