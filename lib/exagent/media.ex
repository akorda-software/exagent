defmodule ExAgent.Media do
  @moduledoc stability: :candidate
  @moduledoc """
  Buffered media operations backed by stock ReqLLM. Each result carries qualified
  usage. Audio and OCR inputs are tagged bytes with a MIME type. Text input is
  UTF-8. Host-provided media options and credentials use `:req_llm`.

  **Stability — Candidate.**

  All calls accept `:max_input_bytes` (1 MiB), `:max_output_bytes` (4 MiB),
  `:max_items` (64 segments, images or pages), and `:timeout` (30,000 ms).
  Input limits apply before dispatch. Output limits apply to decoded results
  and to their UTF-8 representation in a tool result store. Provider responses
  can allocate memory before stock ReqLLM hands them to ExAgent.

  Use `:rate_limiter` to share RPM and concurrency with other participants.
  A matching TPM bucket also needs `:estimated_tokens`, a positive
  host reservation retained for the quota window. Usage represents separate
  evidence and never reports the reservation as measured tokens.

  Use `:spend_budget` to reserve cents before a stock request. Media tools
  inherit the run's shared account, which takes precedence over a tool's
  configured account. Set `:price_per_unit_cents` to estimate the cost from
  observed audio input milliseconds, input graphemes, output images or
  output pages, respectively. An explicit zero rate requires an observed
  quantity. A charge with no complete price keeps its reservation.

  Each operation makes one stock request with retries disabled. Tool execution
  uses the run's existing permission, deadline, and continuation boundaries.
  """

  alias ExAgent.{CallTimeout, ExecutionScope, Model, Options, RateLimiter, Run, RunStream, Tool}
  alias ExAgent.Media.{Config, Error, Images, OCR, Result, Speech, Transcription}
  alias ExAgent.Message.{Part.User, Usage}
  alias ExAgent.Tool.ResultStore
  alias ExAgent.UsageLimits.{Budget, Money}

  @operations [:transcribe, :speak, :generate_image, :ocr]
  @names Enum.map(@operations, &Atom.to_string/1)
  @priced_units %{
    transcribe: "audio_input_milliseconds",
    speak: "input_characters",
    generate_image: "output_images",
    ocr: "output_pages"
  }

  @type operation :: :transcribe | :speak | :generate_image | :ocr
  @type file :: {:binary | :base64, binary(), String.t()}
  @type prompt :: String.t() | [User.content_part()]

  @doc """
  Transcribe a tagged audio payload, for example
  `Media.transcribe("openai:whisper-1", {:binary, bytes, "audio/wav"})`.
  """
  @spec transcribe(ReqLLM.model_input(), file(), keyword()) ::
          {:ok, Transcription.t()} | {:error, Error.t()}
  def transcribe(model, audio, opts \\ []), do: call(:transcribe, model, audio, opts)

  @doc """
  Synthesize speech using the model and voice selected by the host.
  Buffered RIFF/WAVE results with open length fields are finalized before
  returning the audio.
  """
  @spec speak(ReqLLM.model_input(), String.t(), keyword()) ::
          {:ok, Speech.t()} | {:error, Error.t()}
  def speak(model, text, opts \\ []), do: call(:speak, model, text, opts)

  @doc "Generate images from a text prompt. A stock image URL is returned as a URL."
  @spec generate_image(ReqLLM.model_input(), String.t(), keyword()) ::
          {:ok, Images.t()} | {:error, Error.t()}
  def generate_image(model, prompt, opts \\ []), do: call(:generate_image, model, prompt, opts)

  @doc "Extract markdown and indexed text pages from a tagged PDF or image payload."
  @spec ocr(ReqLLM.model_input(), file(), keyword()) :: {:ok, OCR.t()} | {:error, Error.t()}
  def ocr(model, document, opts \\ []), do: call(:ocr, model, document, opts)

  @doc """
  Build only the media tools supplied as options. Each operation takes a
  keyword list with `:model` and the same options as the direct call.
  Tool names are `media_transcribe`, `media_speak`, `media_generate_image`
  and `media_ocr`. Set `:requires_approval` on the collection to require
  the ordinary tool approval flow for every operation.

  Supply `:result_store` as a `Tool.ResultStore` tuple. Transcription and
  OCR also require `:resolve_input`, a host function receiving the run
  context and the opaque input reference. It returns `{:ok, tagged_bytes}`
  or an error. Model arguments cannot pick a file path, URL, model, or
  provider options. The host resolver authorizes access to each input.

  A successful tool return contains `"ref"` and `"bytes"`. Fetch the
  stored result with `fetch/3` and the originating run ID. The ordinary
  tool ledger owns accounting. For durable runs, keep tool configuration
  and the result store bound to the same application continuation identity.
  """
  @spec tools(keyword()) :: [Tool.t()]
  def tools(opts) do
    label = "Media tools"

    opts =
      Options.validate!(
        opts,
        label,
        @operations ++ [:result_store, resolve_input: nil, requires_approval: false],
        [:result_store]
      )

    store = opts[:result_store]
    resolver = opts[:resolve_input]
    Options.check!(ResultStore.valid?(store), label, :result_store, "a Tool.ResultStore tuple")
    Options.check!(is_boolean(opts[:requires_approval]), label, :requires_approval, "a boolean")

    uses_input? = Enum.any?([:transcribe, :ocr], &Keyword.has_key?(opts, &1))

    Options.check!(
      is_function(resolver, 2) or (is_nil(resolver) and not uses_input?),
      label,
      :resolve_input,
      "a two-argument host resolver for document or audio references"
    )

    for operation <- @operations, Keyword.has_key?(opts, operation) do
      operation_opts = opts[operation]
      Options.check!(Keyword.keyword?(operation_opts), label, operation, "a keyword list")
      {model, operation_opts} = Keyword.pop_first(operation_opts, :model)
      config = Config.new!(operation, model, operation_opts)
      build_tool(config, store, resolver, opts[:requires_approval])
    end
  end

  @doc """
  Read a media tool's stored JSON result in the originating run's scope.
  The version 1 envelope has `"operation"` and `"result"`. Audio and
  inline image bytes inside the result are Base64. Store TTLs and capacity
  apply after the reference has entered history.
  """
  @spec fetch(ResultStore.t(), ResultStore.scope(), ResultStore.ref_id()) ::
          {:ok, map()} | {:error, :expired | :unavailable | :invalid_media_reference}
  def fetch(store, run_id, ref) do
    Options.check!(ResultStore.valid?(store), "Media", :result_store, "a Tool.ResultStore tuple")

    with {:ok, text} <- ResultStore.read(store, run_id, ref) do
      case Jason.decode(text) do
        {:ok, %{"version" => 1, "operation" => operation, "result" => result} = data}
        when operation in @names and is_map(result) and map_size(data) == 3 ->
          {:ok, data}

        _ ->
          {:error, :invalid_media_reference}
      end
    end
  end

  @doc """
  Prepare user prompt parts explicitly for a target without audio input.
  Inline audio file parts become transcript text in the same positions.
  A capable target keeps its audio parts. The host owns the returned usage
  and passes the prepared prompt to the run. The run and its resumes do
  not execute the preprocessor.

  The options are those of `transcribe/3` plus `:max_clips` (4).
  All clips share the call deadline and combined transcript output limit.
  If a later clip fails, its error usage also contains prior measurements.
  """
  @spec preprocess_audio(Model.model(), prompt(), ReqLLM.model_input(), keyword()) ::
          {:ok, prompt(), Usage.t()} | {:error, Error.t()}
  def preprocess_audio(target, prompt, model, opts \\ []) do
    label = "Media audio preprocessor"
    Options.check!(Keyword.keyword?(opts), label, :options, "a keyword list")
    {max_clips, opts} = Keyword.pop_first(opts, :max_clips, 4)

    Options.check!(
      is_integer(max_clips) and max_clips > 0,
      label,
      :max_clips,
      "a positive integer"
    )

    config = Config.new!(:transcribe, model, opts)

    case User.normalize_content(prompt) do
      {:ok, parts} when is_list(parts) ->
        if Model.profile(target).supports_audio_input do
          {:ok, parts, Usage.sum([])}
        else
          clips = Enum.filter(parts, &audio_part?/1)
          prepare_parts(config, parts, clips, max_clips)
        end

      {:ok, text} ->
        {:ok, text, Usage.sum([])}

      {:error, _} ->
        error(:transcribe, :invalid_input)
    end
  end

  defp call(operation, model, input, opts) do
    config = Config.new!(operation, model, opts)
    execute(config, input, CallTimeout.deadline(config.timeout), nil)
  end

  defp execute(config, input, deadline, scope, request_id \\ nil) do
    operation = config.operation

    with {:ok, input} <- input(config, input),
         :ok <- ready(scope, deadline),
         {:ok, quota} <- reserve_quota(config, deadline) do
      try do
        deadline = RateLimiter.attempt_deadline(quota, deadline)
        budget = ExecutionScope.spend_budget(scope, config.spend_budget)

        with :ok <- RateLimiter.dispatch(quota),
             :ok <- ready(scope, deadline),
             {:ok, hold} <- reserve_spend(budget, request_id, deadline) do
          dispatch_reserved(config, input, scope, deadline, quota, hold)
        end
      after
        RateLimiter.release(quota)
      end
    end
    |> case do
      {:error, %Error{}} = failure -> failure
      {:error, reason} -> admission_error(operation, reason)
      outcome -> outcome
    end
  end

  defp dispatch_reserved(config, input, scope, deadline, quota, hold) do
    with :ok <- ready(scope, deadline),
         :ok <- RateLimiter.started(quota),
         timeout when timeout > 0 <- CallTimeout.remaining(deadline),
         :ok <- Budget.started(hold) do
      {_, %{usage: usage}} = outcome = dispatch(config, input, timeout)
      Budget.finish(hold, usage, true, nil)
      RateLimiter.finish(quota, {nil, nil})
      outcome
    else
      0 -> {:error, :deadline_exceeded}
      {:error, _} = error -> error
    end
  after
    Budget.release(hold)
  end

  defp ready(scope, deadline) do
    with :ok <- RunStream.check_cancellation(),
         :ok <- ExecutionScope.check_lease(scope) do
      if CallTimeout.remaining(deadline) > 0, do: :ok, else: {:error, :deadline_exceeded}
    else
      _ -> {:error, :cancelled}
    end
  end

  defp reserve_quota(%{rate_limiter: nil}, _deadline), do: {:ok, nil}

  defp reserve_quota(config, deadline) do
    model = config.model
    identity = {Atom.to_string(model.provider), model.id}
    RateLimiter.reserve(config.rate_limiter, identity, config.estimated_tokens, 0, deadline)
  end

  defp reserve_spend(nil, _, _), do: {:ok, nil}

  defp reserve_spend(budget, request_id, deadline),
    do: Budget.reserve(budget, request_id || Run.new_id("media"), deadline)

  defp dispatch(config, input, timeout) do
    operation = config.operation
    opts = Keyword.put(config.req_llm, :total_timeout, timeout)

    case stock(operation, config.model, input, opts) do
      {:ok, result} ->
        case Result.project(operation, result, input, config) do
          {:ok, result} -> {:ok, %{result | usage: price(result.usage, config)}}
          {:error, reason, usage} -> error(operation, reason, price(usage, config))
        end

      {:error, reason} ->
        stock_error(operation, reason)
    end
  rescue
    e in [ReqLLM.Error.Invalid.Parameter, ReqLLM.Error.Invalid.Capability] ->
      stock_error(config.operation, e)

    _ ->
      error(config.operation, :result_unconfirmed)
  end

  defp price(usage, %{price_per_unit_cents: nil}), do: usage

  defp price(usage, %{operation: operation, price_per_unit_cents: rate}) do
    case usage.units[@priced_units[operation]] do
      %{"availability" => "available", "value" => quantity} ->
        Usage.with_estimated_cost(usage, Money.price_cents(quantity, rate))

      _ ->
        usage
    end
  end

  defp stock(:transcribe, model, audio, opts), do: ReqLLM.transcribe_detailed(model, audio, opts)
  defp stock(:speak, model, text, opts), do: ReqLLM.speak_detailed(model, text, opts)
  defp stock(:generate_image, model, text, opts), do: ReqLLM.generate_image(model, text, opts)

  defp stock(:ocr, model, {:binary, data, mime}, opts),
    do: ReqLLM.ocr(model, data, [document_type: mime, include_images: false] ++ opts)

  defp stock_error(operation, %ReqLLM.Error.API.Request{status: status})
       when status in 400..499 and status != 408,
       do: error(operation, :provider_rejected, nil, status)

  defp stock_error(operation, %ReqLLM.Error.API.Response{}),
    do: error(operation, :invalid_response)

  defp stock_error(operation, %ReqLLM.Error.Invalid.Capability{}),
    do: error(operation, :unsupported_model)

  defp stock_error(operation, %ReqLLM.Error.Invalid.Parameter{}),
    do: error(operation, :invalid_provider_options)

  defp stock_error(operation, %ReqLLM.Error.API.Request{status: status})
       when is_integer(status) and status > 0,
       do: error(operation, :result_unconfirmed, nil, status)

  defp stock_error(operation, _), do: error(operation, :result_unconfirmed)

  defp admission_error(operation, :result_unconfirmed),
    do: error(operation, :quota_admission_unconfirmed)

  defp admission_error(operation, reason), do: error(operation, reason)

  defp error(operation, reason, usage \\ nil, status \\ nil) do
    {:error,
     %Error{
       operation: operation,
       reason: reason,
       usage: usage || Result.unknown(operation),
       status: status
     }}
  end

  defp input(%{operation: operation, max_input_bytes: max}, text)
       when operation in [:speak, :generate_image] and is_binary(text) do
    cond do
      byte_size(text) > max -> {:error, :input_limit}
      text == "" or not String.valid?(text) -> {:error, :invalid_input}
      true -> {:ok, text}
    end
  end

  defp input(%{operation: operation, max_input_bytes: max}, {encoding, data, mime})
       when operation in [:transcribe, :ocr] and is_binary(data) and is_binary(mime) and
              byte_size(mime) in 3..127 do
    mime = String.downcase(mime, :ascii)

    if allowed_mime?(operation, mime),
      do: decode(encoding, data, mime, max),
      else: {:error, :invalid_input}
  end

  defp input(_, _), do: {:error, :invalid_input}

  defp allowed_mime?(:transcribe, "audio/" <> subtype),
    do: Regex.match?(~r/\A[a-z0-9!\#$&^_.+-]+\z/, subtype)

  defp allowed_mime?(:ocr, "application/pdf"), do: true

  defp allowed_mime?(:ocr, "image/" <> subtype),
    do: Regex.match?(~r/\A[a-z0-9!\#$&^_.+-]+\z/, subtype)

  defp allowed_mime?(_, _), do: false

  defp decode(:base64, data, mime, max) when byte_size(data) <= 4 * div(max + 2, 3) do
    case Base.decode64(data) do
      {:ok, data} -> decode(:binary, data, mime, max)
      :error -> {:error, :invalid_input}
    end
  end

  defp decode(:base64, _, _, _), do: {:error, :input_limit}
  defp decode(:binary, data, _, max) when byte_size(data) > max, do: {:error, :input_limit}
  defp decode(:binary, data, mime, _) when byte_size(data) > 0, do: {:ok, {:binary, data, mime}}
  defp decode(_, _, _, _), do: {:error, :invalid_input}

  defp audio_part?(%{"type" => "file", "media_type" => mime}),
    do: String.starts_with?(String.downcase(mime, :ascii), "audio/")

  defp audio_part?(_), do: false

  defp prepare_parts(config, parts, clips, max_clips) do
    with :ok <- validate_clips(clips, max_clips, config.max_input_bytes) do
      deadline = CallTimeout.deadline(config.timeout)

      case Enum.reduce_while(parts, {[], [], 0}, &replace_audio(&1, &2, config, deadline)) do
        {:error, _} = error -> error
        {parts, usages, _bytes} -> {:ok, Enum.reverse(parts), Usage.sum(Enum.reverse(usages))}
      end
    else
      {:error, reason} -> error(:transcribe, reason)
    end
  end

  defp validate_clips(clips, max_clips, _) when length(clips) > max_clips,
    do: {:error, :input_limit}

  defp validate_clips(clips, _, max_bytes) do
    Enum.reduce_while(clips, :ok, fn %{"data" => data, "media_type" => mime}, :ok ->
      cond do
        byte_size(mime) > 127 or not allowed_mime?(:transcribe, String.downcase(mime, :ascii)) ->
          {:halt, {:error, :invalid_input}}

        decoded_size(data) > max_bytes ->
          {:halt, {:error, :input_limit}}

        true ->
          {:cont, :ok}
      end
    end)
  end

  # User.normalize_content/1 has already checked the Base64 quartets.
  defp decoded_size(data) do
    size = byte_size(data)

    padding =
      case binary_part(data, size - 2, 2) do
        "==" -> 2
        <<_, ?=>> -> 1
        _ -> 0
      end

    3 * div(size, 4) - padding
  end

  defp replace_audio(part, {parts, usages, bytes}, config, deadline) do
    if audio_part?(part) do
      audio = {:base64, part["data"], part["media_type"]}

      case execute(config, audio, deadline, nil) do
        {:ok, result} ->
          text = "Audio transcript:\n" <> result.text
          bytes = bytes + byte_size(text)
          usages = [result.usage | usages]

          if bytes <= config.max_output_bytes do
            {:cont, {[%{"type" => "text", "text" => text} | parts], usages, bytes}}
          else
            {:halt, error(:transcribe, :output_limit, Usage.sum(Enum.reverse(usages)))}
          end

        {:error, failure} ->
          {:halt, {:error, %{failure | usage: Usage.sum(Enum.reverse([failure.usage | usages]))}}}
      end
    else
      {:cont, {[part | parts], usages, bytes}}
    end
  end

  defp build_tool(config, store, resolver, approval?) do
    operation = config.operation
    {argument, max, description} = tool_spec(operation, config.max_input_bytes)

    Tool.new(
      name: "media_" <> Atom.to_string(operation),
      description: description,
      requires_approval: approval?,
      max_retries: 0,
      parameters_json_schema: %{
        "type" => "object",
        "properties" => %{argument => %{"type" => "string", "minLength" => 1, "maxLength" => max}},
        "required" => [argument],
        "additionalProperties" => false
      },
      call:
        Tool.JSON.with_string_keys(fn ctx, args ->
          run_tool(config, store, resolver, ctx, Map.fetch!(args, argument))
        end)
    )
  end

  defp tool_spec(:transcribe, _),
    do: {"input_ref", 256, "Transcribe an authorized audio reference."}

  defp tool_spec(:ocr, _),
    do: {"input_ref", 256, "Extract text from an authorized document reference."}

  defp tool_spec(:speak, max), do: {"text", max, "Generate speech from text and store the audio."}

  defp tool_spec(:generate_image, max),
    do: {"prompt", max, "Generate images from a prompt and store the result."}

  defp run_tool(config, store, resolver, ctx, value) do
    deadline =
      min(ctx.deadline || :infinity, CallTimeout.deadline(config.timeout))
      |> min(CallTimeout.deadline(Run.ToolBatch.remaining_tool_time()))

    with :ok <- ready(ctx.execution_scope, deadline),
         true <- is_binary(ctx.run_id) and ctx.run_id != "",
         {:ok, input} <- resolve(config.operation, ctx, value, resolver),
         {:ok, result} <- execute(config, input, deadline, ctx.execution_scope, ctx.call_ref) do
      store_result(config, store, ctx.run_id, result)
    else
      {:error, %Error{reason: :result_unconfirmed}} ->
        {:unknown, :result_unconfirmed}

      {:error, %Error{reason: {:usage_limit_exceeded, :budget_cents, _} = reason}} ->
        {:error, reason}

      {:error, %Error{reason: {:accounting_unavailable, "cost", :budget_unavailable} = reason}} ->
        {:error, reason}

      {:error, %Error{reason: reason, usage: usage}}
      when reason in [:invalid_response, :output_limit, :provider_rejected] ->
        {:tool_error, "The media request ended without a deliverable result. Do not repeat it.",
         usage}

      {:error, %Error{}} ->
        {:tool_error, "The media request could not be admitted."}

      _ ->
        {:tool_error, "Media input or execution scope is unavailable."}
    end
  end

  defp resolve(operation, ctx, ref, resolver) when operation in [:transcribe, :ocr] do
    case resolver.(ctx, ref) do
      {:ok, file} -> {:ok, file}
      _ -> {:error, :input_unavailable}
    end
  rescue
    _ -> {:error, :input_unavailable}
  end

  defp resolve(_, _, text, _), do: {:ok, text}

  defp store_result(config, store, run_id, result) do
    with {:ok, encoded} <- Result.encode(config.operation, result),
         size = IO.iodata_length(encoded),
         true <- size <= config.max_output_bytes,
         {:ok, ref} <- ResultStore.write(store, run_id, IO.iodata_to_binary(encoded)) do
      {:ok, %{"ref" => ref, "bytes" => size}, result.usage}
    else
      _ ->
        {:tool_error, "The media result could not be retained. Do not repeat the request.",
         result.usage}
    end
  end
end
