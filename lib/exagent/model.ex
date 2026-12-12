defmodule ExAgent.ModelRequestParameters do
  @moduledoc stability: :stable
  @moduledoc candidate_fields: [:output_strict, :strict_tools]
  @moduledoc internal_fields: [
               :attempt_observation,
               :dispatch_scope,
               :fixture,
               :output_policy,
               :output_tool_aliases,
               :output_tool_modules,
               :rate_admission,
               :stream_guard
             ]
  @moduledoc """
  The per-request contract handed to a model. It bundles the tools the agent
  has prepared (function tools + output tools), the negotiated output mode, and
  the structured-output schema (if any).

  **Stability — Stable.**

  The struct is deliberately minimal for now and grows as we add tool/output
  features.
  """
  alias ExAgent.{Tool, Message}

  @type output_mode :: :text | :tool | :native
  @type output_object :: %{json_schema: map(), module: module() | nil}

  defstruct function_tools: [],
            output_tools: [],
            output_functions: [],
            json_output_tools: [],
            output_mode: :text,
            output_strict: false,
            strict_tools: false,
            allow_text_output: true,
            output_object: nil,
            output_policy: nil,
            output_tool_aliases: %{},
            output_tool_modules: %{},
            idempotency_key: nil,
            instructions: [],
            fixture: nil,
            rate_admission: nil,
            attempt_observation: nil,
            dispatch_scope: nil,
            stream_guard: nil,
            tool_call_deltas: false,
            final_step: false,
            deadline: nil

  @typedoc """
  `final_step` marks the last step of an agent with `on_max_steps: :final`.
  Implementations should keep `function_tools` declared but prevent calls to
  them (for example with a `none` or output-tool choice). The loop never
  executes a function call returned in that step.

  `deadline` is the run's absolute deadline in monotonic milliseconds
  (`System.monotonic_time(:millisecond)`), or `nil` without one. It is set for
  each request so a model that makes several attempts (for example
  `ExAgent.Models.Fallback`) can bound them together; it is never persisted.

  `output_functions` names the `output_tools` whose accepted value goes through
  an `ExAgent.Output.function/4`. A model offers them like any output tool;
  the continuation's output descriptor records them.
  `json_output_tools` names branches that produce string-keyed maps.

  Candidate `output_strict` asks the adapter to constrain structured output
  using the declared strict mode. It applies to the output object or output
  tools. Candidate `strict_tools` requires provider constraints on every
  advertised function tool. Both policies leave the local schemas intact.

  A model never receives an agent's `output_mode: :prompted`: the request
  arrives as `:text` without `output_object`, and the schema travels as an
  instruction in the messages.
  """
  @type t :: %__MODULE__{
          function_tools: [Tool.t()],
          output_tools: [Tool.t()],
          output_functions: [String.t()],
          json_output_tools: [String.t()],
          output_mode: output_mode(),
          output_strict: boolean(),
          strict_tools: boolean(),
          allow_text_output: boolean(),
          output_object: output_object() | nil,
          idempotency_key: String.t() | nil,
          instructions: [Message.Part.System.t()],
          tool_call_deltas: boolean(),
          final_step: boolean(),
          deadline: integer() | nil
        }
end

