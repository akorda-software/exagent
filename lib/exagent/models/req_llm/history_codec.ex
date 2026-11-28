defmodule ExAgent.Models.ReqLLM.HistoryCodec do
  @moduledoc false

  alias Elixir.ReqLLM, as: Backend
  alias Backend.Message, as: BackendMessage
  alias Backend.Message.ContentPart, as: Content
  alias Backend.Message.ReasoningDetails
  alias ExAgent.Message
  alias ExAgent.Message.{Continuation, FileReference, Part}
  alias ExAgent.Models.ReqLLM.ReasoningPrefix
  alias ExAgent.Models.ReqLLMEnvelope, as: Envelope
  alias ExAgent.Tool.Search.Bridge

  @envelope_instruction "All function calls must use one outer JSON object with an \"arguments\" object containing the declared parameters. For a function with no parameters, use {\"arguments\": {}}. Do not send declared parameters at the top level."

  defguardp is_gemini_signature(signature) when is_binary(signature) and byte_size(signature) > 0

  @type target :: %{
          optional(:responses?) => boolean(),
          optional(:reasoning_binding) => ExAgent.ModelProfile.reasoning_binding(),
          provider: atom(),
          model: String.t(),
          endpoint: String.t() | nil,
          profile: atom(),
          routing: map() | nil,
          reasoning_mode: :enabled | :disabled,
          reasoning_effort: String.t() | nil,
          catalogue_reasoning?: boolean(),
          tool_profile?: boolean(),
          image_tool_results?: boolean(),
          input_modalities: [atom()]
        }

  @spec context!([Message.t()], target(), :portable | :reject, map()) :: Backend.Context.t()
  def context!(messages, target, foreign_history, definitions) do
    {context, _prefix, _resets} =
      request_context!(messages, target, foreign_history, definitions, [])

    context
  end

  def request_context!(messages, target, foreign_history, definitions, options) do
    unless ExAgent.Retention.executable?(messages), do: fail!(:omitted_payload_history)
    entries = Enum.map(Bridge.wire_history(messages), &message!(&1, target, foreign_history))

    # Wire guidance belongs to this qualified transport profile. Keep the
    # caller's canonical history and logical tool arguments unchanged; the
    # mandatory envelope and local validators remain authoritative.
    entries =
      if map_size(definitions) > 0,
        do: [{[Backend.Context.system(@envelope_instruction)], nil} | entries],
        else: entries

    {projected, prefix, resets} = ReasoningPrefix.project(entries, target, options)

    case Backend.Context.normalize(projected) do
      {:ok, context} -> {context, prefix, resets}
      {:error, _} -> fail!(:invalid_history)
    end
  end

  defp message!(%Message.Request{} = request, target, _foreign_history) do
    prefix =
      if is_binary(request.instructions),
        do: [%BackendMessage{role: :system, content: [Content.text(request.instructions)]}],
        else: []

    parts =
      Enum.map(request.parts, fn
        %Part.System{content: text} ->
          %BackendMessage{role: :system, content: text_content!(text)}

        %Part.JobNotice{} = notice ->
          # Providers need a turn input. Keep job metadata out of privileged
          # instructions and identify the host even on profiles that omit name.
          %BackendMessage{
            role: :user,
            name: "exagent_host",
            content: [Content.text(Part.JobNotice.text(notice))]
          }

        %Part.User{content: content} ->
          %BackendMessage{role: :user, content: user_content!(content, target)}

        %Part.ToolReturn{status: :succeeded, content: %ExAgent.Tool.Content{} = content} = part ->
          unless target.image_tool_results?, do: fail!({:unsupported, :image_tool_results})

          unless match?({:ok, _}, ExAgent.Tool.Content.validate(content)),
            do: fail!(:invalid_history)

          Backend.Context.tool_result(part.tool_call_id, part.tool_name, %Backend.ToolResult{
            content: user_content!(content.parts, target)
          })

        %Part.ToolReturn{} = part ->
          tool_result(
            part.tool_call_id,
            part.tool_name,
            part.content,
            part.status != :succeeded,
            target
          )

        %Part.Retry{tool_call_id: id} = part when is_binary(id) ->
          tool_result(id, part.tool_name, part.content, true, target)

        %Part.Retry{content: content} ->
          %BackendMessage{role: :user, content: [Content.text(stringify(content))]}

        _ ->
          fail!({:unsupported, :request_part})
      end)

    {prefix ++ parts, nil}
  end

  # One rule for every profile: a response is native when its continuation is
  # valid and identifies this instance. Unbound text-only responses use the
  # portable projection. Other responses are foreign. The envelope rule
  # encodes tool-call history without revalidating it against current schemas.
  defp message!(%Message.Response{} = response, target, foreign_history) do
    continuation = Continuation.validate!(response.continuation)

    case classify(continuation, response, target) do
      :native ->
        {native_message!(response, continuation, target), {:native, continuation}}

      :lossless ->
        {portable_message!(response, nil, target), nil}

      class when foreign_history == :portable ->
        {portable_message!(response, continuation, target), {{:foreign, class}, continuation}}

      class ->
        fail!({:continuation_mismatch, class})
    end
  end

  defp message!(_, _, _), do: fail!(:invalid_history)

  defp classify(nil, response, _target) do
    if Enum.all?(response.parts, &match?(%Part.Text{}, &1)), do: :lossless, else: :target
  end

  defp classify(continuation, _response, target) do
    identity = Continuation.identity(continuation)

    cond do
      identity["profile"] != to_string(target.profile) or
        identity["provider"] != to_string(target.provider) or
        identity["model"] != target.model or identity["endpoint"] != target.endpoint ->
        :target

      identity["routing"] != target.routing ->
        :routing

      (identity["reasoning_mode"] != :unbound and
         identity["reasoning_mode"] != to_string(target.reasoning_mode)) or
        (identity["reasoning_effort"] != :unbound and
           identity["reasoning_effort"] != target.reasoning_effort) or
          (is_boolean(identity["legacy_reasoning"]) and
             identity["legacy_reasoning"] != target.catalogue_reasoning?) ->
        :mode

      true ->
        :native
    end
  end

  # Another model's response travels as answer text and tool calls. Reasoning,
  # narration and provider metadata belong to its native history.
  defp portable_message!(response, continuation, target) do
    {parts, calls} = Enum.split_with(response.parts, &(not match?(%Part.ToolCall{}, &1)))

    tool_codec!(calls, continuation, target)

    content =
      Enum.flat_map(parts, fn
        %Part.Text{phase: :commentary} -> []
        %Part.Text{content: text} -> [Content.text(text)]
        %Part.Thinking{} -> []
        _ -> fail!({:unsupported, :request_part})
      end)

    tool_calls =
      Enum.map(calls, fn call ->
        # A response without continuation (Test or a custom model) carries
        # logical arguments without the codec marker; they are wrapped once.
        arguments =
          if is_nil(continuation), do: portable_arguments!(call), else: Envelope.encode!(call)

        backend_call!(call, arguments, %{})
      end)

    case {content, tool_calls} do
      {[], []} ->
        if Message.Response.commentary_only?(response),
          do: [],
          else: [%BackendMessage{role: :assistant, content: [Content.text("")], tool_calls: []}]

      _ ->
        [%BackendMessage{role: :assistant, content: content, tool_calls: tool_calls}]
    end
  end

  defp portable_arguments!(call) do
    case ExAgent.Tool.JSON.normalize(call.args) do
      {:ok, args} when is_map(args) -> Jason.encode!(%{"arguments" => args})
      _ -> fail!(:invalid_tool_history)
    end
  end

  defp tool_codec!([], _continuation, _target), do: :ok

  defp tool_codec!(_calls, continuation, target) do
    unless target.tool_profile?, do: fail!({:unsupported, :request_part})

    unless is_nil(continuation) or continuation["arguments_codec"] == Envelope.codec(),
      do: fail!({:unsupported, :tool_history_codec})
  end

  defp backend_call!(call, arguments, metadata) do
    unless is_binary(call.tool_call_id) and call.tool_call_id != "",
      do: fail!(:missing_tool_call_id)

    Backend.ToolCall.new(call.tool_call_id, call.tool_name, arguments)
    |> Backend.ToolCall.put_metadata(metadata)
  end

  # Anthropic and Responses replay provider reasoning from the continuation, the
  # only authority for signatures and encrypted payloads; visible thinking parts
  # are not resent.
  defp native_message!(response, continuation, %{profile: profile} = target)
       when profile in [:anthropic_messages_v1, :openai_responses_v1] do
    {parts, calls} = Enum.split_with(response.parts, &(not match?(%Part.ToolCall{}, &1)))
    tool_codec!(calls, continuation, target)

    content =
      Enum.flat_map(parts, fn
        %Part.Text{} = part ->
          [native_text(part, target)]

        %Part.Thinking{} ->
          []

        _ ->
          fail!({:unsupported, :request_part})
      end)

    tool_calls =
      Enum.map(calls, &backend_call!(&1, Envelope.encode!(&1), metadata!(&1.metadata)))

    # Without `store`, an item lacking encrypted content names nothing the
    # provider can resolve; it is kept in history but not resent.
    items =
      Enum.reject(continuation["reasoning"], fn item ->
        item["kind"] == "responses_reasoning" and is_nil(item["encrypted_content"])
      end)

    # Stateless Responses: no response id may become `previous_response_id`.
    metadata =
      continuation["message_metadata"]
      |> ReasoningPrefix.drop_witness()
      |> metadata!()
      |> Map.delete(:response_id)

    [
      %BackendMessage{
        role: :assistant,
        content: content,
        tool_calls: tool_calls,
        metadata: metadata,
        reasoning_details:
          items
          |> Enum.with_index()
          |> Enum.map(fn {item, index} -> reasoning_detail(item, index) end)
      }
    ]
  end

  # Gemini signs text, thought and function-call parts. The continuation's
  # items are the only authority: each names its part, the part's own copy must
  # agree, and with reasoning the first call must be signed, so stock's dummy
  # signature never stands in for a lost one. A signature only travels with the
  # text it was issued for: a text or thought whose content changed since the
  # response (a capability may rewrite parts) goes unsigned, and unsigned
  # thoughts are not resent.
  defp native_message!(response, continuation, %{profile: :gemini_v1} = target) do
    indexed = Enum.with_index(response.parts)
    signed = gemini_signatures!(continuation["reasoning"], response.parts)
    first_call_signed!(target.reasoning_mode, response.parts, :invalid_history)
    calls = for {%Part.ToolCall{} = call, _} <- indexed, do: call
    tool_codec!(calls, continuation, target)

    content =
      for {%Part.Text{} = part, index} <- indexed do
        Content.text(
          part.content,
          part.metadata |> metadata!() |> signed(intact_signature(signed[index], part))
        )
      end

    thoughts =
      Enum.flat_map(indexed, fn
        {%Part.Thinking{} = part, index} ->
          case intact_signature(signed[index], part) do
            nil -> []
            signature -> [{part.content, signature}]
          end

        _ ->
          []
      end)

    tool_calls =
      for {%Part.ToolCall{} = call, index} <- indexed do
        backend_call!(
          call,
          Envelope.encode!(call),
          call.metadata |> metadata!() |> signed(intact_signature(signed[index], call))
        )
      end

    for {part, _} <- indexed,
        not match?(%Part.Text{}, part) and not match?(%Part.Thinking{}, part) and
          not match?(%Part.ToolCall{}, part),
        do: fail!({:unsupported, :request_part})

    [
      %BackendMessage{
        role: :assistant,
        content: content,
        tool_calls: tool_calls,
        metadata: metadata!(continuation["message_metadata"]),
        reasoning_details:
          thoughts
          |> Enum.with_index()
          |> Enum.map(fn {{text, signature}, index} ->
            %ReasoningDetails{
              text: text,
              signature: signature,
              encrypted?: true,
              provider: :google,
              format: "google-gemini-v1",
              index: index,
              provider_data: %{"thought" => true}
            }
          end)
      }
    ]
  end

  defp native_message!(response, continuation, target) do
    {parts, calls} = Enum.split_with(response.parts, &(not match?(%Part.ToolCall{}, &1)))
    chat? = target.profile in [:chat_tools_v1, :openrouter_chat_tools_v1]
    reasoning? = target.reasoning_mode == :enabled

    if chat? and not reasoning? and continuation["reasoning_details"] != [],
      do: fail!({:unsupported, :request_part})

    tool_codec!(calls, continuation, target)

    content =
      Enum.flat_map(parts, fn
        %Part.Text{} = part ->
          [native_text(part, target)]

        %Part.Thinking{signature: nil, metadata: metadata}
        when target.profile == :chat_tools_v1 and not reasoning? and metadata in [nil, %{}] ->
          []

        %Part.Thinking{} = part ->
          if chat? and not reasoning?, do: fail!({:unsupported, :request_part})

          [
            Content.thinking(
              part.content,
              part.metadata
              |> metadata!()
              |> put_if(:id, part.id)
              |> put_if(:signature, part.signature)
            )
          ]

        _ ->
          fail!({:unsupported, :request_part})
      end)

    tool_calls =
      Enum.map(calls, &backend_call!(&1, Envelope.encode!(&1), metadata!(&1.metadata)))

    [
      %BackendMessage{
        role: :assistant,
        content: content,
        tool_calls: tool_calls,
        metadata: metadata!(continuation["message_metadata"]),
        reasoning_details:
          Enum.map(continuation["reasoning_details"], &reasoning!(&1, target.provider))
      }
    ]
  end

  defp native_text(part, target) do
    metadata = part.metadata |> metadata!() |> put_if(:id, part.id)

    metadata =
      if part.phase && Map.get(target, :responses?, target.profile == :openai_responses_v1),
        do: Map.put(metadata, :phase, Atom.to_string(part.phase)),
        else: metadata

    Content.text(part.content, metadata)
  end

  defp signed(metadata, nil), do: Map.delete(metadata, :thought_signature)
  defp signed(metadata, signature), do: Map.put(metadata, :thought_signature, signature)

  defp gemini_signature(%Part.Text{metadata: metadata}),
    do: (metadata || %{})["thought_signature"]

  defp gemini_signature(%Part.Thinking{signature: signature}), do: signature

  defp gemini_signature(%Part.ToolCall{metadata: metadata}),
    do: (metadata || %{})["thought_signature"]

  defp gemini_signature(_part), do: nil

  # Text and thought signatures are bound to the content they were issued for;
  # a function call's arguments are the canonical history, as in every profile.
  defp gemini_digest(%Part.ToolCall{}), do: nil

  defp gemini_digest(%{content: content}),
    do: Base.encode16(:crypto.hash(:sha256, content), case: :lower)

  defp intact_signature({signature, nil}, _part), do: signature

  defp intact_signature({signature, digest}, part),
    do: if(gemini_digest(part) == digest, do: signature)

  defp intact_signature(nil, _part), do: nil

  @spec gemini_items!([Message.Response.part()], :enabled | :disabled) :: [map()]
  def gemini_items!(parts, reasoning_mode) do
    items =
      parts
      |> Enum.with_index()
      |> Enum.flat_map(fn {part, index} ->
        case gemini_signature(part) do
          nil ->
            []

          signature when is_gemini_signature(signature) ->
            [
              %{
                "kind" => "gemini_signature",
                "part_index" => index,
                "thought_signature" => signature,
                "content_sha256" => gemini_digest(part)
              }
            ]

          _ ->
            fail!({:unsupported, :response_part})
        end
      end)

    first_call_signed!(reasoning_mode, parts, {:unsupported, :response_part})

    items
  end

  # Each item names a distinct part of its kind, and every part's own
  # signature matches. Returns part index => {signature, content digest}.
  defp gemini_signatures!(items, parts) do
    indexed = List.to_tuple(parts)

    signed =
      Enum.reduce(items, %{}, fn
        %{
          "kind" => "gemini_signature",
          "part_index" => index,
          "thought_signature" => signature,
          "content_sha256" => digest
        },
        acc
        when is_gemini_signature(signature) and index < tuple_size(indexed) and
               not is_map_key(acc, index) ->
          call? = match?(%Part.ToolCall{}, elem(indexed, index))
          unless call? == is_nil(digest), do: fail!(:invalid_history)
          Map.put(acc, index, {signature, digest})

        _, _ ->
          fail!(:invalid_history)
      end)

    for {part, index} <- Enum.with_index(parts),
        gemini_signature(part) != elem(Map.get(signed, index, {nil, nil}), 0),
        do: fail!(:invalid_history)

    signed
  end

  # Gemini signs the first function call of a reasoning turn; without it stock
  # would send its validator-skipping dummy.
  defp first_call_signed!(:enabled, parts, reason) do
    case Enum.find(parts, &match?(%Part.ToolCall{}, &1)) do
      nil -> :ok
      call -> unless is_gemini_signature(gemini_signature(call)), do: fail!(reason)
    end
  end

  defp first_call_signed!(_mode, _parts, _reason), do: :ok

  defp reasoning_detail(%{"kind" => "anthropic_thinking"} = item, index) do
    %ReasoningDetails{
      text: item["text"],
      signature: item["signature"],
      encrypted?: item["signature"] != nil,
      provider: :anthropic,
      format: "anthropic-thinking-v1",
      index: index,
      provider_data: %{"type" => "thinking"}
    }
  end

  defp reasoning_detail(%{"kind" => "anthropic_redacted", "data" => data}, index) do
    %ReasoningDetails{
      text: nil,
      signature: nil,
      encrypted?: true,
      provider: :anthropic,
      format: "anthropic-thinking-v1",
      index: index,
      provider_data: %{"type" => "redacted_thinking", "data" => data}
    }
  end

  defp reasoning_detail(%{"kind" => "responses_reasoning"} = item, index) do
    %ReasoningDetails{
      text: nil,
      signature: item["encrypted_content"],
      encrypted?: item["encrypted_content"] != nil,
      provider: :openai,
      format: "openai-responses-v1",
      index: index,
      provider_data: %{"id" => item["id"], "type" => "reasoning", "summary" => item["summary"]}
    }
  end

  defp reasoning_detail(_item, _index), do: fail!({:unsupported, :request_part})

  defp text_content!(text) when is_binary(text), do: [Content.text(text)]
  defp text_content!(_), do: fail!({:unsupported, :request_part})
  defp user_content!(text, _) when is_binary(text), do: [Content.text(text)]

  defp user_content!(parts, target) when is_list(parts) do
    Enum.map(parts, fn part ->
      if FileReference.part?(part),
        do: file_reference_content!(part, target),
        else: inline_content!(Continuation.metadata!(part), target)
    end)
  end

  defp user_content!(_, _), do: fail!({:unsupported, :request_part})

  defp inline_content!(part, target) do
    case part do
      %{"type" => "text", "text" => text} when is_binary(text) and map_size(part) == 2 ->
        Content.text(text)

      %{"type" => "image_url", "url" => url} when is_binary(url) and map_size(part) == 2 ->
        image_allowed!(target)

        case URI.parse(url).scheme do
          scheme when scheme in ["http", "https"] -> Content.image_url(url)
          "data" -> data_image!(url)
          _ -> fail!(:invalid_image_url)
        end

      %{"type" => "image", "data" => data, "media_type" => media}
      when is_binary(data) and is_binary(media) and map_size(part) == 3 ->
        image_allowed!(target)
        unless String.starts_with?(media, "image/"), do: fail!({:unsupported, :modality})

        case Base.decode64(data) do
          {:ok, bytes} -> Content.image(bytes, media)
          :error -> fail!(:invalid_image_data)
        end

      %{"type" => "file", "data" => data, "media_type" => media} = file
      when is_binary(data) and is_binary(media) ->
        default_filename = if media == "application/pdf", do: "document.pdf", else: "audio"
        {filename, rest} = Map.pop(file, "filename", default_filename)

        unless map_size(rest) == 3 and is_binary(filename),
          do: fail!({:unsupported, :request_part})

        file_content!(data, filename, media, target)

      _ ->
        fail!({:unsupported, :request_part})
    end
  end

  # Stock sends an `image_url` as a URL source, and Anthropic rejects `data:` URLs
  # there (HTTP 400). Inline bytes take each provider's native form instead
  # (OpenAI Chat and Responses send the same data URL back).
  defp data_image!("data:" <> rest) do
    with [meta, payload] <- String.split(rest, ",", parts: 2),
         [media | params] <- String.split(meta, ";"),
         true <- String.starts_with?(media, "image/") and List.last(params) == "base64",
         {:ok, bytes} <- Base.decode64(payload, ignore: :whitespace, padding: false) do
      Content.image(bytes, media)
    else
      _ -> fail!(:invalid_image_url)
    end
  end

  defp data_image!(_url), do: fail!(:invalid_image_url)

  # Transports whose stock ReqLLM encoding sends documents: OpenRouter, Anthropic,
  # Google and OpenAI Responses (`input_file`). OpenAI Chat and most
  # OpenAI-compatible transports accept only image attachments.
  @document_providers [:openrouter, :anthropic, :google]

  # Exact MIME types qualified through Gemini's stock inline file encoder.
  @gemini_audio_types ~w(
    audio/wav audio/mp3 audio/aiff audio/aac audio/ogg audio/flac audio/mpeg
    audio/m4a audio/l16 audio/opus audio/alaw audio/mulaw audio/webm
  )
  @max_audio_bytes 1_048_576
  @max_audio_base64_bytes 4 * div(@max_audio_bytes + 2, 3)

  def supports_audio_input?(:google, :gemini_v1, modalities), do: :audio in modalities
  def supports_audio_input?(_, _, _), do: false

  def file_references(:google, :gemini_v1, modalities),
    do: if(:pdf in modalities, do: [{"google", "application/pdf"}], else: [])

  def file_references(:anthropic, :anthropic_messages_v1, modalities) do
    for {modality, media_types} <- [
          {:pdf, ["application/pdf"]},
          {:text, ["text/plain"]},
          {:image, ~w(image/gif image/jpeg image/png image/webp)}
        ],
        modality in modalities,
        media_type <- media_types,
        do: {"anthropic", media_type}
  end

  def file_references(_, _, _), do: []

  defp file_reference_content!(part, target) do
    with {:ok, %{"provider" => owner, "media_type" => media_type} = reference} <-
           FileReference.normalize(part),
         :ok <-
           FileReference.check_requirements(
             [{owner, media_type}],
             Atom.to_string(target.provider),
             file_references(target.provider, target.profile, target.input_modalities)
           ) do
      Content.owned_file_id(reference["file_id"], target.provider,
        media_type: media_type,
        size: reference["size_bytes"]
      )
    else
      :error -> fail!(:invalid_file_reference)
      {:error, reason} -> fail!(reason)
    end
  end

  defp file_content!(data, filename, "application/pdf" = media, target) do
    unless document_transport?(target.provider, target.profile) and
             :pdf in target.input_modalities,
           do: fail!({:unsupported, :modality})

    Content.file(file_data!(data), filename, media)
  end

  defp file_content!(data, filename, media, target) when media in @gemini_audio_types do
    unless supports_audio_input?(target.provider, target.profile, target.input_modalities),
      do: fail!({:unsupported, :modality})

    # Bound the allocation here, then check the exact size after base64 padding.
    check_audio_size!(data, @max_audio_base64_bytes)
    bytes = file_data!(data)
    check_audio_size!(bytes, @max_audio_bytes)
    if bytes == "", do: fail!(:invalid_file_data)

    Content.file(bytes, filename, media)
  end

  defp file_content!(_, _, _, _), do: fail!({:unsupported, :modality})

  defp file_data!(data) do
    case Base.decode64(data) do
      {:ok, bytes} -> bytes
      :error -> fail!(:invalid_file_data)
    end
  end

  defp check_audio_size!(bytes, limit) do
    if byte_size(bytes) > limit, do: fail!({:attachment_limit, :audio})
  end

  defp document_transport?(:openai, profile), do: profile == :openai_responses_v1
  defp document_transport?(provider, _profile), do: provider in @document_providers

  defp image_allowed!(target) do
    unless :image in target.input_modalities,
      do: fail!({:unsupported, :modality})
  end

  defp tool_result(id, name, content, error?, target) do
    text =
      case target do
        %{reasoning_binding: :prefix} -> ordered_tool_text(content)
        _ -> stringify(content)
      end

    %BackendMessage{
      role: :tool,
      tool_call_id: id,
      name: name,
      content: [Content.text(text)],
      metadata: %{is_error: error?}
    }
  end

  defp ordered_tool_text(text) when is_binary(text), do: text

  defp ordered_tool_text(data) do
    case ExAgent.Continuation.Record.canonical(data) do
      {:ok, encoded} ->
        encoded

      _ ->
        # For custom encoders, use their projected JSON when it can be
        # restored faithfully in the same numeric domain as plain tool data.
        case ExAgent.Tool.JSON.result_data(data) do
          {:ok, value} -> ordered_tool_text(value)
          _ -> stringify(data)
        end
    end
  end

  def ordered_tool_results?(messages) do
    Enum.any?(messages, fn
      %Message.Request{parts: parts} -> Enum.any?(parts, &ordered_tool_part?/1)
      _ -> false
    end)
  end

  defp ordered_tool_part?(%Part.ToolReturn{status: :succeeded, content: %ExAgent.Tool.Content{}}),
    do: false

  defp ordered_tool_part?(%Part.ToolReturn{content: value}), do: is_map(value) or is_list(value)

  defp ordered_tool_part?(%Part.Retry{tool_call_id: id, content: value}) when is_binary(id),
    do: is_map(value) or is_list(value)

  defp ordered_tool_part?(_), do: false

  defp stringify(text) when is_binary(text), do: text

  defp stringify(data) do
    encoded = Jason.encode!(data)

    case String.trim_leading(encoded) do
      <<?", _::binary>> -> Jason.decode!(encoded)
      _ -> encoded
    end
  end

  defp reasoning!(data, target_provider) do
    provider =
      Enum.find(
        [nil, target_provider, :openai, :anthropic, :google, :openrouter, :unknown],
        fn value -> if(value, do: to_string(value)) == data["provider"] end
      )

    if data["provider"] && is_nil(provider), do: fail!(:invalid_reasoning_provider)

    %ReasoningDetails{
      text: data["text"],
      signature: data["signature"],
      encrypted?: data["encrypted"],
      provider: provider,
      format: data["format"],
      index: data["index"],
      provider_data: data["provider_data"]
    }
  end

  @metadata_keys ~w(response_id signature thought_signature id encrypted? redacted data is_error phase)a
  defp metadata!(data) do
    data = Continuation.metadata!(data)

    Enum.reduce(@metadata_keys, data, fn key, acc ->
      case Map.pop(acc, Atom.to_string(key)) do
        {nil, _} -> acc
        {value, rest} -> Map.put(rest, key, value)
      end
    end)
  end

  defp put_if(map, _, nil), do: map
  defp put_if(map, key, value), do: Map.put(map, key, value)

  defp fail!(reason), do: throw({:req_llm_adapter, reason})
end
