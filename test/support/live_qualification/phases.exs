defmodule G2.Phases do
  alias ExAgent.Message.{Part, Request, Response}

  @answer %{"label" => "accepted", "count" => 7}
  @args %{"marker" => "seven"}
  @receipt "RECEIPT_SEVEN"

  def case?(kind), do: kind in [:phase_tools, :phase_continue]

  def available?(kind, model) do
    not case?(kind) or match?(%ExAgent.Models.ReqLLM{profile: :openai_responses_v1}, model)
  end

  def capture(run) do
    {:ok, requests} = Agent.start_link(fn -> [] end)
    handler = {__MODULE__, make_ref()}

    :ok =
      :telemetry.attach(handler, [:finch, :request, :start], &__MODULE__.observe/4, requests)

    try do
      {result, events} = run.()
      {result, events, Agent.get(requests, &Enum.reverse/1)}
    after
      :ok = :telemetry.detach(handler)
      Agent.stop(requests)
    end
  end

  # Observe the encoded request on both transports without replacing stock's IO.
  # Keep the fields for comparison in memory and never read or export headers.
  def observe(
        _,
        _,
        %{request: %Finch.Request{method: "POST", path: "/v1/responses", body: body}},
        requests
      )
      when is_binary(body) or is_list(body) do
    case Jason.decode(body) do
      {:ok, %{"input" => input} = payload} when is_list(input) ->
        request = Map.take(payload, ~w(input stream store previous_response_id))
        Agent.update(requests, &[request | &1])

      _ ->
        :ok
    end
  end

  def observe(_, _, _, _), do: :ok

  def check(kind, surface, result, effects, admissions, events, requests) do
    transport =
      length(requests) == admissions and
        Enum.all?(requests, fn request ->
          streamed = request["stream"] == true

          streamed == (surface == :stream) and
            request["store"] == false and not Map.has_key?(request, "previous_response_id")
        end)

    {checks, gap} = check_result(kind, surface, result, effects, admissions, events, requests)
    {Map.put(checks, :responses_transport, transport), if(transport, do: gap)}
  end

  # A provider can complete normally without emitting a commentary-only response.
  defp check_result(
         :phase_continue,
         _,
         {:ok, %{messages: [%Request{}, %Response{finish_reason: :stop} = final]} = result},
         0,
         1,
         _,
         _
       ) do
    gap =
      if native_answer?(result, final) and result.request_count == 1 and result.tool_calls == 0,
        do: :commentary_only_terminal_absent

    {%{intermediate_step: false}, gap}
  end

  defp check_result(kind, surface, {:ok, result}, effects, admissions, events, requests) do
    case Enum.filter(result.messages, &is_struct(&1, Response)) do
      [first, final] ->
        narration = phase_text(first, :commentary)
        commentary = String.trim(narration) != ""
        step = intermediate(kind, result, effects, first, final)
        native = native_answer?(result, final)
        answer = phase_text(final, :final_answer)
        two_steps = result.request_count == 2 and result.run_step == 2 and admissions == 2

        checks = %{
          two_steps: two_steps,
          intermediate_step: match?({:ok, _}, step) and Response.text(first) == "",
          intermediate_commentary: commentary,
          native_json: native and answer != "" and answer == Response.text(final),
          native_replay_accepted: commentary and native and replay?(requests, narration, step)
        }

        gap =
          cond do
            kind == :phase_tools and not commentary and match?({:ok, _}, step) and two_steps and
                native ->
              :intermediate_commentary_absent

            commentary and answer == "" and match?({:ok, _}, step) and two_steps and native ->
              :final_answer_phase_absent

            true ->
              nil
          end

        {Map.merge(checks, stream_checks(surface, first, final, events)), gap}

      _ ->
        {%{two_steps: false}, nil}
    end
  end

  defp check_result(_, _, _, _, _, _, _), do: {%{phase_run_completed: false}, nil}

  defp intermediate(:phase_tools, result, 1, %Response{finish_reason: :tool_calls} = first, final)
       when result.tool_calls == 1 do
    with [%Part.ToolCall{tool_name: "record_marker", args: @args, tool_call_id: id}] <-
           Response.tool_calls(first),
         [
           %Request{},
           ^first,
           %Request{
             parts: [
               %Part.ToolReturn{
                 tool_name: "record_marker",
                 tool_call_id: ^id,
                 status: :succeeded,
                 content: @receipt
               }
             ]
           },
           ^final
         ] <- result.messages do
      {:ok, id}
    else
      _ -> :invalid
    end
  end

  defp intermediate(:phase_continue, result, 0, %Response{finish_reason: :stop} = first, final)
       when result.tool_calls == 0 do
    if match?([%Request{}, ^first, ^final], result.messages) and Response.tool_calls(first) == [],
      do: {:ok, nil},
      else: :invalid
  end

  defp intermediate(_, _, _, _, _), do: :invalid

  defp native_answer?(
         %{
           status: :succeeded,
           output_mode: :native,
           output: %G2.Output{label: "accepted", count: 7}
         },
         %Response{finish_reason: :stop} = response
       ) do
    Response.tool_calls(response) == [] and
      Jason.decode(Response.text(response)) == {:ok, @answer}
  end

  defp native_answer?(_, _), do: false

  defp phase_text(response, phase) do
    for %Part.Text{phase: ^phase, content: text} <- response.parts, into: "", do: text
  end

  defp replay?([%{"input" => initial}, %{"input" => replay}], commentary, {:ok, tool_id}) do
    case Enum.split(replay, length(initial)) do
      {^initial, suffix} ->
        {items, tools} =
          suffix
          |> Enum.reject(&(&1["type"] == "reasoning"))
          |> Enum.split_while(&match?(%{"role" => "assistant", "phase" => "commentary"}, &1))

        text =
          for %{"content" => content} <- items,
              %{"type" => "output_text", "text" => text} <- content,
              into: "",
              do: text

        text == commentary and replay_tool?(tools, tool_id)

      _ ->
        false
    end
  end

  defp replay?(_, _, _), do: false

  defp replay_tool?([], nil), do: true

  defp replay_tool?(
         [
           %{
             "type" => "function_call",
             "call_id" => id,
             "name" => "record_marker",
             "arguments" => args
           },
           %{"type" => "function_call_output", "call_id" => id, "output" => @receipt}
         ],
         id
       )
       when is_binary(id) do
    Jason.decode(args) == {:ok, %{"arguments" => @args}}
  end

  defp replay_tool?(_, _), do: false

  defp stream_checks(:stream, first, final, events) do
    stages =
      Enum.filter(events, fn {tag, _} ->
        tag in [:run_step_started, :model_response, :run_step_finished]
      end)

    %{
      ordered_steps:
        stages == [
          {:run_step_started, %{step: 1}},
          {:model_response, %{step: 1, response: first}},
          {:run_step_finished, %{step: 1, outcome: :continued}},
          {:run_step_started, %{step: 2}},
          {:model_response, %{step: 2, response: final}},
          {:run_step_finished, %{step: 2, outcome: :succeeded}}
        ],
      commentary_deltas:
        delta(events, :commentary_delta, 1) == phase_text(first, :commentary) and
          delta(events, :commentary_delta, 2) == phase_text(final, :commentary),
      answer_deltas:
        delta(events, :text_delta, 1) == "" and
          delta(events, :text_delta, 2) == phase_text(final, :final_answer)
    }
  end

  defp stream_checks(:sync, _, _, _), do: %{}

  defp delta(events, tag, step) do
    for {^tag, %{step: ^step, text: text}} <- events, into: "", do: text
  end
end
