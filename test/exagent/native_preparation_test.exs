defmodule ExAgent.NativePreparationTest do
  use ExUnit.Case, async: true
  alias ExAgent.Message.Part

  defmodule Output do
    use Ecto.Schema
    import Ecto.Changeset
    @primary_key false
    embedded_schema do
      field(:count, :integer, default: 7)
    end

    def changeset(data, attrs),
      do: data |> cast(attrs, [:count]) |> validate_number(:count, greater_than: 0)
  end

  defmodule Model do
    @behaviour ExAgent.Model
    defstruct [:owner, :replies]
    def model_name(_), do: "native-preparation"
    def system(_), do: "custom"

    def profile(_),
      do: %ExAgent.ModelProfile{supports_json_schema_output: true, supports_tools: true}

    def request(model, messages, _settings, params) do
      send(model.owner, {:request, params, messages})
      [reply | rest] = model.replies
      parts = if is_list(reply), do: reply, else: [%Part.Text{content: reply}]

      {:ok,
       ExAgent.Message.new_response(parts,
         finish_reason:
           if(Enum.any?(parts, &is_struct(&1, ExAgent.Message.Part.ToolCall)),
             do: :tool_calls,
             else: :stop
           )
       ), %{model | replies: rest}}
    end

    def request_stream(model, messages, settings, params) do
      {:ok, response, model} = request(model, messages, settings, params)
      [{:response, response, model}]
    end
  end

  # Output is read-only in `ExAgent.ModelRequest`: a hook that tries to select
  # another schema or output inventory fails before IO.
  defmodule Select do
    use ExAgent.Capability
    defstruct [:change, from_step: 1]

    def before_model_request(cap, req, _ctx) do
      if req.step >= cap.from_step,
        do: {:ok, %{req | output: cap.change.(req.output)}},
        else: {:ok, req}
    end
  end

  defp invalid_schema,
    do: %{"type" => "object", "properties" => %{"count" => %{"type" => "impossible"}}}

  defp select_schema(fun, from_step \\ 1),
    do: %Select{
      from_step: from_step,
      change: fn output -> %{output | object: %{output.object | json_schema: fun.()}} end
    }

  defp agent(replies, capability) do
    owner = self()

    tool =
      ExAgent.Tool.new(
        name: "effect",
        takes_ctx: false,
        parameters_json_schema: %{type: "object", properties: %{}},
        call: fn _ ->
          send(owner, :effect)
          "confirmed"
        end
      )

    ExAgent.new(
      model: %Model{owner: owner, replies: replies},
      output: Output,
      output_mode: :native,
      tools: [tool],
      capabilities: [capability]
    )
  end

  defp run(agent, :sync), do: ExAgent.run(agent, "prepare")
  defp run(agent, :stream_text), do: ExAgent.run(agent, "prepare", stream_text: true)

  defp run(agent, :run_stream) do
    events = Enum.to_list(ExAgent.run_stream(agent, "prepare"))
    assert [terminal] = Enum.filter(events, &(elem(&1, 0) in [:result, :error]))
    assert List.last(events) == terminal

    case terminal do
      {:result, result} -> {:ok, result}
      {:error, error} -> {:error, error}
    end
  end

  test "a hook-selected schema fails as read-only before requests and sibling tool effects in all modes" do
    for mode <- [:sync, :stream_text, :run_stream] do
      replies = [
        [%Part.ToolCall{tool_name: "effect", args: %{}, tool_call_id: "effect-1"}],
        "{}",
        "{}"
      ]

      assert {:error, error} =
               run(agent(replies, select_schema(fn -> invalid_schema() end)), mode)

      assert error.reason ==
               {:capability_failed, Select, :before_model_request, {:read_only, :output}}

      assert error.partial.request_count == 0
      assert error.partial.tool_calls == 0
      refute_receive {:request, _, _}, 0
      refute_receive :effect, 0
    end
  end

  test "a hook-selected schema rejects ReqLLM before host request admission too" do
    model =
      ExAgent.Models.ReqLLM.new(
        model: %{
          provider: :openai,
          id: "native-preparation",
          extra: %{wire: %{protocol: "openai_chat"}},
          capabilities: %{tools: %{enabled: true}, reasoning: %{enabled: false}}
        },
        api_key: "synthetic",
        base_url: "https://fixture.invalid/v1",
        profile: :chat_tools_v1
      )

    for mode <- [:sync, :stream_text, :run_stream] do
      definition = %{agent([], select_schema(fn -> invalid_schema() end)) | model: model}
      assert {:error, error} = run(definition, mode)

      assert {:capability_failed, Select, :before_model_request, {:read_only, :output}} =
               error.reason

      assert error.partial.request_count == 0
      assert error.partial.tool_calls == 0
      refute_receive :effect, 0
    end
  end

  test "malformed native object and mixed output inventory fail before custom IO" do
    changes = [
      fn output -> %{output | object: nil} end,
      fn output -> %{output | object: %{json_schema: nil}} end,
      fn output -> %{output | tools: [ExAgent.Tool.new(name: "final_result")]} end
    ]

    for mode <- [:sync, :stream_text, :run_stream], change <- changes do
      assert {:error, error} = run(agent(["{}", "{}"], %Select{change: change}), mode)

      assert error.reason ==
               {:capability_failed, Select, :before_model_request, {:read_only, :output}}

      assert error.partial.request_count == 0
      assert error.partial.tool_calls == 0
      refute_receive {:request, _, _}, 0
      refute_receive :effect, 0
    end
  end

  test "native retries keep the agent schema and Ecto remains final" do
    for mode <- [:sync, :stream_text, :run_stream] do
      definition = %{
        agent([~s({"count":-1}), ~s({"count":12})], %Select{change: & &1})
        | output_retries: 1
      }

      assert {:ok, result} = run(definition, mode)
      assert result.output == %Output{count: 12}
      assert result.request_count == 2
      assert result.tool_calls == 0

      assert_receive {:request, first, _}
      assert_receive {:request, second, _}
      assert first.output_object == second.output_object
      assert first.output_tools == [] and second.output_tools == []
      refute_receive :effect, 0
    end
  end

  test "a later-step output change preserves confirmed effect but admits no further request" do
    for mode <- [:sync, :stream_text, :run_stream] do
      cap = select_schema(fn -> invalid_schema() end, 2)

      replies = [
        [%Part.ToolCall{tool_name: "effect", args: %{}, tool_call_id: "effect-1"}],
        "{}",
        "{}"
      ]

      assert {:error, error} = run(agent(replies, cap), mode)

      assert {:capability_failed, Select, :before_model_request, {:read_only, :output}} =
               error.reason

      assert error.partial.request_count == 1
      assert error.partial.tool_calls == 1
      assert_receive {:request, _, _}
      assert_receive :effect
      refute_receive {:request, _, _}, 0
      refute_receive :effect, 0
    end
  end
end
