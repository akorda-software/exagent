defmodule ExAgent.CustomUsageContractTest do
  use ExUnit.Case, async: true
  alias ExAgent.{Message, RunError, Tool, UsageLimits}
  alias ExAgent.Message.{Part, Usage}

  test "incomplete usage structs and undeclared fields yield typed errors" do
    usage = %Usage{input_tokens: 7, output_tokens: 3}

    for malformed <- [
          Map.delete(usage, :details),
          Map.put(usage, :raw, "private"),
          usage |> Map.delete(:output_tokens) |> Map.put(:raw, "private"),
          %{usage | details: Date.utc_today()}
        ] do
      assert {:error, :invalid_model_usage} = Usage.validate(malformed)

      assert {%Usage{input_tokens: nil, output_tokens: nil}, :invalid_model_usage} =
               ExAgent.Retention.retain_usage(malformed)

      error = assert_raise ArgumentError, fn -> Message.new_response([], usage: malformed) end
      refute Exception.message(error) =~ "private"
    end
  end

  test "response construction pinpoints invalid usage fields without echoing their values" do
    usage = Message.new_response([], usage: %Usage{input_tokens: 7, output_tokens: 3}).usage

    for {path, invalid} <- [
          {"input_tokens", %{usage | input_tokens: -1}},
          {"accounting.source",
           %{usage | accounting: %{"version" => 1, "quality" => "normalized"}}},
          {"accounting.quality", put_in(usage.accounting["quality"], "private marker")},
          {"accounting.availability.output", %{usage | output_tokens: nil}},
          {"accounting.cost.subtotal_cents",
           update_in(usage.accounting["cost"], &Map.delete(&1, "subtotal_cents"))}
        ] do
      error = assert_raise ArgumentError, fn -> Message.new_response([], usage: invalid) end
      assert Exception.message(error) =~ "option :usage.#{path}:"
      refute Exception.message(error) =~ "private marker"
      assert {:error, :invalid_model_usage} = Usage.validate(invalid)
    end
  end

  for mode <- [:sync, :stream_text, :public_stream] do
    test "custom #{mode} preserves partial reported dimensions before budgeted effects" do
      for {input, output} <- [{7, nil}, {nil, 3}, {nil, nil}] do
        journal = start_supervised!({Agent, fn -> [] end}, id: make_ref())
        usage = %Usage{input_tokens: input, output_tokens: output}
        assert {:error, %RunError{partial: result}} = run(usage, journal, unquote(mode))
        assert result.usage_status == if(input || output, do: :partial, else: :unknown)
        assert result.cost_status == :unknown
        assert result.cost_cents == nil
        assert {result.usage.input_tokens, result.usage.output_tokens} == {input, output}

        assert result.usage.accounting["quality"] ==
                 if(input || output, do: "reported", else: "unknown")

        assert result.usage.accounting["provider_presence"] == "unknown"
        assert result.request_count == 1
        assert result.tool_calls == 0

        assert [%Part.ToolReturn{status: :not_executed, tool_call_id: "effect-1"}] =
                 returns(result)

        assert Agent.get(journal, & &1) == [:request]
      end
    end
  end

  test "custom complete and explicit zero reported usage admit exactly one effect in all modes" do
    for mode <- [:sync, :stream_text, :public_stream], {input, output} <- [{7, 3}, {0, 0}] do
      journal = start_supervised!({Agent, fn -> [] end}, id: make_ref())

      assert {:ok, result} =
               run(%Usage{input_tokens: input, output_tokens: output}, journal, mode)

      assert result.output == "done"
      assert result.usage_status == :complete
      assert result.cost_status == :known
      assert result.cost_cents == input + output
      assert {result.usage.input_tokens, result.usage.output_tokens} == {input, output}
      assert result.request_count == 2
      assert result.tool_calls == 1
      assert [%Part.ToolReturn{status: :succeeded, content: "saved"}] = returns(result)
      assert Agent.get(journal, &Enum.reverse/1) == [:request, :effect, :request]
    end
  end

  defp run(usage, journal, mode) do
    model = %ExAgent.Models.Test{
      script: [
        fn _, _ ->
          Agent.update(journal, &[:request | &1])

          Message.new_response(
            [%Part.ToolCall{tool_name: "effect", tool_call_id: "effect-1", args: %{}}],
            usage: usage,
            finish_reason: :tool_calls
          )
        end,
        fn _, _ ->
          Agent.update(journal, &[:request | &1])

          Message.new_response([%Part.Text{content: "done"}],
            usage: %Usage{input_tokens: 0, output_tokens: 0},
            finish_reason: :stop
          )
        end
      ]
    }

    tool =
      Tool.new(
        name: "effect",
        takes_ctx: false,
        call: fn _ ->
          Agent.update(journal, &[:effect | &1])
          "saved"
        end
      )

    agent =
      ExAgent.new(model: model, tools: [tool], usage_limits: %UsageLimits{max_budget_cents: 100})

    opts = [estimate_cost: fn _, u -> u.input_tokens + u.output_tokens end]

    case mode do
      :sync ->
        ExAgent.run(agent, "go", opts)

      :stream_text ->
        ExAgent.run(agent, "go", opts ++ [stream_text: true])

      :public_stream ->
        elements = Enum.to_list(ExAgent.run_stream(agent, "go", opts))

        case Enum.filter(elements, &match?({t, _} when t in [:text_delta, :result, :error], &1)) do
          [{:text_delta, %{text: "done"}}, {:result, result}] -> {:ok, result}
          [{:error, %RunError{}} = error] -> error
        end
    end
  end

  defp returns(result) do
    for %Message.Request{parts: parts} <- result.messages,
        %Part.ToolReturn{} = part <- parts,
        do: part
  end
end
