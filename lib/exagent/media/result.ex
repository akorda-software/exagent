defmodule ExAgent.Media.Transcription do
  @moduledoc stability: :candidate
  @moduledoc """
  Transcript, detected language, optional timing and qualified usage.

  **Stability — Candidate.**
  """
  @enforce_keys [:text, :segments, :language, :duration_in_seconds, :usage]
  defstruct @enforce_keys

  @type t :: %__MODULE__{
          text: String.t(),
          segments: [ReqLLM.Transcription.Result.segment()],
          language: String.t() | nil,
          duration_in_seconds: number() | nil,
          usage: ExAgent.Message.Usage.t()
        }
end

defmodule ExAgent.Media.Speech do
  @moduledoc stability: :candidate
  @moduledoc """
  Generated audio bytes and qualified usage.

  **Stability — Candidate.**
  """
  @enforce_keys [:audio, :media_type, :format, :duration_in_seconds, :usage]
  defstruct @enforce_keys

  @type t :: %__MODULE__{
          audio: binary(),
          media_type: String.t(),
          format: String.t(),
          duration_in_seconds: number() | nil,
          usage: ExAgent.Message.Usage.t()
        }
end

defmodule ExAgent.Media.Image do
  @moduledoc stability: :candidate
  @moduledoc """
  A generated image. Stock ReqLLM supplies either bytes or a provider URL.

  **Stability — Candidate.**
  """
  defstruct [:data, :media_type, :url]

  @type t :: %__MODULE__{
          data: binary() | nil,
          media_type: String.t() | nil,
          url: String.t() | nil
        }
end

defmodule ExAgent.Media.Images do
  @moduledoc stability: :candidate
  @moduledoc """
  Generated images and qualified usage for one provider call.

  **Stability — Candidate.**
  """
  @enforce_keys [:images, :usage]
  defstruct @enforce_keys
  @type t :: %__MODULE__{images: [ExAgent.Media.Image.t()], usage: ExAgent.Message.Usage.t()}
end

defmodule ExAgent.Media.OCR do
  @moduledoc stability: :candidate
  @moduledoc """
  Markdown and zero-based pages returned by stock OCR, with qualified usage.

  **Stability — Candidate.**
  """
  @enforce_keys [:markdown, :pages, :usage]
  defstruct @enforce_keys

  @type t :: %__MODULE__{
          markdown: String.t(),
          pages: [%{index: non_neg_integer(), markdown: String.t()}],
          usage: ExAgent.Message.Usage.t()
        }
end

defmodule ExAgent.Media.Error do
  @moduledoc stability: :candidate
  @moduledoc """
  A media failure and the qualified usage available for the operation.

  **Stability — Candidate.**
  """
  @enforce_keys [:operation, :reason, :usage]
  defstruct @enforce_keys ++ [:status]

  @type reason ::
          :invalid_input
          | :input_limit
          | :output_limit
          | :invalid_response
          | :provider_rejected
          | :unsupported_model
          | :invalid_provider_options
          | :result_unconfirmed
          | :deadline_exceeded
          | :cancelled
          | :rate_limiter_unavailable
          | {:rate_limiter_migration_required, pos_integer()}
          | :quota_admission_unconfirmed
          | :token_estimate_required
          | {:accounting_unavailable, String.t(), :normalized_only}
          | ExAgent.UsageLimits.Budget.admission_error()
          | {:rate_limited, ExAgent.RateLimiter.key(), non_neg_integer() | atom()}

  @type t :: %__MODULE__{
          operation: ExAgent.Media.operation(),
          reason: reason(),
          usage: ExAgent.Message.Usage.t(),
          status: pos_integer() | nil
        }
end

