defmodule ExAgent.RequestPreviewTest do
  use ExUnit.Case, async: true

  alias ExAgent.{Memory, Message, ModelProfile, RunError, Tool}
  alias ExAgent.Message.{Part, Request, Response}
  alias ExAgent.Models.Test, as: TestModel
  alias ExAgent.Tool.Search

  @schema %{
    type: "object",
    properties: %{amount: %{type: "integer", minimum: 0}},
    required: ["amount"]
  }

  defmodule FailOnRequest do
    @behaviour ExAgent.Model
    defstruct []

    @impl true
    def model_name(_), do: "preview only"

    @impl true
    def system(_), do: "test"

    @impl true
    def request(_, _, _, _), do: raise("the model must not be requested during preview")
  end

  defmodule Instruction do
    use ExAgent.Capability
    defstruct [:prefix]

    @impl true
    def instructions(cap, %{deps: %{label: label}}), do: "#{cap.prefix} #{label}"
  end

  defmodule BeforeRequest do
    use ExAgent.Capability

    @impl true
    def before_model_request(_, _, _), do: raise("the hook must not run during preview")
  end

  defmodule MemorySpy do
    def load(owner, scope) do
      send(owner, {:loaded_memory, scope})
      {:ok, 1, %{"/memories/note" => "private note"}}
    end

    def store(_, _, _, _), do: raise("the preview cannot write")
  end

  test "previews skip the model, the request hook and both memory preload modes" do
    for preload <- [true, [mode: :system]] do
      memory =
        Memory.capability({MemorySpy, self()},
          scope: "preview",
          preload: preload,
          read_only: true
        )

      agent =
        ExAgent.new(
          model: %FailOnRequest{},
          instructions: "Static.",
          capabilities: [%Instruction{prefix: "Extract"}, memory, BeforeRequest],
          rate_limiter: :unstarted_preview_rate_limiter
        )

      assert {:ok, preview} = ExAgent.preview_request(agent, "check", deps: %{label: "record"})
      assert preview.instructions == ["Static.", "Extract record"]
      assert preview.skipped_hooks == [Memory.Capability, BeforeRequest]

      assert [%Request{parts: [%Part.System{}, %Part.System{}, %Part.User{content: "check"}]}] =
               preview.messages
    end

    refute_received {:loaded_memory, _}
  end

  test "JSON Schema and compact previews match the real first request with and without history" do
    owner = self()

    model = %TestModel{
      script: [
        fn messages, params ->
          send(owner, {:model_request, messages, params})
          ~s({"amount":7})
        end
      ]
    }

    prior = [
      Message.new_request([
        %Part.System{content: "Prior instructions."},
        %Part.User{content: "before"}
      ]),
      Message.new_response([%Part.Text{content: "previous answer"}], finish_reason: :stop)
    ]

    for format <- [:json_schema, :compact], history <- [[], prior] do
      agent =
        ExAgent.new(
          model: model,
          instructions: ["Definition instructions.", fn ctx -> "Own #{ctx.deps.label}" end],
          capabilities: [%Instruction{prefix: "Capability"}],
          output: @schema,
          output_mode: :prompted,
          output_schema_format: format
        )

      opts = [
        deps: %{label: "fixture"},
        message_history: history,
        model_settings: [temperature: 0.0]
      ]

      assert {:ok, preview} = ExAgent.preview_request(agent, "extract", opts)

      assert {:ok, %{output: %{"amount" => 7}, messages: retained}} =
               ExAgent.run(agent, "extract", opts)

      assert_received {:model_request, captured, %{output_mode: :text, output_object: nil}}
      assert strip_run_metadata(preview.messages) == strip_run_metadata(captured)

      assert [static, "Own fixture", "Capability fixture", instruction] = preview.instructions

      assert static ==
               if(history == [], do: "Definition instructions.", else: "Prior instructions.")

      assert instruction == List.last(system_parts(captured)).content
      assert preview.system_parts == system_parts(captured)
      assert Enum.map(system_parts(retained), & &1.content) == [static]
      assert String.ends_with?(instruction, preview.output.rendered_schema)

      assert preview.output == %{
               mode: :prompted,
               schema_format: format,
               repair: :none,
               json_schema: ExAgent.OutputSchema.json_schema(@schema),
               rendered_schema: preview.output.rendered_schema,
               strict: false,
               wire_schema: nil,
               tools: []
             }

      assert preview.estimator == :bytes_div_4
      assert preview.projection_bytes > 0
      assert preview.estimated_tokens > 0
      assert preview.skipped_hooks == []
    end
  end

  test "preview includes the final-step instruction and describes tool and native output" do
    profile = %ModelProfile{supports_tools: true, supports_json_schema_output: true}

    for mode <- [:tool, :native] do
      agent =
        ExAgent.new(
          model: %TestModel{profile: profile},
          output: @schema,
          output_mode: mode,
          max_steps: 1,
          on_max_steps: :final
        )

      assert {:ok, %{messages: [first, last], output: output}} =
               ExAgent.preview_request(agent, "go")

      assert [%Part.User{content: "go"}] = first.parts
      assert [%Part.User{content: "The step limit" <> _}] = last.parts
      assert output.mode == mode

      case mode do
        :tool ->
          assert [%ExAgent.Tool{name: "final_result"}] = output.tools
          assert output.json_schema == nil
          assert output.rendered_schema == nil

        :native ->
          assert output.tools == []
          assert Jason.decode!(output.rendered_schema) == output.json_schema
      end
    end
  end

  test "preview exposes the function tool definitions visible to the model" do
    owner = self()

    visible =
      Tool.new(name: "list_notices", description: "List notices.", call: fn _, _ -> [] end)

    deferred = %{visible | name: "archive_notice", description: "Archive a notice."}

    model = %TestModel{
      script: [
        fn _, params ->
          send(owner, {:offered, Enum.map(params.function_tools, &Tool.definition/1)})
          ~s({"amount":7})
        end
      ]
    }

    agent =
      ExAgent.new(
        model: model,
        tools: [visible],
        capabilities: [Search.new(mode: :bridge, deferred: [deferred])],
        output: @schema,
        output_mode: :prompted
      )

    assert {:ok, %{tools: tools, output: %{tools: []}}} =
             ExAgent.preview_request(agent, "extract")

    refute_received {:offered, _}
    assert hd(tools) == Tool.definition(visible)
    assert Enum.map(tools, & &1.name) == ~w(list_notices search_tools describe_tool call_tool)

    assert {:ok, %{output: %{"amount" => 7}}} = ExAgent.run(agent, "extract")
    assert_received {:offered, ^tools}
  end

  test "preview rejects malformed options, history, model settings, prompt and agent" do
    agent = ExAgent.new(model: %FailOnRequest{})

    for opts <- [
          %{deps: %{}},
          [unknown: true],
          [deps: 1, deps: 2],
          [message_history: ["wrong"]],
          [message_history: nil],
          [model_settings: [max_tokens: 0]],
          [model_settings: false],
          [fixture: nil]
        ] do
      assert_raise ArgumentError, fn -> ExAgent.preview_request(agent, "go", opts) end
    end

    for prompt <- [:wrong, [], <<255>>, [%{"type" => "image"}]] do
      assert_raise ArgumentError, fn -> ExAgent.preview_request(agent, prompt) end
    end

    for invalid <- [nil, %{}, %{agent | output_repair: :lenient}] do
      assert_raise ArgumentError, fn -> ExAgent.preview_request(invalid, "go") end
    end

    invalid_tool = ExAgent.Tool.new(name: "bad_schema", parameters_json_schema: %{type: "bogus"})

    assert_raise ArgumentError, ~r/invalid preview tool inventory/, fn ->
      ExAgent.preview_request(%{agent | tools: [invalid_tool]}, "go")
    end
  end

  test "instruction failure returns the same reason as running the agent" do
    fatal = fn _ -> raise "cannot construct instruction" end
    agent = ExAgent.new(model: %FailOnRequest{}, instructions: fatal)

    assert {:error,
            {:capability_failed, ExAgent, :instructions, %RuntimeError{} = runtime} = reason} =
             ExAgent.preview_request(agent, "go")

    assert runtime.message == "cannot construct instruction"
    assert {:error, %RunError{reason: ^reason}} = ExAgent.run(agent, "go")

    agent = ExAgent.new(model: %FailOnRequest{}, capabilities: [%Instruction{prefix: "Use"}])

    assert {:error, {:capability_failed, Instruction, :instructions, %FunctionClauseError{}}} =
             ExAgent.preview_request(agent, "go")
  end

  defp system_parts(messages) do
    for %Request{parts: parts} <- messages, %Part.System{} = part <- parts, do: part
  end

  defp strip_run_metadata(messages) do
    Enum.map(messages, fn
      %Request{} = request ->
        parts =
          Enum.map(request.parts, fn
            %Part.User{} = user -> %{user | timestamp: nil}
            part -> part
          end)

        %{request | parts: parts, timestamp: nil, run_id: nil}

      %Response{} = response ->
        response
    end)
  end
end
