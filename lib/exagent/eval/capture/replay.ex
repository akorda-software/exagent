defmodule ExAgent.Eval.Capture.Replay do
  @moduledoc false

  alias ExAgent.{Fixture, RunError, Store}
  alias ExAgent.Continuation.{Approval, Record}
  alias ExAgent.Eval.Scenario
  alias ExAgent.Message.Usage
  alias ExAgent.Models.Test
  alias ExAgent.Tool.JSON

  def valid?(
        prompt,
        %{
          "suite" => suite,
          "actions" => actions,
          "tools" => tools,
          "requests" => requests,
          "tool_calls" => calls,
          "usage" => usage
        } = capture
      ) do
    map_size(capture) == 6 and is_binary(prompt) and Record.text?(suite) and
      Record.positive?(requests) and Record.counter?(calls) and usage?(usage) and
      is_list(actions) and Enum.all?(actions, &action?/1) and
      is_map(tools) and Enum.all?(tools, &stub?/1)
  end

  def valid?(_, _), do: false

  defp action?(%{"action" => "resume"} = action), do: map_size(action) == 1

  defp action?(%{"action" => kind, "name" => name, "id" => id} = action) do
    Record.text?(name) and Record.text?(id) and
      case action do
        %{"args" => args} ->
          kind == "edit" and map_size(action) == 4 and is_map(args)

        %{"message" => message} ->
          kind == "deny" and map_size(action) == 4 and Approval.message?(message)

        _ ->
          kind in ~w(approve deny) and map_size(action) == 3
      end
  end

  defp action?(_), do: false

  defp stub?(
         {id,
          %{
            "name" => name,
            "args" => args,
            "status" => status,
            "content" => content,
            "usage" => usage
          } = stub}
       ) do
    Record.text?(id) and Record.text?(name) and is_map(args) and map_size(stub) == 5 and
      (is_nil(usage) or usage?(usage)) and
      case status do
        "succeeded" -> true
        "tool_error" -> is_binary(content)
        "validation_error" -> is_binary(content) and is_nil(usage)
        "failed" -> is_nil(content)
        _ -> false
      end
  end

  defp stub?(_), do: false

  defp usage?(usage) do
    Usage.from_map!(usage)
    true
  rescue
    _ -> false
  end

  def tool_stubs(%{"tools" => tools}) do
    tools
    |> Enum.group_by(fn {_, row} -> row["name"] end)
    |> Map.new(fn {name, calls} ->
      calls = Map.new(calls)

      {name,
       fn ctx, args ->
         case {Map.fetch(calls, ctx.tool_call_id), JSON.normalize(args)} do
           {{:ok, %{"args" => expected} = row}, {:ok, actual}} when expected === actual ->
             tool_result(row)

           _ ->
             {:error, :captured_tool_mismatch}
         end
       end}
    end)
  end

  defp tool_result(%{"status" => "succeeded", "content" => value, "usage" => nil}),
    do: {:ok, value}

  defp tool_result(%{"status" => "succeeded", "content" => value, "usage" => usage}),
    do: {:ok, value, Usage.from_map!(usage)}

  defp tool_result(%{"status" => "tool_error", "content" => text, "usage" => nil}),
    do: {:tool_error, text}

  defp tool_result(%{"status" => "tool_error", "content" => text, "usage" => usage}),
    do: {:tool_error, text, Usage.from_map!(usage)}

  defp tool_result(%{"status" => "validation_error", "content" => text}), do: {:retry, text}
  defp tool_result(%{"status" => "failed", "usage" => nil}), do: {:error, :captured_tool_failure}

  defp tool_result(%{"status" => "failed", "usage" => usage}) do
    {:error, %RunError{reason: :captured_tool_failure, partial: %{usage: Usage.from_map!(usage)}}}
  end

  defp action(%{"action" => "resume"}), do: :resume

  defp action(%{"action" => "approve", "name" => name, "id" => id}), do: {:approve, {name, id}}

  defp action(%{"action" => "edit", "name" => name, "id" => id, "args" => args}),
    do: {:edit, {name, id}, args}

  defp action(%{"action" => "deny", "name" => name, "id" => id, "message" => message}),
    do: {:deny, {name, id}, message}

  defp action(%{"action" => "deny", "name" => name, "id" => id}), do: {:deny, {name, id}}

  def play(agent, entry, opts, script, run) do
    %{capture: capture} = entry.metadata
    actions = Enum.map(capture["actions"], &action/1)
    scenario = Scenario.new([{entry.input, actions}], reviewer: reviewer())
    fixture = Fixture.test_model_only(Keyword.fetch!(opts, :fixture))
    {:ok, owner, table} = Store.ETS.start_isolated()

    try do
      config = config(Store.scoped({Store.ETS, table}, "eval-capture"))
      opts = Keyword.merge(opts, continuation: config, fixture: fixture, observability: false)
      agent = %{agent | model: model(agent.model, script), spend_budget: nil, rate_limiter: nil}

      Fixture.with_ambient(fixture, fn -> run.(agent, scenario, opts) end)
      |> check_trajectory(actions, capture)
    after
      GenServer.stop(owner)
    end
  end

  defp check_trajectory({:scenario, [turn], result, nil, nil} = outcome, actions, capture) do
    if turn.actions == actions and complete?(result, capture),
      do: outcome,
      else: put_elem(outcome, 3, :capture_trajectory_changed)
  end

  defp check_trajectory(outcome, _, _), do: outcome

  def complete?(result, capture) do
    match?(
      %{status: status} when status in [:succeeded, :failed, :cancelled],
      result
    ) and result.request_count == capture["requests"] and
      result.tool_calls == capture["tool_calls"]
  end

  defp model(%Test{profile: profile}, script), do: %Test{profile: profile, script: script}
  defp model(_, script), do: %Test{script: script}

  defp config(store) do
    %{
      store: store,
      durability: :ephemeral,
      expires_at: nil,
      lease_ms: 30_000,
      definition: %{"id" => "eval-capture", "version" => "1"},
      policy: %{"id" => "eval-capture", "version" => "1"},
      model_ref: %{"id" => "eval-capture", "version" => "1"},
      model_codec: %{
        dump: fn model -> {:ok, %{"index" => model.index}} end,
        load: fn model, %{"index" => index} -> {:ok, %{model | index: index}} end
      }
    }
  end

  defp reviewer do
    [actor: "eval-capture", authorize: fn actor, _, _ -> {:ok, actor} end]
  end
end
