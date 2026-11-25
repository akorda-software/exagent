defmodule ExAgent.Models.ReqLLM.Citations do
  @moduledoc false

  alias ExAgent.Message.{Citation, Part}
  alias ReqLLM.Message
  alias ReqLLM.Message.ContentPart
  alias ReqLLM.Response

  @scan_limit 128
  @metadata_keys ~w(source sources citation citations annotation annotations)a
  @all_metadata_keys @metadata_keys ++ Enum.map(@metadata_keys, &Atom.to_string/1)

  def project(:openai_responses_v1, response, parts) do
    case Response.annotations(response) do
      [] ->
        []

      annotations ->
        answer = matching_answer(response, parts)

        annotations
        |> Stream.take(@scan_limit)
        |> Stream.map(&openai(&1, answer))
        |> Citation.retain()
    end
  end

  def project(:anthropic_messages_v1, response, _parts) do
    # Stock 1.31 discards citations on native Messages text blocks and deltas.
    # Consume the portable channel if a normalized response carries them.
    response
    |> Response.sources()
    |> Stream.take(@scan_limit)
    |> Stream.map(&anthropic/1)
    |> Citation.retain()
  end

  def project(:gemini_v1, response, parts) do
    case Response.sources(response) do
      [] -> []
      sources -> gemini(sources, response, parts)
    end
  end

  def project(_, _, _), do: []

  def drop_metadata(metadata) when is_map(metadata), do: Map.drop(metadata, @all_metadata_keys)
  def drop_metadata(metadata), do: metadata

  defp openai(%{"type" => "url_citation", "url" => url} = annotation, answer) do
    with %Citation{} = citation <- Citation.from_provider(:url, url, title: annotation["title"]) do
      %{citation | answer_range: openai_range(annotation, answer, url)}
    end
  end

  defp openai(%{"type" => "file_citation", "file_id" => id} = annotation, _answer),
    do: Citation.from_provider(:attachment, id, title: annotation["filename"])

  defp openai(_, _), do: nil

  # Stock flattens annotations from multiple output items. Verify that the
  # reported character span still contains the cited URL as a link or literal.
  defp openai_range(%{"start_index" => start, "end_index" => stop}, answer, url)
       when is_binary(answer) and is_integer(start) and is_integer(stop) and
              start >= 0 and stop > start and stop <= byte_size(answer) do
    with rest when is_binary(rest) <- skip_characters(answer, start),
         tail when is_binary(tail) <- skip_characters(rest, stop - start),
         first = byte_size(answer) - byte_size(rest),
         last = byte_size(answer) - byte_size(tail),
         span = binary_part(answer, first, last - first),
         true <- cites_url?(span, url) do
      Citation.range(:byte, first, last)
    else
      _ -> nil
    end
  end

  defp openai_range(_, _, _), do: nil

  defp cites_url?(span, url),
    do: span == url or :binary.match(span, ["(" <> url <> ")", "<" <> url <> ">"]) != :nomatch

  defp skip_characters(rest, 0), do: rest
  defp skip_characters(<<_::utf8, rest::binary>>, count), do: skip_characters(rest, count - 1)
  defp skip_characters(_, _), do: nil

  defp anthropic(%{"type" => type, "document_index" => index} = source)
       when type in ["page_location", "char_location", "content_block_location"] and
              is_integer(index) do
    Citation.from_provider(:document, index,
      title: source["document_title"],
      quote: source["cited_text"],
      source_range: anthropic_range(type, source)
    )
  end

  defp anthropic(_), do: nil

  defp anthropic_range("page_location", source),
    do: Citation.range(:page, source["start_page_number"], source["end_page_number"])

  defp anthropic_range("char_location", source),
    do: Citation.range(:character, source["start_char_index"], source["end_char_index"])

  defp anthropic_range("content_block_location", source),
    do: Citation.range(:content_block, source["start_block_index"], source["end_block_index"])

  defp gemini(sources, response, parts) do
    citations =
      sources
      |> Enum.take(@scan_limit)
      |> Enum.flat_map(fn
        %{"uri" => url} = source ->
          List.wrap(Citation.from_provider(:url, url, title: source["title"]))

        _ ->
          []
      end)
      |> Enum.uniq_by(& &1.source)

    by_url = Map.new(citations, &{&1.source, []})
    answer = gemini_answer(response, parts)
    ranges = grounding_ranges(response.provider_meta, answer, by_url)

    citations
    |> Stream.flat_map(fn citation ->
      case Map.fetch!(ranges, citation.source) do
        [] -> [citation]
        spans -> Enum.reverse(spans) |> Enum.map(&%{citation | answer_range: &1})
      end
    end)
    |> Citation.retain()
  end

  defp gemini_answer(
         %{message: %Message{content: [%ContentPart{type: :text} | _]}} = resp,
         parts
       ),
       do: matching_answer(resp, parts)

  defp gemini_answer(_, _), do: nil

  # Grounding chunk indices are in stock's retained grounding metadata. Its
  # normalized sources filter out non-web chunks and therefore lose those indices.
  defp grounding_ranges(
         %{"google" => %{"grounding_metadata" => metadata}},
         answer,
         by_url
       )
       when is_binary(answer) and is_map(by_url) and map_size(by_url) > 0 do
    with %{"groundingChunks" => chunks, "groundingSupports" => supports} <- metadata,
         true <- is_list(chunks) and is_list(supports) do
      chunks = chunks |> Enum.take(@scan_limit) |> List.to_tuple()

      supports
      |> Enum.take(@scan_limit)
      |> Enum.reduce(by_url, &grounding_support(&1, answer, chunks, &2))
    else
      _ -> by_url
    end
  end

  defp grounding_ranges(_, _, by_url), do: by_url

  defp grounding_support(
         %{"segment" => segment, "groundingChunkIndices" => indices},
         answer,
         chunks,
         ranges
       )
       when is_map(segment) and is_list(indices) do
    case gemini_range(segment, answer) do
      %Citation.Range{} = range ->
        indices
        |> Enum.take(@scan_limit)
        |> Enum.reduce(ranges, &record_grounding_range(&1, chunks, range, &2))

      nil ->
        ranges
    end
  end

  defp grounding_support(_, _, _, ranges), do: ranges

  defp gemini_range(%{"endIndex" => stop, "text" => text} = segment, answer)
       when is_binary(text) do
    # Normalization can merge parts. The leading part needs no offset
    # translation, and the provider's segment text must match exactly.
    if Map.get(segment, "partIndex", 0) === 0 do
      range = Citation.range(:byte, Map.get(segment, "startIndex", 0), stop)
      if Citation.answer_slice(answer, range) === text, do: range
    end
  end

  defp gemini_range(_, _), do: nil

  defp record_grounding_range(index, chunks, range, ranges)
       when is_integer(index) and index >= 0 and index < tuple_size(chunks) do
    with %{"web" => %{"uri" => url}} <- elem(chunks, index),
         {:ok, previous} <- Map.fetch(ranges, url),
         false <- range in previous do
      Map.put(ranges, url, [range | previous])
    else
      _ -> ranges
    end
  end

  defp record_grounding_range(_, _, _, ranges), do: ranges

  defp matching_answer(response, parts) do
    answer = Response.text(response)
    projected = for %Part.Text{content: text} <- parts, do: text
    if answer === IO.iodata_to_binary(projected), do: answer
  end
end
