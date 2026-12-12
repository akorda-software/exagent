defmodule ExAgent.Message.Citation do
  @moduledoc stability: :candidate
  @moduledoc """
  A source cited by a model response.

  **Stability — Candidate.**

  The source is an HTTP(S) URL, an attachment ID, or a document ID or zero-based
  document index. It carries no attachment bytes. `quote` is an optional
  excerpt from the source. `source_range` locates it in the source when the
  provider supplies coordinates. `answer_range` locates the citation in
  `ExAgent.Message.Response.text/1` using zero-based, half-open UTF-8 byte offsets.

  Source identifiers are limited to 2,048 bytes, titles to 256 bytes and quotes
  to 1,024 bytes. A response can hold up to 32 citations and 16,384 bytes of
  citation array JSON. Identifiers, titles and quotes are application content.
  """

  defmodule Range do
    @moduledoc stability: :candidate
    @moduledoc """
    A half-open range. Answer ranges use bytes. Source ranges use the
    provider's coordinates and unit. Page numbers start at one.

    **Stability — Candidate.**
    """
    @derive Jason.Encoder
    @enforce_keys [:unit, :start, :end]
    defstruct [:unit, :start, :end]

    @type unit :: :byte | :character | :page | :content_block
    @type t :: %__MODULE__{unit: unit(), start: non_neg_integer(), end: pos_integer()}
  end

  alias ExAgent.Options

  @derive Jason.Encoder
  @enforce_keys [:kind, :source]
  defstruct [:kind, :source, :title, :quote, :source_range, :answer_range]

  @type kind :: :url | :attachment | :document
  @type source :: String.t() | non_neg_integer()
  @type t :: %__MODULE__{
          kind: kind(),
          source: source(),
          title: String.t() | nil,
          quote: String.t() | nil,
          source_range: Range.t() | nil,
          answer_range: Range.t() | nil
        }

  @source_bytes 2_048
  @title_bytes 256
  @quote_bytes 1_024
  @max_count 32
  @max_json_bytes 16_384
  @max_index 2_147_483_647
  @kinds [:url, :attachment, :document]
  @units [:byte, :character, :page, :content_block]
  @options [:title, :quote, :source_range, :answer_range]

  @doc """
  Build a citation for a custom model. Invalid fields raise `ArgumentError`.
  `ExAgent.Message.new_response/2` checks that answer ranges fit the response.
  """
  @spec new(kind(), source(), keyword()) :: t()
  def new(kind, source, opts \\ []) do
    opts = Options.validate!(opts, "Citation.new", @options)
    citation = struct!(__MODULE__, [kind: kind, source: source] ++ opts)

    unless valid?(citation), do: raise(ArgumentError, "expected a valid citation")
    citation
  end

  @doc false
  def from_provider(kind, source, opts) do
    citation = %__MODULE__{
      kind: kind,
      source: source,
      title: clip(opts[:title], @title_bytes),
      quote: clip(opts[:quote], @quote_bytes),
      source_range: opts[:source_range],
      answer_range: opts[:answer_range]
    }

    if valid?(citation), do: ExAgent.Retention.detach_slices(citation)
  end

  @doc false
  def range(unit, start, stop) do
    range = %Range{unit: unit, start: start, end: stop}
    if range?(range, @units), do: range
  end

  @doc false
  def retain(candidates) do
    {kept, _bytes} =
      Enum.reduce_while(candidates, {[], 2}, fn
        nil, acc ->
          {:cont, acc}

        citation, {kept, bytes} = acc ->
          size = bytes + json_size(citation) + if(kept == [], do: 0, else: 1)

          cond do
            citation in kept or size > @max_json_bytes -> {:cont, acc}
            length(kept) + 1 == @max_count -> {:halt, {[citation | kept], size}}
            true -> {:cont, {[citation | kept], size}}
          end
      end)

    Enum.reverse(kept)
  end

  @doc false
  def valid_list?(citations, answer)
      when is_list(citations) and length(citations) <= @max_count do
    Enum.all?(citations, &valid_for_answer?(&1, answer)) and
      json_size(citations) <= @max_json_bytes
  end

  def valid_list?(_, _), do: false

  @doc false
  def discard_invalid(citations, answer)
      when is_list(citations) and length(citations) <= @max_count do
    valid = Enum.filter(citations, &valid_for_answer?(&1, answer))
    if json_size(valid) <= @max_json_bytes, do: valid, else: retain(valid)
  end

  def discard_invalid(_, _), do: []

  defp valid_for_answer?(citation, answer) do
    valid?(citation) and
      (is_nil(citation.answer_range) or is_binary(answer_slice(answer, citation.answer_range)))
  end

  @doc false
  def unanchor(citations), do: Enum.map(citations, &%{&1 | answer_range: nil})

  @doc false
  def answer_slice(text, %Range{unit: :byte, start: start, end: stop} = range)
      when is_binary(text) do
    if range?(range, [:byte]) and stop <= byte_size(text) and boundary?(text, start) and
         boundary?(text, stop),
       do: binary_part(text, start, stop - start)
  end

  def answer_slice(_, _), do: nil

  @doc false
  def decode!(list) when is_list(list) and length(list) <= @max_count,
    do: Enum.map(list, &decode_citation!/1)

  def decode!(_), do: raise(ArgumentError, "expected a bounded citation array")

  defp decode_citation!(
         %{
           "kind" => kind,
           "source" => source,
           "title" => title,
           "quote" => quote,
           "source_range" => source_range,
           "answer_range" => answer_range
         } = item
       )
       when map_size(item) == 6 do
    new(known_atom(kind, @kinds), source,
      title: title,
      quote: quote,
      source_range: decode_range!(source_range),
      answer_range: decode_range!(answer_range)
    )
  end

  defp decode_citation!(_), do: raise(ArgumentError, "invalid citation")
  defp decode_range!(nil), do: nil

  defp decode_range!(%{"unit" => unit, "start" => start, "end" => stop} = range)
       when map_size(range) == 3,
       do: %Range{unit: known_atom(unit, @units), start: start, end: stop}

  defp decode_range!(_), do: raise(ArgumentError, "invalid citation range")
  defp known_atom(value, atoms), do: Enum.find(atoms, &(Atom.to_string(&1) == value))

  defp valid?(
         %__MODULE__{
           kind: kind,
           source: source,
           title: title,
           quote: quote,
           source_range: source_range,
           answer_range: answer_range
         } = citation
       )
       when map_size(citation) == 7 do
    source?(kind, source) and
      (is_nil(title) or text?(title, @title_bytes)) and
      (is_nil(quote) or text?(quote, @quote_bytes)) and
      (is_nil(source_range) or range?(source_range, @units)) and
      (is_nil(answer_range) or range?(answer_range, [:byte]))
  end

  defp valid?(_), do: false

  defp source?(:url, source) do
    text?(source, @source_bytes) and not Regex.match?(~r/[\x00-\x20\x7f]/, source) and
      match?(
        %URI{scheme: scheme, host: host, userinfo: nil}
        when scheme in ["http", "https"] and is_binary(host) and host != "",
        URI.parse(source)
      )
  end

  defp source?(:document, source), do: index?(source) or text?(source, @source_bytes)
  defp source?(:attachment, source), do: text?(source, @source_bytes)
  defp source?(_, _), do: false

  defp range?(%Range{unit: unit, start: start, end: stop} = range, units)
       when map_size(range) == 4,
       do:
         unit in units and index?(start) and index?(stop) and start < stop and
           (unit != :page or start > 0)

  defp range?(_, _), do: false

  defp index?(value), do: is_integer(value) and value in 0..@max_index

  defp text?(value, limit),
    do: is_binary(value) and byte_size(value) in 1..limit and String.valid?(value)

  defp clip(text, limit) when is_binary(text) and byte_size(text) > limit do
    # A UTF-8 character uses at most four bytes.
    case Enum.find(limit..(limit - 3)//-1, &boundary?(text, &1)) do
      nil -> nil
      offset -> clip(binary_part(text, 0, offset), limit)
    end
  end

  defp clip(text, limit), do: if(text?(text, limit), do: text)

  defp boundary?(text, offset) when offset == byte_size(text), do: true
  defp boundary?(text, offset), do: not match?(<<2::2, _::6>>, binary_part(text, offset, 1))

  defp json_size(value), do: value |> Jason.encode_to_iodata!() |> IO.iodata_length()
end