defmodule ExAgent.Media.Result do
  @moduledoc false

  alias ExAgent.Media.{Image, Images, OCR, Speech, Transcription, WAV}
  alias ExAgent.Message.Usage
  alias ExAgent.Retention

  @spec project(ExAgent.Media.operation(), term(), term(), map()) ::
          {:ok, struct()} | {:error, atom(), Usage.t()}
  def project(:transcribe, %ReqLLM.Transcription.DetailedResult{result: result} = call, _, limits) do
    duration = duration(result.duration_in_seconds)
    usage = usage(call.call_metadata[:usage], %{"audio_input_milliseconds" => millis(duration)})

    with :ok <- count(result.segments, limits),
         true <- text?(result.text) and optional_text?(result.language),
         true <- Enum.all?(result.segments, &segment?/1) do
      bounded(
        %Transcription{
          text: result.text,
          segments: result.segments,
          language: result.language,
          duration_in_seconds: duration,
          usage: usage
        },
        limits
      )
    else
      reason -> failure(reason, usage)
    end
  end

  def project(:speak, %ReqLLM.Speech.DetailedResult{result: result} = call, text, limits) do
    duration = duration(result.duration_in_seconds)

    usage =
      usage(call.call_metadata[:usage], %{
        "input_characters" => measurement(String.length(text), "measured"),
        "audio_output_milliseconds" => millis(duration)
      })

    if is_binary(result.audio) and byte_size(result.audio) > 0 and
         media?(result.media_type, "audio/") do
      audio =
        if result.media_type == "audio/wav" and byte_size(result.audio) <= limits.max_output_bytes,
          do: WAV.finalize(result.audio),
          else: result.audio

      bounded(
        %Speech{
          audio: audio,
          media_type: result.media_type,
          format: result.format,
          duration_in_seconds: duration,
          usage: usage
        },
        limits
      )
    else
      {:error, :invalid_response, usage}
    end
  end

  def project(:generate_image, %ReqLLM.Response{} = result, _, limits) do
    parts = ReqLLM.Response.images(result)
    usage = usage(result.usage, %{"output_images" => item_count(parts)})

    with :ok <- count(parts, limits),
         images when images != [] <- Enum.map(parts, &image/1),
         false <- Enum.any?(images, &is_nil/1) do
      bounded(%Images{images: images, usage: usage}, limits)
    else
      reason -> failure(reason, usage)
    end
  end

  def project(:ocr, %{markdown: markdown, pages: pages}, _, limits) when is_list(pages) do
    usage = usage(nil, %{"output_pages" => item_count(pages)})

    with :ok <- count(pages, limits),
         true <- pages != [] and text?(markdown) and Enum.all?(pages, &page?/1) do
      pages = Enum.map(pages, &Map.take(&1, [:index, :markdown]))
      bounded(%OCR{markdown: markdown, pages: pages, usage: usage}, limits)
    else
      reason -> failure(reason, usage)
    end
  end

  def project(operation, _, _, _), do: {:error, :invalid_response, unknown(operation)}

  def unknown(:transcribe), do: empty(~w(audio_input_milliseconds))
  def unknown(:speak), do: empty(~w(input_characters audio_output_milliseconds))
  def unknown(:generate_image), do: empty(~w(output_images))
  def unknown(:ocr), do: empty(~w(output_pages))

  defp empty(keys), do: usage(nil, Map.new(keys, &{&1, Usage.unavailable_unit()}))

  defp bounded(result, %{max_output_bytes: max}) do
    if Retention.bytes(result) <= max,
      do: {:ok, Retention.detach_slices(result)},
      else: {:error, :output_limit, result.usage}
  end

  defp count(items, %{max_items: max}) when is_list(items) do
    if length(items) > max, do: {:error, :output_limit}, else: :ok
  end

  defp count(_, _), do: {:error, :invalid_response}

  defp failure({:error, reason}, usage), do: {:error, reason, usage}
  defp failure(_, usage), do: {:error, :invalid_response, usage}

  defp item_count([]), do: Usage.unavailable_unit()
  defp item_count(items), do: measurement(length(items), "measured")

  defp image(%{type: :image, data: data, media_type: mime}) when is_binary(data) and data != "" do
    if media?(mime, "image/"), do: %Image{data: data, media_type: mime}
  end

  defp image(%{type: :image_url, url: url, media_type: mime}) do
    with true <- is_binary(url) and byte_size(url) in 1..16_384 and String.valid?(url),
         %URI{scheme: scheme, host: host} when scheme in ~w(http https gs) and host != nil <-
           URI.parse(url),
         true <- is_nil(mime) or media?(mime, "image/") do
      %Image{url: url, media_type: mime}
    else
      _ -> nil
    end
  end

  defp image(_), do: nil

  defp media?(mime, prefix),
    do:
      is_binary(mime) and byte_size(mime) <= 127 and String.starts_with?(mime, prefix) and
        Regex.match?(~r/\A[a-zA-Z0-9!\#$&^_.+-]+\/[a-zA-Z0-9!\#$&^_.+-]+\z/, mime)

  defp segment?(%{text: text, start_second: first, end_second: last}),
    do:
      text?(text) and not is_nil(duration(first)) and not is_nil(duration(last)) and first <= last

  defp segment?(_), do: false

  defp page?(%{index: index, markdown: markdown}),
    do: is_integer(index) and index >= 0 and text?(markdown)

  defp page?(_), do: false

  defp duration(n) when is_number(n) and n >= 0 and n <= 9_007_199_254_740, do: n
  defp duration(_), do: nil

  # Stock can report duration or infer it from segments. The public result
  # carries the normalized value and uses nil for an unavailable duration.
  defp millis(seconds) when is_number(seconds),
    do: measurement(round(seconds * 1000), "normalized")

  defp millis(_), do: Usage.unavailable_unit()

  defp optional_text?(nil), do: true
  defp optional_text?(value), do: text?(value)
  defp text?(value), do: is_binary(value) and String.valid?(value)

  defp measurement(value, quality),
    do: %{"value" => value, "availability" => "available", "quality" => quality}

  defp usage(nil, units), do: %{Usage.normalized(%{}) | units: units}

  defp usage(public, units) when is_map(public) do
    flags = value(public, :usage_reported)
    normalized = Usage.normalized(public)
    input = evidenced(normalized.input_tokens, value(flags, :input))
    output = evidenced(normalized.output_tokens, value(flags, :output))
    currency = value(value(public, :cost), :currency)
    cost = Usage.estimated_cost(normalized)

    usage = Usage.normalized(%{input: input, output: output})

    # Normalized zero may simply be the price of missing counters. A
    # supported nonzero price needs both token counts or a provider charge
    # for full coverage.
    priced =
      cond do
        currency not in [nil, "USD"] ->
          usage

        is_number(cost) and cost > 0 ->
          complete? = Usage.complete?(usage) or is_map(value(public, :provider_cost))
          Usage.with_cost(usage, cost, "req_llm", complete?)

        true ->
          usage
      end

    %{priced | units: units}
  end

  defp usage(_, units), do: usage(nil, units)

  defp evidenced(n, true), do: n
  defp evidenced(n, nil) when is_integer(n) and n > 0, do: n
  defp evidenced(_, _), do: nil

  defp value(map, key) when is_map(map), do: Map.get(map, key, Map.get(map, Atom.to_string(key)))
  defp value(_, _), do: nil

  def encode(operation, result) do
    payload =
      result
      |> Map.from_struct()
      |> Map.pop!(:usage)
      |> then(fn {_, data} -> portable(data) end)

    Jason.encode_to_iodata(%{
      "version" => 1,
      "operation" => Atom.to_string(operation),
      "result" => payload
    })
  end

  defp portable(%{audio: audio} = data), do: Map.replace!(data, :audio, Base.encode64(audio))

  defp portable(%{images: images} = data) do
    images =
      Enum.map(images, fn image ->
        %{
          data: if(image.data, do: Base.encode64(image.data)),
          url: image.url,
          media_type: image.media_type
        }
      end)

    %{data | images: images}
  end

  defp portable(data), do: data
end
