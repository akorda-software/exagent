defmodule ExAgent.Models.Test do
  @moduledoc stability: :stable
  @moduledoc """
  A deterministic, in-process model for development and tests.

  **Stability — Stable.**

  Drop-in replacement for a real provider: it never hits the network and returns
  scripted (or default) `Message.Response`s. This is the workhorse that lets the
  agent loop be developed and unit-tested offline.

  Configuration:

    * `%Test{}` — always replies with a generic text response.
    * `%Test{label: "x"}` — replies with the fixed string `"x"` as text.
    * `:system` and `:model_name` — model identity strings for separate
      quota buckets. Omitting either field or setting it to `nil` uses `"test"`.
    * `:usage` — use `:unknown` (the default) or a `Message.Usage` struct
      for generated text and tool-call replies. Explicit responses supply
      their own usage.
    * `%Test{script: [...]}` — returns each item in order; an item may be a
      `Message.Response`, a string (wrapped as a text part), a `{:tool_calls,
      [ToolCall]}` tuple, a request built with `stream/2`, or a function
      `fn messages, params -> item`.
    * `:profile` — a custom `ExAgent.ModelProfile` struct. To enable audio
      while keeping the default tool and image capabilities, use
      `%Test{profile: %{ExAgent.Model.profile(%Test{}) | supports_audio_input: true}}`.
      To accept a PDF reference under the test provider, set
      `file_references: [{"test", "application/pdf"}]` in the profile.

  An initially empty script uses the label or generic response. A nonempty
  script must cover every expected model request, including requests after tools
  and corrective output. Exhausting it fails the request; it does not silently
  supply a generic response. Two-argument functions receive the message list and
  parameters. A script error (exhausted or invalid item) fails the request with
  `%ExAgent.RequestError{provider: :test, reason: exception}`.
  """
  @behaviour ExAgent.Model

  alias ExAgent.Message, as: Msg
  alias ExAgent.Message.{Part, Response, Usage}
  alias ExAgent.{ModelProfile, RequestError}

  @default_profile %ModelProfile{
    supports_tools: true,
    strict_tools: true,
    supports_image_input: true,
    supports_image_tool_results: true
  }
  defstruct system: nil,
            model_name: nil,
            label: nil,
            script: [],
            # mutated as we consume the script
            index: 0,
            profile: nil,
            usage: :unknown

  @type script_item ::
          Response.t()
          | String.t()
          | {:tool_calls, [Part.ToolCall.t()]}
          | stream_script()
          | ([ExAgent.Message.t()], ExAgent.ModelRequestParameters.t() ->
               script_item())

  @type t :: %__MODULE__{
          system: String.t() | nil,
          model_name: String.t() | nil,
          label: String.t() | nil,
          script: [script_item()],
          index: non_neg_integer(),
          profile: ModelProfile.t() | nil,
          usage: Usage.t() | :unknown
        }

  @type stream_event ::
          {:text_delta | :commentary_delta | :thinking_delta, String.t()}
          | {:tool_call_delta,
             %{
               optional(:name) => String.t() | nil,
               index: non_neg_integer(),
               fragment: String.t()
             }}
          | {:usage, Usage.t() | :unknown}
          | {:await, (-> term())}
  @type terminal :: {:finish, Response.t()} | {:error, RequestError.t()}
  @opaque stream_script :: {:stream, [stream_event()], terminal()}

  @unknown_usage put_in(Usage.qualify(nil).accounting["quality"], "unknown")

  @doc """
  Builds one request for `%Test{script: [...]}`. The event list defines exact
  chunk boundaries. End it with a separate `{:finish, response}` or
  `{:error, %ExAgent.RequestError{}}` terminal. A dispatched terminal advances
  the script index, including on a retryable error. Supply `:stop` or
  `:tool_calls` on a response meant to succeed.

      alias ExAgent.{Models.Test, RequestError}
      failure = %RequestError{provider: :test, reason: :timeout, transport: :timeout}
      %Test{script: [Test.stream([{:text_delta, "draft"}], {:error, failure})]}

  Text and thinking deltas carry UTF-8 strings. Tool argument previews carry
  `%{index: index, name: name_or_nil, fragment: json_fragment}` and are delivered
  when the caller requests them. Supply actual tool calls in the finish response.
  Usage events are cumulative snapshots. Use `:unknown` for unavailable counters.
  The terminal inherits the last snapshot if it has no usage of its own.
  An unknown snapshot alone leaves an error without a partial response.

  An optional `{:await, fn -> ... end}` runs at that point in stream enumeration,
  for example to signal the test process and wait for its reply. Give blocking
  callbacks a finite timeout. Halting enumeration skips later callbacks.
  A buffered request returns the specified terminal directly. Its partial text,
  if any, comes from the error's `partial_response`. Streaming runs also retain
  delivered text in `RunError.partial.pending_response`.
  """
  @spec stream([stream_event()], terminal()) :: stream_script()
  def stream(events, terminal) when is_list(events) do
    {events, usage} = Enum.map_reduce(events, nil, &prepare_event/2)
    {:stream, events, prepare_terminal(terminal, usage)}
  end

  def stream(_, _), do: raise(ArgumentError, "expected a list of Test.stream events")

  defp prepare_event({kind, text} = event, usage)
       when kind in [:text_delta, :commentary_delta, :thinking_delta] and is_binary(text) do
    if String.valid?(text), do: {event, usage}, else: invalid_event!()
  end

  defp prepare_event({:tool_call_delta, %{index: i, fragment: f} = delta} = event, usage)
       when is_integer(i) and i >= 0 and is_binary(f) do
    if String.valid?(f) and
         (is_nil(delta[:name]) or
            (is_binary(delta[:name]) and String.valid?(delta.name))),
       do: {event, usage},
       else: invalid_event!()
  end

  defp prepare_event({:await, fun} = event, usage) when is_function(fun, 0), do: {event, usage}

  defp prepare_event({:usage, :unknown}, previous),
    do: prepare_event({:usage, @unknown_usage}, previous)

  defp prepare_event({:usage, %Usage{} = usage} = event, _) do
    if Usage.validate(usage) == :ok, do: {event, usage}, else: invalid_event!()
  end

  defp prepare_event(_, _), do: invalid_event!()
  defp invalid_event!, do: raise(ArgumentError, "invalid Test.stream event")

  defp prepare_terminal({:finish, %Response{} = response}, usage),
    do: {:finish, %{response | usage: response.usage || usage}}

  defp prepare_terminal({:error, %RequestError{} = error}, usage) do
    partial =
      case error.partial_response do
        %Response{} = r -> %{r | usage: r.usage || usage}
        nil when usage in [nil, @unknown_usage] -> nil
        nil -> %Response{parts: [], usage: usage}
        _ -> raise ArgumentError, "invalid Test.stream partial response"
      end

    {:error, %{error | partial_response: partial}}
  end

  defp prepare_terminal(_, _), do: raise(ArgumentError, "invalid Test.stream terminal")

  @impl true
  def request(model, messages, _settings, params) do
    case pick(model, messages, params) do
      {{:stream, _events, terminal}, next} -> result(terminal, next)
      {response, next} -> {:ok, response, next}
    end
  rescue
    e -> {:error, %RequestError{provider: :test, reason: e}}
  end

  defp result({:finish, response}, next), do: {:ok, response, next}
  defp result({:error, error}, next), do: {:error, %{error | model: next}}

  @impl true
  def request_stream(%__MODULE__{} = model, messages, _settings, params) do
    Stream.flat_map([:start], fn :start -> events(model, messages, params) end)
  end

  defp events(model, messages, params) do
    case pick(model, messages, params) do
      {{:stream, events, terminal}, next} ->
        previews = Stream.flat_map(events, &emit_event(&1, params))
        Stream.concat(previews, [stream_terminal(terminal, next)])

      {response, next} ->
        chunks = response_chunks(response)
        Stream.concat(chunks, [{:response, response, next}])
    end
  rescue
    e -> [{:error, %RequestError{provider: :test, reason: e}}]
  end

  defp emit_event({:tool_call_delta, _}, %{tool_call_deltas: false}), do: []

  defp emit_event({:await, fun}, _) do
    fun.()
    []
  end

  defp emit_event(event, _), do: [event]

  defp stream_terminal({:finish, response}, next), do: {:response, response, next}
  defp stream_terminal({:error, _} = terminal, next), do: result(terminal, next)

  defp response_chunks(%Response{parts: parts} = response) do
    if Enum.any?(parts, &match?(%Part.Text{phase: :commentary}, &1)) do
      Stream.flat_map(parts, fn
        %Part.Text{content: text, phase: phase} ->
          type = Part.Text.delta_type(phase)
          Enum.map(word_chunks(text), &{type, &1})

        _ ->
          []
      end)
    else
      Stream.map(word_chunks(Response.text(response)), &{:text_delta, &1})
    end
  end

  defp word_chunks(""), do: []

  defp word_chunks(text) do
    String.split(text, ~r/(?<=\s)/, trim: true)
  end

  @impl true
  def model_name(%__MODULE__{} = model), do: identity!(model, :model_name)
  @impl true
  def system(%__MODULE__{} = model), do: identity!(model, :system)
  @impl true
  def profile(%__MODULE__{} = model) do
    case Map.get(model, :profile) do
      nil ->
        modes =
          for {mode, true} <- [
                native: @default_profile.supports_json_schema_output,
                tool: @default_profile.supports_tools
              ],
              do: mode

        %{@default_profile | strict_output_modes: modes}

      profile ->
        profile
    end
  end

  @impl true
  def validate_resume(_, _, _, _), do: :ok

  defp identity!(model, field) do
    case Map.get(model, field) do
      nil ->
        "test"

      value ->
        ExAgent.Options.check!(
          ExAgent.Continuation.Record.text?(value),
          "TestModel",
          field,
          "1 to 512 UTF-8 bytes"
        )

        value
    end
  end

  # ---------------------------------------------------------------------------
  defp pick(%__MODULE__{script: [], label: nil} = m, _messages, _params) do
    {text_response("a test response", m), m}
  end

  defp pick(%__MODULE__{script: [], label: label} = m, _messages, _params)
       when is_binary(label) do
    {text_response(label, m), m}
  end

  defp pick(%__MODULE__{script: script, index: idx} = m, messages, params) do
    item =
      case Enum.fetch(script, idx) do
        {:ok, value} ->
          resolve_item(value, messages, params)

        :error ->
          raise ArgumentError, "ExAgent.Models.Test script exhausted at request #{idx + 1}"
      end

    next = %__MODULE__{m | index: idx + 1}

    response =
      case item do
        {:stream, _, _} = stream -> stream
        %Response{} = r -> r
        text when is_binary(text) -> text_response(text, m)
        {:tool_calls, calls} -> tool_call_response(calls, m)
        _ -> raise ArgumentError, "invalid ExAgent.Models.Test response at request #{idx + 1}"
      end

    {response, next}
  end

  defp resolve_item(item, messages, params) when is_function(item, 2),
    do: item.(messages, params)

  defp resolve_item(item, _messages, params) when is_function(item, 1),
    do: item.(params)

  defp resolve_item(item, _messages, _params) when is_function(item, 0),
    do: item.()

  defp resolve_item(item, _messages, _params), do: item

  defp text_response(text, model) do
    Msg.new_response([%Part.Text{content: text}],
      finish_reason: :stop,
      usage: generated_usage(model),
      model_name: model_name(model)
    )
  end

  defp tool_call_response(calls, model) do
    Msg.new_response(calls,
      finish_reason: :tool_calls,
      usage: generated_usage(model),
      model_name: model_name(model)
    )
  end

  defp generated_usage(%__MODULE__{usage: :unknown}), do: @unknown_usage

  defp generated_usage(%__MODULE__{usage: %Usage{} = usage}) do
    :ok = Usage.validate!(usage, "TestModel usage")
    usage
  end

  defp generated_usage(_),
    do: raise(ArgumentError, "TestModel usage must be :unknown or a Usage struct")
end