defmodule ExAgent.Model do
  @moduledoc stability: :stable
  @moduledoc """
  Behaviour that every provider model implements.

  **Stability — Stable.**

  A "model" is any struct whose module `@behaviour`s `ExAgent.Model`. The
  struct carries the model's own state (base URL, API key, configured
  options…). Callers never invoke a provider module directly — they go through
  the dispatch functions in this module (`request/4`, `request_stream/4`, …),
  which resolve the implementer from the struct's `__struct__`.

  When a run opens its execution scope, it calls `system/1` and `model_name/1`
  synchronously. Keep both callbacks local and prompt. If either raises,
  throws or exits, admission fails with
  `{:model_request_failed, %ExAgent.RequestError{reason: :invalid_model_identity}}`
  before a request is counted.

  The dispatch functions return every failure as `%ExAgent.RequestError{}`. An
  implementation may return its own `RequestError` or a bare reason; a bare
  reason, a result outside the callback contract (`:invalid_model_result`)
  and the dispatcher's own stream failures are wrapped with `provider: nil`.
  A new response must supply `:stop` or `:tool_calls` as its `finish_reason`
  to enter the run history. Every other finish (including `:length`,
  `:content_filter`, `:cancelled`, `:error`, `:incomplete`, `:unknown` and
  `nil`) ends the run with `{:incomplete_response, finish_reason}` and a
  diagnostic in `partial.pending_response`. Unrecognized values are reported
  as `:unknown`. The historical reader still accepts missing finishes.
  Leave `payload_omitted` unset on new responses. A marked response is
  diagnostic history and cannot supply an answer or trigger a tool.

  This uses Elixir behaviours plus struct dispatch so providers can stay small
  and explicit.
  """

  alias ExAgent.{Message, ModelProfile, ModelSettings, ModelRequestParameters, RequestError}
  alias ExAgent.Message.FileReference
  alias ExAgent.Models.Fallback
  alias ExAgent.Models.ReqLLM.ModelSpec

  @type model :: struct()
  @type messages :: [Message.t()]

  @doc """
  Make a non-streaming request and return a full `Message.Response`.

  Implementations return the (possibly updated) model struct alongside the
  response. Real providers return the model unchanged; stateful models (e.g.
  the script-driven `Test`) thread their internal state through the run this
  way, avoiding globals.

  In a response, supplied tool call IDs must be distinct UTF-8 strings of
  1 to 512 bytes. ExAgent generates an ID when the adapter supplies `nil`.
  End a completed text response with `:stop` and a tool batch with
  `:tool_calls`. These rules also apply to the terminal streaming response.

  Return complete `ExAgent.Message.Response` and part structs. Use UTF-8
  for text, tool names and reasoning, and a map for part metadata. A
  malformed part invalidates the batch before tool dispatch. Tool argument
  errors keep their own validation and retry policy.

  A persisted continuation requires a JSON-portable response, including
  any changes made by after-model hooks.
  """
  @callback request(
              model :: model(),
              messages,
              ModelSettings.t() | nil,
              ModelRequestParameters.t()
            ) :: {:ok, Message.Response.t(), model()} | {:error, term()}

  @doc """
  Make a lazy streaming request. Events are `{:text_delta, binary}` for answer
  text, optional `{:commentary_delta, binary}` for assistant narration,
  optional `{:thinking_delta, binary}` for reasoning, optional
  `{:usage, cumulative_request_usage}`, and exactly one terminal
  `{:response, response, final_model}` or `{:error, reason}`. Usage snapshots
  replace earlier snapshots for this request; they are not additive deltas.
  When `params.tool_call_deltas` is true, implementations may also emit
  `{:tool_call_delta, %{index: index, name: name_or_nil, fragment: binary}}`
  as tool-call arguments are generated. Indices start at zero. The first event for an index carries
  the tool name, later ones carry raw argument JSON fragments. They are a
  preview only; the terminal response stays authoritative. Structured output
  consumers request these fragments independently of raw preview delivery.
  The stock ReqLLM adapter marks its named delta with
  `arguments_codec: :arguments_envelope`; other adapters emit logical JSON.
  Implementations must release resources when enumeration halts. A stream
  ending without a terminal is a protocol error. Implementations may return
  `{:error, _}` directly when streaming is unsupported.

  For buffered and streaming terminals, dispatch discards invalid optional
  citations and keeps the response's recognized finish reason and usage.
  """
  @callback request_stream(
              model :: model(),
              messages,
              ModelSettings.t() | nil,
              ModelRequestParameters.t()
            ) :: Enumerable.t() | {:error, term()}

  @callback model_name(model()) :: String.t()
  @callback system(model()) :: String.t()

  @doc """
  Declares capabilities (optional, with conservative defaults). The core rejects
  function tools and tool-based structured output when `supports_tools` is false.
   Explicit native output requires `supports_json_schema_output: true` before
   request admission. Native JSON/thinking flags do not describe tool-output mode and
  are not used to silently downgrade it. Supported provider file reference pairs
  belong in the `:file_references` field of `ExAgent.ModelProfile`.
  Streaming requires its own callback.
  """
  @callback profile(model()) :: ExAgent.ModelProfile.t()

  @doc """
  Optional no-IO preflight required by persisted continuation. Validate restored
  logical history, provider/endpoint binding and codec/settings using the trusted
  current model and tool inventory. Never dispatch a request from this callback.
  Ordinary runs may use models without this callback. `ExAgent.Models.Fallback`
  honors the result when a candidate implements it.
  """
  @callback validate_resume(model(), messages, ModelSettings.t(), ModelRequestParameters.t()) ::
              :ok | {:error, term()}

  @doc """
  Optional static configuration binding for persisted continuation, without IO.

  Return `{:ok, json_data}` (at most 4096 encoded JSON bytes) or `{:error, reason}`.
  Exclude credentials, transient state and runtime counters. The normalized value
  must be deterministic across equivalent configurations. Absent callbacks return
  `{:ok, nil}`. Frame restore checks both the trusted template and app-codec result;
  a changed binding rejects before resuming effects, including a first uncertain
  Model request with no response history. Callback errors are normalized, not echoed.
  """
  @callback continuation_binding(model()) :: {:ok, term()} | {:error, term()}

  @optional_callbacks [request_stream: 4, profile: 1, validate_resume: 4, continuation_binding: 1]

  @doc "Returns the bounded, portable static continuation binding; no Model IO."
  def continuation_binding(%mod{} = model) do
    _ = Code.ensure_loaded(mod)

    result =
      if function_exported?(mod, :continuation_binding, 1),
        do: mod.continuation_binding(model),
        else: {:ok, nil}

    with {:ok, data} <- result,
         {:ok, data} <- ExAgent.Tool.JSON.normalize(data) do
      if byte_size(Jason.encode!(data)) <= 4096,
        do: {:ok, data},
        else: {:error, :model_continuation_binding_too_large}
    else
      _ -> {:error, :invalid_model_continuation_binding}
    end
  rescue
    _ -> {:error, :invalid_model_continuation_binding}
  catch
    _, _ -> {:error, :invalid_model_continuation_binding}
  end

  @doc false
  # A record written by 2.x stores the v1 ReqLLM and Fallback bindings. They are
  # read canonicalized, so the same configuration still matches; the v1 reader
  # is retired in 4.0.
  def binding_match?(stored, current), do: canonical_binding(stored, current) === current

  defp canonical_binding(%{"adapter" => "req_llm", "version" => 1} = stored, current),
    do: ExAgent.Models.ReqLLM.canonical_binding(stored, current)

  defp canonical_binding(
         %{"adapter" => "exagent.fallback", "version" => 1, "models" => models} = stored,
         current
       )
       when is_list(models) do
    currents =
      case current do
        %{"adapter" => "exagent.fallback", "models" => list}
        when is_list(list) and length(list) == length(models) ->
          list

        _ ->
          List.duplicate(nil, length(models))
      end

    %{stored | "version" => 2, "models" => Enum.zip_with(models, currents, &canonical_binding/2)}
  end

  defp canonical_binding(stored, _current), do: stored

  @doc false
  def resume_preflight?(%mod{}),
    do: Code.ensure_loaded?(mod) and function_exported?(mod, :validate_resume, 4)

  @doc false
  def validate_resume(%mod{} = model, messages, settings, params) do
    with :ok <- validate_file_references(model, messages) do
      if resume_preflight?(model) do
        case mod.validate_resume(
               model,
               messages,
               settings,
               Map.replace(params, :dispatch_scope, nil)
             ) do
          :ok -> :ok
          {:error, _} = error -> error
          _ -> {:error, :invalid_model_continuation_preflight}
        end
      else
        {:error, :model_continuation_preflight_required}
      end
    end
  rescue
    _ -> {:error, :invalid_model_continuation_preflight}
  catch
    _, _ -> {:error, :invalid_model_continuation_preflight}
  end

  @doc false
  def validate_file_references(model, messages) do
    case FileReference.requirements(messages) do
      {:ok, []} ->
        :ok

      {:ok, requirements} ->
        with :ok <- validate_for_run(model), do: validate_file_targets(model, requirements)

      :error ->
        {:error, RequestError.wrap(:invalid_file_reference)}
    end
  end

  # Unlike foreign response history, a user reference cannot be made portable
  # by dropping provider-specific data or skipping an incompatible candidate.
  defp validate_file_targets(model, requirements) do
    model
    |> file_targets()
    |> Stream.with_index()
    |> Enum.reduce_while(:ok, fn {leaf, index}, :ok ->
      case validate_file_target(leaf, requirements, index) do
        :ok -> {:cont, :ok}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp file_targets(%Fallback{models: models}), do: Stream.flat_map(models, &file_targets/1)
  defp file_targets(model), do: [model]

  defp validate_file_target(model, requirements, index) do
    provider = system(model)

    case check_file_profile(model, provider, requirements) do
      :ok ->
        :ok

      {:error, reason}
      when reason in [:file_reference_provider_mismatch, {:unsupported, :file_reference}] ->
        {:error,
         %RequestError{
           provider: nil,
           reason: reason,
           details: %{leaf_index: index, provider: provider}
         }}

      {:error, reason} ->
        {:error, RequestError.wrap(reason)}
    end
  catch
    _, _ -> {:error, RequestError.wrap(:invalid_model_identity)}
  end

  defp check_file_profile(model, provider, requirements) do
    supported = model |> profile() |> ModelProfile.file_references()
    FileReference.check_requirements(requirements, provider, supported)
  catch
    _, _ -> {:error, :invalid_model_profile}
  end

  # --- dispatch ------------------------------------------------------------
  @doc false
  alias ExAgent.Observability.ModelAttempt

  defguard complete_finish?(finish) when finish in [:stop, :tool_calls]

  @doc false
  def normalize_finish(reason)
      when complete_finish?(reason) or
             reason in [:length, :content_filter, :cancelled, :error, :incomplete, :unknown, nil],
      do: reason

  def normalize_finish(_), do: :unknown

  @doc false
  def attempt_settings(_model, settings, nil), do: settings

  # Fallback selects a candidate first. ReqLLM resolves that candidate's HTTP
  # default before bounding it by the shared deadline.
  def attempt_settings(%mod{}, settings, _deadline)
      when mod in [ExAgent.Models.Fallback, ExAgent.Models.ReqLLM],
      do: settings

  def attempt_settings(_model, settings, deadline) do
    settings = settings || %ModelSettings{}
    %{settings | timeout: ExAgent.ExecutionScope.remaining_timeout(deadline, settings.timeout)}
  end

  @spec request(model(), messages, ModelSettings.t() | nil, ModelRequestParameters.t()) ::
          {:ok, Message.Response.t(), model()} | {:error, ExAgent.RequestError.t()}
  def request(%mod{} = model, messages, settings, %{rate_admission: gate} = params)
      when not is_nil(gate) and mod != ExAgent.Models.Fallback do
    ExAgent.Run.RateAdmission.sync(model, settings, gate, fn settings, deadline ->
      request(model, messages, settings, %{params | rate_admission: nil, deadline: deadline})
    end)
  end

  def request(%mod{} = model, messages, settings, params) do
    with :ok <- validate_file_references(model, messages) do
      ExAgent.Fixture.Dispatch.run(:sync, model, messages, settings, params, fn ->
        params = %{params | fixture: nil}
        {observation, scope, params} = adapter_dispatch(model, params)
        admit = fn -> check_adapter_dispatch(observation, scope, params.deadline) end

        ModelAttempt.buffered(observation, model, messages, admit, fn ->
          case mod.request(model, messages, settings, params) do
            {:ok, %Message.Response{} = response, %_{} = updated} ->
              terminal(:ok, response, updated)

            {:error, reason} ->
              sanitize_terminal({:error, RequestError.wrap(reason)})

            _ ->
              {:error, ExAgent.RequestError.wrap(:invalid_model_result)}
          end
        end)
      end)
    end
  end

  @spec request_stream(model(), messages, ModelSettings.t() | nil, ModelRequestParameters.t()) ::
          Enumerable.t()
  def request_stream(%mod{} = model, messages, settings, %{rate_admission: gate} = params)
      when not is_nil(gate) and mod != ExAgent.Models.Fallback do
    ExAgent.Run.RateAdmission.stream(model, settings, gate, fn settings, deadline ->
      request_stream(model, messages, settings, %{
        params
        | rate_admission: nil,
          deadline: deadline
      })
    end)
  end

  def request_stream(%mod{} = model, messages, settings, params) do
    Stream.resource(
      fn ->
        {:open,
         fn ->
           with :ok <- validate_file_references(model, messages) do
             Code.ensure_loaded(mod)

             ExAgent.Fixture.Dispatch.run(:stream, model, messages, settings, params, fn ->
               params = %{params | fixture: nil}

               if function_exported?(mod, :request_stream, 4) do
                 {observation, scope, params} = adapter_dispatch(model, params)
                 admit = fn -> check_adapter_dispatch(observation, scope, params.deadline) end

                 ModelAttempt.stream(observation, model, messages, admit, fn ->
                   case mod.request_stream(model, messages, settings, params) do
                     {:error, _} = error ->
                       [sanitize_terminal(error)]

                     stream ->
                       if Enumerable.impl_for(stream),
                         do: Stream.map(stream, &sanitize_terminal/1),
                         else: [{:error, :invalid_model_result}]
                   end
                 end)
               else
                 [{:error, {:unsupported, :streaming}}]
               end
             end)
           else
             {:error, _} = error -> [error]
           end
         end}
      end,
      &stream_next/1,
      &stream_close/1
    )
  end

  defp adapter_dispatch(%ExAgent.Models.Fallback{}, params),
    do: {nil, nil, %{params | stream_guard: nil}}

  defp adapter_dispatch(model, params) do
    observation = params.attempt_observation

    # ReqLLM reports reasoning resets at its final projection boundary. Let
    # it correlate them without handing the adapter the logical span or scope.
    correlation =
      if is_struct(model, ExAgent.Models.ReqLLM) and observation do
        %{metadata: Map.take(observation.metadata, [:run_id, :model_request_id])}
      end

    {observation, params.dispatch_scope,
     %{params | attempt_observation: correlation, dispatch_scope: nil, stream_guard: nil}}
  end

  defp check_adapter_dispatch(nil, nil, _), do: :ok

  defp check_adapter_dispatch(_, scope, deadline) do
    # A synchronous redactor or host processor can consume the time left
    # between selecting the leaf and entering its adapter.
    with :ok <- ExAgent.RunStream.check_cancellation(),
         false <- ExAgent.ExecutionScope.remaining_timeout(deadline, :infinity) == 0,
         :ok <- ExAgent.ExecutionScope.check_lease(scope) do
      :ok
    else
      true -> {:error, ExAgent.RequestError.wrap(:deadline_exceeded)}
      {:error, reason} -> {:error, ExAgent.RequestError.wrap(reason)}
    end
  end

  defp sanitize_terminal({:response, %Message.Response{} = response, %_{} = model}),
    do: terminal(:response, response, model)

  defp sanitize_terminal(
         {:error, %RequestError{partial_response: %Message.Response{} = partial} = error} = event
       ) do
    if Message.model_response?(partial) do
      event
    else
      # Erasing evidence of a partial response could make a retryable HTTP
      # status eligible for fallback. Keep its presence and any metering.
      {usage, _} = ExAgent.Retention.retain_usage(Map.get(partial, :usage))
      safe = %Message.Response{parts: [], usage: usage, finish_reason: :unknown}
      {:error, %{error | partial_response: safe}}
    end
  end

  defp sanitize_terminal(event), do: event

  # Validate the whole terminal before a fixture or the run can accept
  # any of its parts. Keep the updated adapter and bounded usage on failure.
  defp terminal(tag, response, model) do
    finish = normalize_finish(Map.get(response, :finish_reason))

    # Omission markers describe diagnostic history. Never use the remaining
    # parts of such a response to authorize a fresh tool dispatch.
    if Message.model_response?(response) and is_nil(response.payload_omitted) do
      response = Message.Response.discard_invalid_citations(%{response | finish_reason: finish})
      {tag, response, model}
    else
      {usage, _} = ExAgent.Retention.retain_usage(Map.get(response, :usage))
      partial = %Message.Response{parts: [], usage: usage}

      if complete_finish?(finish) do
        {:error,
         %RequestError{
           provider: nil,
           reason: :invalid_model_result,
           details: %{response_bytes: ExAgent.Retention.bytes(response)},
           partial_response: %{partial | finish_reason: finish},
           model: model
         }}
      else
        # A provider's incomplete finish still outranks payload diagnostics.
        {tag, %{partial | finish_reason: finish}, model}
      end
    end
  end

  defp stream_next({:done, _} = state), do: {:halt, state}

  defp stream_next(state) do
    reduced =
      case state do
        {:open, open} -> Enumerable.reduce(open.(), {:cont, nil}, &suspend_event/2)
        {:next, continuation} -> continuation.({:cont, nil})
      end

    case reduced do
      {:suspended, event, continuation} ->
        case event do
          {type, text}
          when type in [:text_delta, :commentary_delta, :thinking_delta] and is_binary(text) ->
            {[event], {:next, continuation}}

          {:usage, %Message.Usage{}} ->
            {[event], {:next, continuation}}

          {:tool_call_delta, %{index: i, fragment: f}} when is_integer(i) and is_binary(f) ->
            {[event], {:next, continuation}}

          {:response, %Message.Response{}, %_{}} ->
            {[event], {:done, continuation}}

          {:error, reason} ->
            {[stream_error(reason)], {:done, continuation}}

          _ ->
            {[stream_error(:invalid_stream_event)], {:done, continuation}}
        end

      {status, _} when status in [:done, :halted] ->
        {[stream_error(:incomplete_stream)], {:done, nil}}
    end
  rescue
    # A resumed source owns cleanup when its reduction raises. Its previous
    # continuation has been consumed and must never receive a second halt.
    error -> {[stream_error(error)], {:done, nil}}
  catch
    kind, reason -> {[stream_error({kind, reason})], {:done, nil}}
  end

  defp stream_error(reason), do: {:error, ExAgent.RequestError.wrap(reason)}

  defp suspend_event(event, _), do: {:suspend, event}

  defp stream_close({_, continuation}) when is_function(continuation, 1) do
    continuation.({:halt, nil})
    :ok
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  defp stream_close(_), do: :ok

  @doc false
  def validate_for_run(model) when is_struct(model, ExAgent.Models.Fallback) do
    with {:error, reason} <- ExAgent.Models.Fallback.validate_tree(model),
         do: {:error, ExAgent.Models.Fallback.own_error(reason)}
  end

  def validate_for_run(_model), do: :ok

  @spec model_name(model()) :: String.t()
  def model_name(%mod{} = model), do: mod.model_name(model)

  @spec system(model()) :: String.t()
  def system(%mod{} = model), do: mod.system(model)

  @spec profile(model()) :: ExAgent.ModelProfile.t()
  def profile(%mod{} = model) do
    Code.ensure_loaded(mod)

    if function_exported?(mod, :profile, 1) do
      normalize_profile(mod.profile(model))
    else
      %ExAgent.ModelProfile{}
    end
  end

  defp normalize_profile(%ModelProfile{} = profile) do
    references =
      Enum.map(ModelProfile.file_references(profile), fn
        {provider, mime} when is_binary(provider) and is_binary(mime) ->
          {provider, String.downcase(mime, :ascii)}

        other ->
          other
      end)

    %{profile | file_references: references}
  end

  defp normalize_profile(profile), do: profile

  @doc """
  Resolve a custom Model struct, Test label, or stock ReqLLM model spec.

  Custom structs are returned unchanged. Catalogue strings, explicit maps, stock
  tuples and `LLMDB.Model` specs resolve through public `ReqLLM.model/1` and use
  `ExAgent.Models.ReqLLM`. An Ollama, LM Studio or vLLM ID missing from the
  catalogue resolves as a stock inline model. The model profile governs tools
  and streaming.
  Pass instance credentials and an explicitly qualified profile with `resolve/2`,
  or construct `ExAgent.Models.ReqLLM` directly. No credentials are read from the
  environment by this resolver. Provider prefixes are those of the ReqLLM
  catalogue; there are no ExAgent-specific aliases.
  """
  @spec resolve(model() | String.t() | map() | tuple(), keyword()) ::
          {:ok, model()} | {:error, term()}
  def resolve(spec, opts \\ [])
  def resolve(%LLMDB.Model{} = spec, opts), do: resolve_backend(spec, opts)
  def resolve(%_{} = model, []), do: {:ok, model}
  def resolve(%_{}, _), do: {:error, :custom_model_options}
  def resolve("test:" <> rest, []), do: {:ok, %ExAgent.Models.Test{label: rest}}
  def resolve("test", []), do: {:ok, %ExAgent.Models.Test{}}
  def resolve(spec, opts), do: resolve_backend(spec, opts)

  defp resolve_backend(spec, opts) do
    with true <- valid_spec_shape?(spec),
         true <-
           Keyword.keyword?(opts) and not Keyword.has_key?(opts, :model) and
             length(Keyword.keys(opts)) == length(Enum.uniq(Keyword.keys(opts))),
         {:ok, resolved} <- ModelSpec.resolve(spec) do
      {:ok, ExAgent.Models.ReqLLM.new(Keyword.put(opts, :model, resolved))}
    else
      _ -> {:error, :invalid_model_spec_or_options}
    end
  rescue
    _ in [ArgumentError, KeyError] -> {:error, :invalid_model_spec_or_options}
  end

  defp valid_spec_shape?({provider, id, []}), do: is_atom(provider) and is_binary(id)
  defp valid_spec_shape?({_, _, _}), do: false

  defp valid_spec_shape?({provider, [{key, id}]}),
    do: is_atom(provider) and key in [:id, :model] and is_binary(id)

  defp valid_spec_shape?({_, _}), do: false
  defp valid_spec_shape?(_), do: true
end
