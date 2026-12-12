defmodule ExAgent.Message do
  @moduledoc stability: :stable
  @moduledoc """
  Message and part types exchanged between the agent and a model.

  **Stability — Stable.**

  It leans into Elixir's native discriminated unions: every part/message is a
  struct, and the `__struct__` field is the discriminator you pattern-match on
  (`case part do %Part.ToolCall{} -> ...`).

  Two top-level messages:

    * `Request`  — sent *to* the model (system/user prompts, tool returns,
      retry prompts).
    * `Response` — returned *by* the model (text, tool calls, thinking).

  Message structs implement `Jason.Encoder` so a whole history can be serialised to
  JSON for persistence or for talking to providers.
  """

  alias ExAgent.Message.{Citation, Usage}
  alias ExAgent.Retention.Marker

  # ---------------------------------------------------------------------------
  # Request parts
  # ---------------------------------------------------------------------------
  defmodule Part do
    @moduledoc stability: :stable
    @moduledoc """
    Request & response part structs.

    **Stability — Stable.**
    """

    @doc false
    def turn_input?(part),
      do: is_struct(part, __MODULE__.User) or is_struct(part, __MODULE__.JobNotice)

    defmodule System do
      @moduledoc stability: :stable
      @moduledoc """
      A system / instruction prompt part.

      **Stability — Stable.**
      """
      @derive [Jason.Encoder]
      @enforce_keys [:content]
      defstruct [:content, :dynamic_ref]

      @type t :: %__MODULE__{
              content: String.t() | [map()],
              dynamic_ref: String.t() | nil
            }
    end

    defmodule User do
      @moduledoc stability: :stable
      @moduledoc """
      A user prompt part: a string or a non-empty list of content parts.

      **Stability — Stable.**

      Content parts are JSON-portable maps (atom or string keys):

        * `%{"type" => "text", "text" => text}`
        * `%{"type" => "image_url", "url" => url}` — `http`, `https` or `data` URL
        * `%{"type" => "image", "data" => base64, "media_type" => "image/png"}`
        * `%{"type" => "file", "data" => base64, "media_type" => media_type}`,
          with an optional `"filename"`. Examples are `"application/pdf"` and
          `"audio/wav"`.
        * A versioned provider file reference built with `file_reference/4`.

      The model decides at request time whether it accepts each modality.
      """
      alias ExAgent.Message.FileReference

      @derive [Jason.Encoder]
      @enforce_keys [:content]
      defstruct [:content, :timestamp]

      @type content_part :: %{required(String.t()) => String.t() | pos_integer()}
      @type t :: %__MODULE__{
              content: String.t() | [content_part()],
              timestamp: DateTime.t() | nil
            }

      @doc stability: :candidate
      @doc """
      Build a v1 provider file reference for a prompt. For a PDF in Gemini,
      pass `:google`, the URI returned by Gemini's Files API,
      `"application/pdf"`, and the declared file size in bytes.
      For Anthropic, pass `:anthropic` and the opaque `file_id` returned by
      its Files API. The model profile declares which media types it accepts.
      Media types have no parameters and are stored in lowercase.

      The host verifies ownership, permissions and validity for the model's
      credentials on every run and resume. ExAgent stores the reference as
      prompt content. Its metadata occupies the history budget. The file stays
      at the provider.

      Raises `ArgumentError` naming the invalid field.
      """
      @spec file_reference(atom() | String.t(), String.t(), String.t(), pos_integer()) ::
              content_part()
      def file_reference(provider, file_id, media_type, size_bytes) do
        case FileReference.new(provider, file_id, media_type, size_bytes) do
          {:ok, part} ->
            part

          {:error, field} ->
            raise ArgumentError, "invalid #{inspect(field)} in provider file reference"
        end
      end

      @doc false
      # Canonical string-keyed parts, so history compares equal after JSON round trips.
      def normalize_content(content) when is_binary(content) do
        if String.valid?(content), do: {:ok, content}, else: {:error, :invalid_prompt}
      end

      def normalize_content(parts) when is_list(parts) and length(parts) > 0 do
        parts
        |> Enum.with_index()
        |> Enum.reduce_while({:ok, []}, fn {part, index}, {:ok, acc} ->
          case normalize_part(part) do
            {:ok, part} -> {:cont, {:ok, [part | acc]}}
            :error -> {:halt, {:error, {:invalid_prompt_part, index}}}
          end
        end)
        |> case do
          {:ok, parts} -> {:ok, Enum.reverse(parts)}
          error -> error
        end
      end

      def normalize_content(_), do: {:error, :invalid_prompt}

      defp normalize_part(part) when is_map(part) and not is_struct(part) do
        if FileReference.part?(part),
          do: FileReference.normalize(part),
          else: normalize_inline(part)
      end

      defp normalize_part(_), do: :error

      defp normalize_inline(part) do
        keys? = Enum.all?(Map.keys(part), &(is_atom(&1) or is_binary(&1)))
        normalized = if keys?, do: Map.new(part, fn {key, value} -> {to_string(key), value} end)

        with true <- keys? and map_size(normalized) == map_size(part),
             normalized =
               Map.update(normalized, "type", nil, &if(is_atom(&1), do: to_string(&1), else: &1)),
             true <-
               Enum.all?(normalized, fn {_, value} ->
                 is_binary(value) and String.valid?(value)
               end),
             true <- valid_part?(normalized) do
          {:ok, normalized}
        else
          _ -> :error
        end
      end

      defp valid_part?(%{"type" => "text", "text" => _} = part), do: map_size(part) == 2

      defp valid_part?(%{"type" => "image_url", "url" => url} = part),
        do: map_size(part) == 2 and URI.parse(url).scheme in ["http", "https", "data"]

      defp valid_part?(%{"type" => "image", "data" => data, "media_type" => media} = part),
        do: map_size(part) == 3 and String.starts_with?(media, "image/") and base64?(data)

      defp valid_part?(%{"type" => "file", "data" => data, "media_type" => media} = part) do
        map_size(Map.delete(part, "filename")) == 3 and media != "" and base64?(data)
      end

      defp valid_part?(_), do: false

      # Keep only the encoded value in admission and history. Backends apply
      # their own decoded size limits before constructing wire attachments.
      defp base64?(data),
        do: data != "" and rem(byte_size(data), 4) == 0 and base64_quartets?(data)

      defguardp base64_char?(char)
                when char in ?A..?Z or char in ?a..?z or char in ?0..?9 or char in [?+, ?/]

      defp base64_quartets?(<<a, b, c, d, rest::binary>>)
           when base64_char?(a) and base64_char?(b) and base64_char?(c) and base64_char?(d),
           do: base64_quartets?(rest)

      defp base64_quartets?(<<a, b, c, ?=>>)
           when base64_char?(a) and base64_char?(b) and base64_char?(c),
           do: true

      defp base64_quartets?(<<a, b, ?=, ?=>>) when base64_char?(a) and base64_char?(b), do: true
      defp base64_quartets?(<<>>), do: true
      defp base64_quartets?(_), do: false
    end

    defmodule JobNotice do
      @moduledoc stability: :stable
      @moduledoc candidate_fields: [:follow_up]
      @moduledoc """
      Host notification of a terminal background job. The tool name is the
      registered name (the definition ID for durable jobs). Read the result
      with the query tools bound to the job's store or durable namespace.
      The candidate `:follow_up` field is the scheduled topic
      (`String.t() | nil`). Other job notices leave it `nil`.

      **Stability — Stable.**
      """
      @enforce_keys [:job_id, :status, :tool_name]
      defstruct [:job_id, :status, :tool_name, :follow_up]

      @statuses ~w(succeeded failed cancelled timeout expired denied)a
      @type t :: %__MODULE__{
              job_id: String.t(),
              status: :succeeded | :failed | :cancelled | :timeout | :expired | :denied,
              tool_name: String.t(),
              follow_up: String.t() | nil
            }

      @doc false
      def valid?(%__MODULE__{job_id: id, status: status, tool_name: name} = part) do
        map_size(part) == 5 and ExAgent.Continuation.Record.text?(id) and
          status in @statuses and is_binary(name) and String.valid?(name) and
          valid_follow_up?(part)
      end

      defp valid_follow_up?(%__MODULE__{follow_up: nil}), do: true

      defp valid_follow_up?(%__MODULE__{job_id: id, status: :succeeded, follow_up: topic}),
        do: ExAgent.Store.FollowUps.reference?(id) and ExAgent.Store.FollowUps.topic?(topic)

      defp valid_follow_up?(_), do: false

      @doc false
      def decode_status(status), do: Enum.find(@statuses, &(Atom.to_string(&1) == status))

      @doc false
      def metadata(%__MODULE__{follow_up: nil} = notice),
        do: Map.take(notice, [:job_id, :status, :tool_name])

      def metadata(%__MODULE__{} = notice),
        do: Map.take(notice, [:job_id, :status, :tool_name, :follow_up])

      @doc "The host's model-facing description, with metadata encoded as JSON."
      @spec text(t()) :: String.t()
      def text(%__MODULE__{follow_up: topic} = notice) when is_binary(topic) do
        "ExAgent scheduled follow-up for this conversation. Address the saved topic.\n" <>
          Jason.encode!(notice)
      end

      def text(%__MODULE__{} = notice) do
        "ExAgent host job notice. Read the result with job_status or wait_job.\n" <>
          Jason.encode!(notice)
      end
    end

    defmodule ToolReturn do
      @moduledoc stability: :stable
      @moduledoc """
      The return value of a tool call, fed back to the model.

      **Stability — Stable.**

      `usage` is an optional contributed token usage (e.g. from a delegated
      sub-agent run) that the agent loop merges into the run's accumulated
      usage. It is `nil` for ordinary tools and is not part of the serialized
      message history (usage is accounted for at runtime).

      `payload_omitted` distinguishes an omitted value from a genuine nil result.
      A genuine nil is serialized as JSON null. A literal string such as
      `"nil"` stays a string when the history is loaded.
      Booleans retain their JSON type. Other atom results are stored as their name.
      Status describes the effect even when its payload was omitted. Such history
      is diagnostic and cannot be executed as ordinary model context.

      `content_withheld` marks a receipt whose content was withheld pending
      tool-output approval or after a veto. The status still describes the effect.
      """
      @derive [Jason.Encoder]
      @enforce_keys [:tool_name, :content, :tool_call_id]
      defstruct [
        :tool_name,
        :content,
        :tool_call_id,
        :usage,
        :payload_omitted,
        content_withheld: false,
        status: :succeeded
      ]

      @type status ::
              :succeeded
              | :deferred
              | :tool_error
              | :validation_error
              | :denied
              | :failed
              | :unknown
              | :not_executed

      @type t :: %__MODULE__{
              tool_name: String.t(),
              content: term(),
              tool_call_id: String.t(),
              usage: Usage.t() | nil,
              content_withheld: boolean(),
              status: status()
            }

      @doc false
      def withhold(%__MODULE__{} = part) do
        content =
          if is_nil(part.payload_omitted) and
               part.status in [:succeeded, :tool_error, :validation_error],
             do: ExAgent.Tool.Result.withheld()

        %{part | content: content, content_withheld: true}
      end
    end

    defmodule Retry do
      @moduledoc stability: :stable
      @moduledoc """
      A retry prompt: validation errors (list of maps) or a plain message,
      sent back to the model so it can correct itself.

      **Stability — Stable.**
      """
      @derive [Jason.Encoder]
      @enforce_keys [:content]
      defstruct [:content, :tool_name, :tool_call_id]

      @type t :: %__MODULE__{
              content: [map()] | String.t(),
              tool_name: String.t() | nil,
              tool_call_id: String.t() | nil
            }
    end

    # -------------------------------------------------------------------------
    # Response parts
    # -------------------------------------------------------------------------
    defmodule Text do
      @moduledoc stability: :stable
      @moduledoc """
      Assistant text with an optional provider phase. Narration has
      phase `:commentary`. Answer text has phase `:final_answer` or `nil`.

      **Stability — Stable.**
      """
      @derive [Jason.Encoder]
      @enforce_keys [:content]
      defstruct [:content, :id, :phase, metadata: %{}]

      @type phase :: :commentary | :final_answer | nil
      @type t :: %__MODULE__{
              content: String.t(),
              id: String.t() | nil,
              phase: phase(),
              metadata: map()
            }

      @doc false
      def valid_phase?(phase), do: phase in [nil, :commentary, :final_answer]

      @doc false
      def answer?(%__MODULE__{phase: phase}), do: phase in [nil, :final_answer]
      def answer?(_), do: false

      @doc false
      def delta_type(:commentary), do: :commentary_delta
      def delta_type(_), do: :text_delta
    end

    defmodule Thinking do
      @moduledoc stability: :stable
      @moduledoc """
      A reasoning / chain-of-thought part (provider-dependent).

      **Stability — Stable.**
      """
      @derive [Jason.Encoder]
      @enforce_keys [:content]
      defstruct [:content, :signature, :id, metadata: %{}]

      @type t :: %__MODULE__{
              content: String.t(),
              signature: String.t() | nil,
              metadata: map(),
              id: String.t() | nil
            }
    end

    defmodule ToolCall do
      @moduledoc stability: :stable
      @moduledoc """
      The model asking the agent to run a tool.

      **Stability — Stable.**

      `args` may be `nil`, a decoded `map()`, or raw JSON `binary()` (the latter
      when the provider streams partial JSON). Use `args_as_map/1` to normalise.
      """
      @derive [Jason.Encoder]
      @enforce_keys [:tool_name]
      defstruct [:tool_name, :args, :tool_call_id, kind: :function, metadata: %{}]

      @type arg :: nil | map() | binary()
      @type kind :: :function | :output | :external
      @type t :: %__MODULE__{
              tool_name: String.t(),
              args: arg(),
              tool_call_id: String.t() | nil,
              kind: kind(),
              metadata: map()
            }

      @doc """
      Decode `args` to a map. Maps pass through and `nil` returns `:empty`.
      Invalid JSON returns `{:error, reason}`. Duplicate object keys, including
      differently escaped spellings of the same key, return a `uniqueKeys` error.
      The agent can ask the model to correct invalid arguments.
      """
      @spec args_as_map(t()) :: {:ok, map()} | {:error, term()} | :empty
      def args_as_map(%__MODULE__{args: nil}), do: :empty
      def args_as_map(%__MODULE__{args: args}) when is_map(args), do: {:ok, args}

      def args_as_map(%__MODULE__{args: args}) when is_binary(args) do
        case ExAgent.Tool.JSON.decode_unique(args) do
          {:ok, map} when is_map(map) -> {:ok, map}
          {:ok, other} -> {:error, {:not_an_object, other}}
          {:error, _} = e -> e
        end
      end

      # A non-conforming args value (e.g. an integer a model/proxy emitted) used
      # to raise FunctionClauseError and crash the tool task. Surface it as a
      # clean error so the run returns {:error, _} and the model can retry.
      def args_as_map(%__MODULE__{args: other}), do: {:error, {:unsupported_args_type, other}}
    end
  end

  # ---------------------------------------------------------------------------
  # Top-level messages
  # ---------------------------------------------------------------------------
  defmodule Request do
    @moduledoc stability: :stable
    @moduledoc """
    A message sent *to* the model.

    **Stability — Stable.**
    """
    @derive [Jason.Encoder]
    @enforce_keys [:parts]
    defstruct [:parts, :instructions, :run_id, :conversation_id, :timestamp]

    @type part ::
            Part.System.t()
            | Part.User.t()
            | Part.JobNotice.t()
            | Part.ToolReturn.t()
            | Part.Retry.t()
    @type t :: %__MODULE__{
            parts: [part()],
            instructions: String.t() | nil,
            run_id: String.t() | nil,
            conversation_id: String.t() | nil,
            timestamp: DateTime.t() | nil
          }
  end

  defmodule Response do
    @moduledoc stability: :stable
    @moduledoc candidate_fields: [:citations]
    @moduledoc """
    A message returned *by* the model.

    **Stability — Stable.**
    """
    @derive [Jason.Encoder]
    @enforce_keys [:parts]
    defstruct [
      :parts,
      :usage,
      :model_name,
      :finish_reason,
      :timestamp,
      :continuation,
      :payload_omitted,
      citations: []
    ]

    @type part :: Part.Text.t() | Part.ToolCall.t() | Part.Thinking.t()
    @type t :: %__MODULE__{
            parts: [part()],
            usage: Usage.t() | nil,
            model_name: String.t() | nil,
            finish_reason: atom() | nil,
            continuation: map() | nil,
            timestamp: DateTime.t() | nil,
            citations: [Citation.t()]
          }

    @doc "Concatenate the answer text in the response."
    @spec text(t()) :: String.t()
    def text(%__MODULE__{parts: parts}) do
      parts
      |> Enum.filter(&Part.Text.answer?/1)
      |> Enum.map_join(& &1.content)
    end

    @doc false
    def commentary_only?(%__MODULE__{} = response) do
      Enum.any?(response.parts, &match?(%Part.Text{phase: :commentary}, &1)) and empty?(response)
    end

    @doc false
    def text_result?(%__MODULE__{parts: [_ | _] = parts} = response),
      do: Enum.all?(parts, &is_struct(&1, Part.Text)) and not commentary_only?(response)

    def text_result?(_), do: false

    @doc stability: :candidate
    @doc "Citations of the model's original answer, in retained order."
    @spec citations(t()) :: [Citation.t()]
    def citations(%__MODULE__{citations: citations}), do: citations

    @doc false
    def valid_citations?(%__MODULE__{citations: []}), do: true

    def valid_citations?(%__MODULE__{citations: citations} = response),
      do: Citation.valid_list?(citations, text(response))

    @doc false
    def discard_invalid_citations(%__MODULE__{citations: []} = response), do: response

    def discard_invalid_citations(%__MODULE__{} = response) do
      %{response | citations: Citation.discard_invalid(response.citations, text(response))}
    rescue
      # Optional citations cannot replace the terminal if its text is malformed.
      _ -> %{response | citations: []}
    end

    @doc false
    def replace_parts(%__MODULE__{} = response, parts) do
      updated = %{response | parts: parts}

      if response.citations == [] or text(response) === text(updated),
        do: updated,
        else: %{updated | citations: Citation.unanchor(response.citations)}
    end

    @doc "All `ToolCall` parts in order."
    @spec tool_calls(t()) :: [Part.ToolCall.t()]
    def tool_calls(%__MODULE__{parts: parts}) do
      Enum.filter(parts, &match?(%Part.ToolCall{}, &1))
    end

    @doc false
    def validate_tool_call_ids(%__MODULE__{} = response) do
      ids = response |> tool_calls() |> Enum.map(& &1.tool_call_id)

      cond do
        Enum.any?(ids, &(not ExAgent.Continuation.Record.text?(&1))) ->
          {:error, :invalid_tool_call_id}

        length(ids) != length(Enum.uniq(ids)) ->
          {:error, :duplicate_tool_call_id}

        true ->
          :ok
      end
    end

    @doc "True if the response contains no tool calls or answer text."
    @spec empty?(t()) :: boolean()
    def empty?(%__MODULE__{} = resp) do
      tool_calls(resp) == [] and text(resp) == ""
    end
  end

  @type t :: Request.t() | Response.t()

  @doc "Build a request with optional instructions, run ID, conversation ID and timestamp."
  @spec new_request([Request.part()], keyword()) :: Request.t()
  def new_request(parts, opts \\ []) do
    ExAgent.Options.validate!(opts, "Message.new_request", [
      :instructions,
      :run_id,
      :conversation_id,
      :timestamp
    ])

    for key <- [:instructions, :run_id, :conversation_id] do
      optional_text!(opts, key, "Message.new_request")
    end

    %Request{
      parts: parts,
      instructions: Keyword.get(opts, :instructions),
      run_id: Keyword.get(opts, :run_id),
      conversation_id: Keyword.get(opts, :conversation_id),
      timestamp: timestamp!(opts)
    }
    |> portable_message!()
  end

  @doc """
  Build a response with optional usage, model name, finish reason, continuation,
  timestamp and citations. Model adapters must supply an explicit finish reason
  for a successful new response.
  """
  @spec new_response([Response.part()], keyword()) :: Response.t()
  def new_response(parts, opts \\ []) do
    opts =
      ExAgent.Options.validate!(opts, "Message.new_response", [
        :usage,
        :model_name,
        :finish_reason,
        :continuation,
        :timestamp,
        citations: []
      ])

    optional_text!(opts, :model_name, "Message.new_response")
    usage = opts[:usage]
    Usage.validate!(usage, "Message.new_response")

    %Response{
      parts: parts,
      usage: if(usage, do: Usage.qualify(usage)),
      model_name: Keyword.get(opts, :model_name),
      finish_reason: Keyword.get(opts, :finish_reason),
      continuation: Keyword.get(opts, :continuation),
      timestamp: timestamp!(opts),
      citations: opts[:citations]
    }
    |> portable_message!()
  end

  defp optional_text!(opts, key, label) do
    value = opts[key]

    ExAgent.Options.check!(
      is_nil(value) or (is_binary(value) and String.valid?(value)),
      label,
      key,
      "nil or UTF-8 text"
    )
  end

  defp timestamp!(opts) do
    case opts[:timestamp] do
      nil -> DateTime.utc_now()
      %DateTime{} = ts -> ts
      _ -> raise ArgumentError, "expected a DateTime timestamp"
    end
  end

  defp portable_message!(message) do
    unless valid_history?([message]),
      do: raise(ArgumentError, "expected a portable message with parts for its role")

    message
  end

  @doc "Flatten a message history into its constituent parts (mostly for tests)."
  @spec parts([t()]) :: [struct()]
  def parts(messages) do
    Enum.flat_map(messages, fn
      %Request{parts: ps} -> ps
      %Response{parts: ps} -> ps
    end)
  end

  # -------------------------------------------------------------------------
  # Serialization (round-trip for persistence: PG/Redis/ETS/file)
  # -------------------------------------------------------------------------
  # The per-struct `@derive Jason.Encoder` drops `__struct__`, so the plain JSON
  # isn't self-describing. These helpers add a `__type__` discriminator and a
  # DateTime round-trip, so a message history can be stored and reconstructed
  # with best-effort fidelity (maps/strings/numbers survive; opaque terms become
  # their inspected string).

  @doc "Serialize a message history to a JSON binary for persistence."
  @spec to_json([t()]) :: String.t()
  def to_json(messages) when is_list(messages) do
    json = encode_history(messages)

    # A custom Jason encoder (including a nested Fragment) can emit arbitrary
    # JSON bytes even when the map encoder enforces unique keys.
    unless ExAgent.Tool.JSON.unique_encoded?(json),
      do: raise(ArgumentError, "expected readable history JSON with unique object keys")

    json
  end

  defp encode_history(messages),
    do: Jason.encode!(Enum.map(messages, &to_encodable/1), maps: :strict)

  @doc false
  def checkpoint_response_json(%Response{} = response) do
    # A fixture or model checkpoint can authorize another step. Diagnostic
    # history may carry omitted data, but an executable checkpoint cannot.
    if valid_message?(response) and ExAgent.Retention.executable?([response]),
      do: {:ok, to_json([response])},
      else: {:error, :invalid_checkpoint_response}
  rescue
    _ in [Jason.EncodeError, ArgumentError, Protocol.UndefinedError] ->
      {:error, :invalid_checkpoint_response}
  end

  defp portable_tool_args?(%Part.ToolCall{args: args}),
    do: match?({:ok, _}, ExAgent.Tool.JSON.normalize(args))

  @doc """
  Parse a JSON binary back into a message history. Each entry must be a
  request or response with a list of parts for that role. Tool arguments
  and result content remain application data. A tool return must include
  `content`, even when its value is JSON null or it carries an omission marker.
  A tool return with an omission marker must include its explicit `status`.
  Older histories without a marker can omit `status`. That legacy form loads
  as `:succeeded`, and `to_json/1` writes the status explicitly.
  Responses without a `citations` field load with an empty citation list.
  A missing, null or legacy `"nil"` finish reason loads as `nil`.
  Malformed bytes return `{:error, :invalid_json}`. A decoded value outside
  the history format or an object with duplicate keys returns `{:error, :invalid_history}`.
  """
  @spec from_json(term()) :: {:ok, [t()]} | {:error, :invalid_json | :invalid_history}
  def from_json(binary) when is_binary(binary) do
    case Jason.decode(binary, strings: :copy, objects: :ordered_objects) do
      {:ok, list} when is_list(list) ->
        case ExAgent.Tool.JSON.unique_value(list) do
          {:ok, objects} -> decode_history(objects)
          {:error, _} -> {:error, :invalid_history}
        end

      {:ok, _} ->
        {:error, :invalid_history}

      {:error, _} ->
        {:error, :invalid_json}
    end
  end

  def from_json(_), do: {:error, :invalid_json}

  defp decode_history(list) do
    messages = Enum.map(list, &from_encodable/1)

    if list_of?(messages, &valid_message?/1),
      do: {:ok, messages},
      else: {:error, :invalid_history}
  rescue
    _ -> {:error, :invalid_history}
  end

  @doc false
  def valid_history?(messages) do
    # Host structs can contain arbitrary terms, including custom JSON encoders.
    # Check both the native fields and the representation a checkpoint will read.
    list_of?(messages, fn msg ->
      valid_message?(msg) and match?({:ok, [_]}, from_json(encode_history([msg])))
    end)
  catch
    _, _ -> false
  end

  @doc false
  def validate_history_option!(history, mode \\ :portable) do
    valid? =
      case mode do
        :portable -> valid_history?(history)
        :native -> list_of?(history, &valid_message?/1)
      end

    unless valid? do
      raise ArgumentError,
            ":message_history must be a list of ExAgent.Message structs; " <>
              "decode persisted history with ExAgent.Message.from_json/1"
    end
  end

  defp list_of?(list, predicate),
    do: is_list(list) and not List.improper?(list) and Enum.all?(list, predicate)

  @request_keys Map.keys(struct(Request))
  @request_part_keys Map.new(
                       [Part.System, Part.User, Part.JobNotice, Part.ToolReturn, Part.Retry],
                       &{&1, Map.keys(struct(&1))}
                     )
  @response_keys Map.keys(struct(Response))
  @text_keys Map.keys(struct(Part.Text))
  @thinking_keys Map.keys(struct(Part.Thinking))
  @call_keys Map.keys(struct(Part.ToolCall))

  # A hook may project the native history, including arbitrary workflow
  # inputs. Validate roles and fields without serializing the transcript.
  @doc false
  def valid_projection?(messages) do
    list_of?(messages, fn
      %Request{} = request ->
        fields?(request, @request_keys) and list_of?(request.parts, &projected_request_part?/1) and
          valid_message?(request)

      %Response{} = response ->
        model_response?(response) and valid_message?(response)

      _ ->
        false
    end)
  end

  defp projected_request_part?(%module{} = part) when is_map_key(@request_part_keys, module) do
    fields?(part, @request_part_keys[module]) and
      (module != Part.User or not is_binary(part.content) or String.valid?(part.content))
  end

  defp projected_request_part?(_), do: false

  # Live model responses may contain a call whose arguments need a repair.
  # Keep that path separate from structural validation and historical JSON.
  # The run checks call IDs and accounts for usage at their own boundaries.
  @doc false
  def model_response?(%Response{} = response) do
    fields?(response, @response_keys) and optional_text?(response.model_name) and
      timestamp?(response.timestamp) and
      (is_nil(response.continuation) or is_map(response.continuation)) and
      model_parts?(response.parts, false)
  end

  @doc false
  def model_parts?(parts, text_only?) do
    list_of?(parts, fn part ->
      (not text_only? or is_struct(part, Part.Text)) and model_part?(part)
    end)
  end

  defp model_part?(%Part.Text{} = part),
    do: fields?(part, @text_keys) and is_map(part.metadata) and response_part?(part)

  defp model_part?(%Part.Thinking{} = part),
    do: fields?(part, @thinking_keys) and is_map(part.metadata) and response_part?(part)

  defp model_part?(%Part.ToolCall{} = part) do
    fields?(part, @call_keys) and is_map(part.metadata) and text?(part.tool_name) and
      part.kind in [:function, :output, :external]
  end

  defp model_part?(_), do: false

  defp fields?(value, keys),
    do: map_size(value) == length(keys) and Enum.all?(keys, &Map.has_key?(value, &1))

  defp valid_message?(%Request{} = r),
    do:
      optional_text?(r.instructions) and optional_text?(r.run_id) and
        optional_text?(r.conversation_id) and timestamp?(r.timestamp) and
        list_of?(r.parts, &request_part?/1)

  defp valid_message?(%Response{} = r),
    do:
      optional_text?(r.model_name) and is_atom(r.finish_reason) and timestamp?(r.timestamp) and
        (is_nil(r.usage) or Usage.validate(r.usage) == :ok) and
        list_of?(r.parts, &response_part?/1) and Response.valid_citations?(r)

  defp valid_message?(_), do: false

  defp request_part?(%Part.JobNotice{} = part), do: Part.JobNotice.valid?(part)

  @history_statuses ~w(succeeded tool_error validation_error denied failed unknown not_executed)a
  defp request_part?(%Part.ToolReturn{} = p),
    do:
      text?(p.tool_name) and optional_text?(p.tool_call_id) and p.status in @history_statuses and
        valid_result?(p.content, p.status)

  defp request_part?(%Part.Retry{} = p),
    do:
      text_or_objects?(p.content) and optional_text?(p.tool_name) and
        optional_text?(p.tool_call_id)

  defp request_part?(%Part.System{} = p),
    do: text_or_objects?(p.content) and optional_text?(p.dynamic_ref)

  # A persisted Composition step can carry any portable JSON input here,
  # including null. New live prompts use User.normalize_content/1 separately.
  defp request_part?(%Part.User{} = p), do: timestamp?(p.timestamp)

  defp request_part?(_), do: false

  defp response_part?(%Part.Text{} = p),
    do: text?(p.content) and optional_text?(p.id) and Part.Text.valid_phase?(p.phase)

  defp response_part?(%Part.Thinking{} = p),
    do: text?(p.content) and optional_text?(p.id) and optional_text?(p.signature)

  defp response_part?(%Part.ToolCall{} = p),
    do:
      text?(p.tool_name) and optional_text?(p.tool_call_id) and is_atom(p.kind) and
        portable_tool_args?(p)

  defp response_part?(_), do: false

  defp valid_result?(%ExAgent.Tool.Content{} = content, status),
    do: status == :succeeded and match?({:ok, _}, ExAgent.Tool.Content.validate(content))

  defp valid_result?(_, _), do: true
  defp text?(value), do: is_binary(value) and String.valid?(value)
  defp optional_text?(value), do: is_nil(value) or text?(value)
  defp text_or_objects?(value), do: text?(value) or list_of?(value, &is_non_struct_map/1)
  defp timestamp?(value), do: is_nil(value) or ExAgent.Timestamp.valid?(value)

  defp to_encodable(%Request{parts: parts} = r) do
    request = %{
      "__type__" => "request",
      "parts" => Enum.map(parts, &to_encodable/1),
      "instructions" => r.instructions
    }

    request
    |> Map.put("run_id", r.run_id)
    |> Map.put("conversation_id", r.conversation_id)
    |> maybe_put_ts(r.timestamp)
  end

  defp to_encodable(%Response{parts: parts} = r) do
    %{
      "__type__" => if(r.payload_omitted, do: "response_omitted_v1", else: "response"),
      "parts" => Enum.map(parts, &to_encodable/1),
      "usage" => to_encodable(r.usage),
      "model_name" => r.model_name,
      "finish_reason" => Atom.to_string(r.finish_reason)
    }
    |> maybe_put_ts(r.timestamp)
    |> put_continuation(r.continuation)
    |> put_omission(r.payload_omitted)
    |> put_citations(r)
  end

  defp to_encodable(nil), do: nil

  defp to_encodable(%Usage{} = usage), do: Usage.to_map(usage)

  defp to_encodable(%Part.System{content: c, dynamic_ref: d}),
    do: %{"__type__" => "system", "content" => c, "dynamic_ref" => d}

  defp to_encodable(%Part.JobNotice{} = part),
    do: Map.put(Part.JobNotice.metadata(part), :__type__, "job_notice_v1")

  defp to_encodable(%Part.User{content: c, timestamp: ts}),
    do: %{"__type__" => "user", "content" => c} |> maybe_put_ts(ts)

  defp to_encodable(%Part.ToolReturn{content: %ExAgent.Tool.Content{parts: parts}} = part) do
    ordinary = to_encodable(%{part | content: parts})
    Map.put(ordinary, "__type__", "tool_return_content_v1")
  end

  defp to_encodable(
         %Part.ToolReturn{tool_name: n, content: c, tool_call_id: id, status: status} = part
       ) do
    %{
      "__type__" => if(part.payload_omitted, do: "tool_return_omitted_v1", else: "tool_return"),
      "tool_name" => n,
      "content" => if(is_atom(c), do: c, else: encode_content(c)),
      "tool_call_id" => id,
      "status" => Atom.to_string(status)
    }
    |> put_omission(part.payload_omitted)
    |> then(fn data ->
      if part.content_withheld, do: Map.put(data, "content_withheld", true), else: data
    end)
  end

  defp to_encodable(%Part.Retry{content: c, tool_name: n, tool_call_id: id}),
    do: %{
      "__type__" => "retry",
      "content" => encode_content(c),
      "tool_name" => n,
      "tool_call_id" => id
    }

  defp to_encodable(%Part.Text{content: c, id: id, phase: phase, metadata: metadata}) do
    part = maybe_put_id(%{"__type__" => "text", "content" => c}, id)
    part = if is_nil(phase), do: part, else: Map.put(part, "phase", Atom.to_string(phase))
    put_metadata(part, metadata)
  end

  defp to_encodable(%Part.Thinking{content: c, signature: s, id: id, metadata: metadata}),
    do:
      maybe_put_id(%{"__type__" => "thinking", "content" => c, "signature" => s}, id)
      |> put_metadata(metadata)

  defp to_encodable(%Part.ToolCall{
         tool_name: n,
         args: a,
         tool_call_id: id,
         kind: k,
         metadata: metadata
       }),
       do:
         %{
           "__type__" => "tool_call",
           "tool_name" => n,
           "args" => a,
           "tool_call_id" => id,
           "kind" => k
         }
         |> put_metadata(metadata)

  defp from_encodable(%{"__type__" => "request"} = r) do
    %Request{
      parts: decode_parts(r["parts"]),
      instructions: r["instructions"],
      run_id: r["run_id"],
      conversation_id: r["conversation_id"],
      timestamp: parse_ts(r["timestamp"])
    }
  end

  defp from_encodable(%{"__type__" => type} = r)
       when type in ["response", "response_omitted_v1"] do
    if type == "response_omitted_v1" and is_nil(r["payload_omitted"]),
      do: raise(ArgumentError, "missing omission marker")

    %Response{
      parts: decode_parts(r["parts"]),
      usage: from_encodable(r["usage"]),
      model_name: r["model_name"],
      finish_reason: decode_finish_reason(r["finish_reason"]),
      continuation: ExAgent.Message.Continuation.validate!(r["continuation"]),
      payload_omitted: Marker.validate!(r["payload_omitted"]),
      timestamp: parse_ts(r["timestamp"]),
      citations: Citation.decode!(Map.get(r, "citations", []))
    }
  end

  defp from_encodable(nil), do: nil

  defp from_encodable(%{"input_tokens" => _, "output_tokens" => _} = u),
    do: Usage.from_map!(u)

  defp from_encodable(%{"__type__" => "system"} = p),
    do: %Part.System{content: p["content"], dynamic_ref: p["dynamic_ref"]}

  defp from_encodable(
         %{"__type__" => "job_notice_v1", "job_id" => id, "status" => status, "tool_name" => name} =
           part
       ) do
    topic = part["follow_up"]

    unless map_size(part) == 4 or
             (map_size(part) == 5 and status == "succeeded" and is_binary(topic)),
           do: raise(ArgumentError, "invalid job notice")

    %Part.JobNotice{
      job_id: id,
      status: Part.JobNotice.decode_status(status),
      tool_name: name,
      follow_up: topic
    }
  end

  defp from_encodable(%{"__type__" => "user"} = p),
    do: %Part.User{content: p["content"], timestamp: parse_ts(p["timestamp"])}

  defp from_encodable(%{"__type__" => "tool_return_content_v1"} = p) do
    content = %ExAgent.Tool.Content{parts: p["content"]}

    unless p["status"] == "succeeded",
      do: raise(ArgumentError, "invalid multimodal tool return")

    part = from_encodable(%{p | "__type__" => "tool_return"})
    %{part | content: content}
  end

  defp from_encodable(%{"__type__" => type} = p)
       when type in ["tool_return", "tool_return_omitted_v1"] do
    if type == "tool_return_omitted_v1" and is_nil(p["payload_omitted"]),
      do: raise(ArgumentError, "missing omission marker")

    unless Map.has_key?(p, "content"), do: raise(ArgumentError, "missing tool return content")

    marker = Marker.validate!(p["payload_omitted"])

    if not is_nil(marker) and not Map.has_key?(p, "status"),
      do: raise(ArgumentError, "missing tool return status for omitted payload")

    part = %Part.ToolReturn{
      tool_name: p["tool_name"],
      content: p["content"],
      tool_call_id: p["tool_call_id"],
      status: tool_return_status(Map.get(p, "status", "succeeded")),
      payload_omitted: marker
    }

    case Map.get(p, "content_withheld", false) do
      false ->
        part

      true ->
        if part.content == Part.ToolReturn.withhold(part).content,
          do: %{part | content_withheld: true},
          else: raise(ArgumentError, "invalid withheld tool return content")

      _ ->
        raise ArgumentError, "invalid tool return content_withheld flag"
    end
  end

  defp from_encodable(%{"__type__" => "retry"} = p),
    do: %Part.Retry{
      content: p["content"],
      tool_name: p["tool_name"],
      tool_call_id: p["tool_call_id"]
    }

  defp from_encodable(%{"__type__" => "text"} = p),
    do: %Part.Text{
      content: p["content"],
      id: p["id"],
      phase: decode_phase(p["phase"]),
      metadata: read_metadata(p)
    }

  defp from_encodable(%{"__type__" => "thinking"} = p),
    do: %Part.Thinking{
      content: p["content"],
      signature: p["signature"],
      metadata: read_metadata(p),
      id: p["id"]
    }

  defp from_encodable(%{"__type__" => "tool_call"} = p),
    do: %Part.ToolCall{
      tool_name: p["tool_name"],
      args: p["args"],
      tool_call_id: p["tool_call_id"],
      kind: decode_tool_kind(p["kind"]),
      metadata: read_metadata(p)
    }

  defp decode_parts(parts) when is_list(parts), do: Enum.map(parts, &from_encodable/1)
  defp decode_parts(_), do: raise(ArgumentError, "message parts must be an array")

  defp decode_phase(nil), do: nil
  defp decode_phase("commentary"), do: :commentary
  defp decode_phase("final_answer"), do: :final_answer
  defp decode_phase(_), do: raise(ArgumentError, "invalid assistant text phase")

  defp read_metadata(part),
    do: ExAgent.Message.Continuation.metadata!(Map.get(part, "metadata", %{}))

  defp put_metadata(map, metadata) do
    case ExAgent.Message.Continuation.metadata!(metadata) do
      empty when map_size(empty) == 0 -> map
      data -> Map.put(map, "metadata", data)
    end
  end

  defp put_omission(map, nil), do: map

  defp put_omission(map, marker),
    do: Map.put(map, "payload_omitted", Marker.validate!(marker))

  defp put_continuation(map, nil), do: map

  defp put_continuation(map, data),
    do: Map.put(map, "continuation", ExAgent.Message.Continuation.validate!(data))

  defp put_citations(map, %Response{citations: []}), do: map

  defp put_citations(map, %Response{} = response) do
    unless Response.valid_citations?(response), do: raise(ArgumentError, "invalid citations")
    Map.put(map, "citations", response.citations)
  end

  defp maybe_put_ts(map, nil), do: map
  defp maybe_put_ts(map, ts), do: Map.put(map, "timestamp", ExAgent.Timestamp.encode!(ts))

  defp maybe_put_id(map, id) when is_binary(id), do: Map.put(map, "id", id)
  defp maybe_put_id(map, _), do: map

  defp parse_ts(nil), do: nil

  defp parse_ts(str) when is_binary(str) do
    case DateTime.from_iso8601(str) do
      {:ok, dt, _} -> dt
      _ -> nil
    end
  end

  for status <- @history_statuses do
    defp tool_return_status(unquote(Atom.to_string(status))), do: unquote(status)
  end

  defp tool_return_status(_), do: raise(ArgumentError, "invalid tool return status")

  # Retain the kind when decoding historical 2.x tool calls in a fresh VM.
  defp decode_tool_kind("unapproved"), do: :unapproved
  defp decode_tool_kind(kind), do: parse_atom(kind)

  defp decode_finish_reason(finish) when finish in [nil, "nil"], do: nil
  defp decode_finish_reason(finish) when is_binary(finish), do: parse_atom(finish) || :unknown

  defp parse_atom(nil), do: nil

  defp parse_atom(str) when is_binary(str) do
    # Avoid atom-table growth when reading untrusted input.
    String.to_existing_atom(str)
  rescue
    ArgumentError -> nil
  end

  defp encode_content(content)
       when is_binary(content) or is_number(content) or is_boolean(content),
       do: content

  defp encode_content(content) when is_map(content) or is_list(content), do: content

  defp encode_content(content), do: inspect(content)
end

defimpl Jason.Encoder, for: ExAgent.Message.Part.JobNotice do
  def encode(notice, opts),
    do: Jason.Encode.map(ExAgent.Message.Part.JobNotice.metadata(notice), opts)
end
