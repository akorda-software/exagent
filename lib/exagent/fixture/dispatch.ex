defmodule ExAgent.Fixture.Dispatch do
  @moduledoc false
  alias ExAgent.{Fixture, Message, Model, RequestError, Tool}
  alias ExAgent.Continuation.Record
  alias ExAgent.Fixture.ResultReferences
  alias ExAgent.Message.{Part, Response}
  alias ExAgent.Models.Fallback
  require Model

  def prepare(nil, _, _, _, _), do: nil

  # A direct replay can answer without entering the Fallback adapter. Check
  # the current group before consuming a cassette entry with the same binding.
  def prepare(f, %Fallback{} = group, messages, settings, params) do
    case Fallback.validate_request(group, messages, params) do
      :ok -> lookup(f, group, messages, settings, params)
      {:error, reason} -> {:invalid_request, Fallback.own_error(reason)}
    end
  end

  def prepare(f, model, messages, settings, params) do
    lookup(f, model, messages, settings, params)
  end

  defp lookup(f, model, messages, settings, params) do
    req = request(model, messages, settings, params)
    {messages, refs} = ResultReferences.request(req["messages"])
    req = %{req | "messages" => messages}
    req = if f.redact_request, do: f.redact_request.(req), else: req
    {:ok, fp} = Record.digest(req)

    case Fixture.lookup(f, req, fp) do
      :record ->
        {:record, f, {req, refs}, fp}

      {:ok, entry} ->
        {:replay, Map.update!(entry, "response", &ResultReferences.replay(&1, refs))}

      {:error, reason} ->
        {:miss, reason}
    end
  rescue
    _ ->
      Fixture.abort(f)
      {:miss, :invalid_fixture_request}
  end

  def mode(nil), do: nil
  def mode({:record, _, _, _}), do: :record
  def mode(_), do: :replay

  def run(kind, model, messages, settings, params, live) do
    dispatch = fn ->
      # Fallback owns its group timeout and preserves earlier provider errors.
      # Each actual leaf passes through this same boundary before its adapter.
      if not is_struct(model, ExAgent.Models.Fallback) and
           ExAgent.ExecutionScope.remaining_timeout(params.deadline, :infinity) == 0,
         do: failure(kind, :deadline_exceeded, nil),
         else: live.()
    end

    if ExAgent.Retention.executable?(messages) do
      case params.fixture do
        %Fixture{} = f ->
          apply_plan(prepare(f, model, messages, settings, params), kind, model, dispatch)

        plan ->
          apply_plan(plan, kind, model, dispatch)
      end
    else
      failure(kind, :omitted_payload_history, nil)
    end
  end

  defp apply_plan(nil, kind, model, live), do: guarded(kind, model, live)
  defp apply_plan({:invalid_request, error}, :sync, _, _), do: {:error, error}
  defp apply_plan({:invalid_request, error}, :stream, _, _), do: [{:error, error}]
  defp apply_plan({:miss, reason}, kind, _, _), do: failure(kind, reason, :fixture)

  defp apply_plan({:replay, entry}, kind, model, _) do
    {:ok, [response]} = Message.from_json(Jason.encode!([entry["response"]]))
    response = %{response | finish_reason: Model.normalize_finish(response.finish_reason)}
    deliver(kind, response, model)
  end

  defp apply_plan({:record, f, req, fp}, kind, model, live) do
    record(kind, f, req, fp, guarded(kind, model, live))
  rescue
    error ->
      Fixture.abort(f)
      reraise error, __STACKTRACE__
  end

  defp guarded(kind, %mod{}, live) do
    allow = Fixture.allowed()

    if is_nil(allow) or mod in allow do
      live.()
    else
      Fixture.denied()
      failure(kind, :live_model_denied, :fixture)
    end
  end

  defp request(model, messages, settings, p) do
    messages =
      messages
      |> Message.to_json()
      |> Jason.decode!()
      |> Enum.map(fn m ->
        m
        |> Map.drop(
          ~w(timestamp run_id conversation_id usage model_name continuation payload_omitted)
        )
        |> Map.update!("parts", fn parts ->
          Enum.map(parts, &Map.drop(&1, ~w(timestamp payload_omitted)))
        end)
      end)

    # The static binding identifies response-affecting configuration (ReqLLM
    # endpoint, profile, reasoning, routing) without credentials. Transport
    # settings (`timeout`) do not change the response and stay out.
    {:ok, binding} = Model.continuation_binding(model)

    %{
      v: 1,
      model: %{system: Model.system(model), name: Model.model_name(model), binding: binding},
      messages: messages,
      instructions: Enum.map(p.instructions, &Map.from_struct/1),
      tools: Enum.map(p.function_tools ++ p.output_tools, &Tool.definition/1),
      output: %{
        mode: p.output_mode,
        schema: p.output_object && p.output_object.json_schema,
        allow_text: p.allow_text_output,
        final_step: p.final_step
      },
      settings: settings && settings |> Map.from_struct() |> Map.delete(:timeout)
    }
    |> Jason.encode!(maps: :strict)
    |> Jason.decode!()
  end

  defp record(:stream, f, req, fp, stream) do
    Stream.flat_map(stream, fn
      {:response, r, m} ->
        case record(:sync, f, req, fp, {:ok, r, m}) do
          {:ok, r, m} when is_function(f.redact_response) -> deliver(:stream, r, m)
          {:ok, r, m} -> [{:response, r, m}]
          error -> [error]
        end

      {:error, _} = error ->
        Fixture.abort(f)
        [error]

      _ when is_function(f.redact_response) ->
        []

      event ->
        [event]
    end)
  end

  defp record(:sync, f, _, _, {:ok, %Response{finish_reason: finish} = response, model})
       when not Model.complete_finish?(finish) do
    Fixture.abort(f)

    {:error,
     %RequestError{
       provider: :fixture,
       reason: {:incomplete_response, finish},
       partial_response: response,
       model: model
     }}
  end

  defp record(:sync, f, {req, refs}, fp, {:ok, r, m}) do
    r = redact_response(r, f.redact_response)

    parts =
      for {p, i} <- Enum.with_index(r.parts) do
        case p do
          %Part.ToolCall{tool_call_id: nil} ->
            %{
              p
              | tool_call_id: deterministic_id(fp, i)
            }

          _ ->
            p
        end
      end

    with {:ok, json} <- Message.checkpoint_response_json(%{r | parts: parts}),
         {:ok, [normalized]} <- Message.from_json(json),
         e = %{
           "fingerprint" => fp,
           "response" => ResultReferences.record(hd(Jason.decode!(json)), refs)
         },
         :ok <-
           Fixture.save_entry(f, if(f.store_requests, do: Map.put(e, "request", req), else: e)) do
      {:ok, normalized, m}
    else
      {:error, reason} ->
        Fixture.abort(f)
        failure(:sync, reason, :fixture)
    end
  end

  defp record(:sync, f, _, _, error),
    do:
      (
        Fixture.abort(f)
        error
      )

  defp redact_response(response, nil), do: response

  defp redact_response(response, redact) do
    # A rewritten response may reuse references. The callback supplies any
    # excerpts and ranges that are safe to record with its replacement text.
    citations =
      Enum.map(response.citations, &%{&1 | answer_range: nil, source_range: nil, quote: nil})

    redacted = redact.(%{response | citations: citations})
    %{redacted | finish_reason: response.finish_reason}
  end

  defp deliver(:sync, r, m), do: {:ok, r, m}

  defp deliver(:stream, r, m) do
    Stream.concat(
      Stream.flat_map(r.parts, fn
        %Part.Text{content: text} ->
          text |> String.split(~r/(?<=\s)/, trim: true) |> Enum.map(&{:text_delta, &1})

        %Part.Thinking{content: text} ->
          [{:thinking_delta, text}]

        _ ->
          []
      end),
      [{:response, r, m}]
    )
  end

  # The shape of the run's own random ids (`Run.new_id("call")`), derived from
  # the request so the next request matches on replay.
  defp deterministic_id(fp, i) do
    <<bytes::binary-size(16), _::binary>> = :crypto.hash(:sha256, fp <> to_string(i))
    "call_" <> Base.url_encode64(bytes, padding: false)
  end

  defp failure(:sync, reason, provider),
    do: {:error, %RequestError{provider: provider, reason: reason}}

  defp failure(:stream, reason, provider), do: [failure(:sync, reason, provider)]
end
