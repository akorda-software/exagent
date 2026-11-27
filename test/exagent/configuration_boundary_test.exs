defmodule ExAgent.ConfigurationBoundaryTest do
  # One falsifier per public surface: an invalid key or statically knowable
  # value raises ArgumentError before any model, tool, process or store IO.
  use ExUnit.Case, async: true

  alias ExAgent.{Compaction, Coordination, ModelSettings, Options, Permissions, Skill, Tool}
  alias ExAgent.MCP.Client
  alias ExAgent.Models.{ReqLLM, Test}
  alias ExAgent.Observability.OpenTelemetry

  @secret "synthetic-private-value"

  defmodule NotASchema do
  end

  defp watched do
    owner = self()

    %Test{
      script: [
        fn ->
          send(owner, :model_called)
          "done"
        end
      ]
    }
  end

  defp raises(message, fun) do
    error = assert_raise ArgumentError, fun
    assert error.message =~ message
    refute error.message =~ @secret
  end

  test "the option helper accepts only keyword lists and names keys, never values" do
    for opts <- [%{a: @secret}, Stream.map([a: @secret], & &1), [{"a", @secret}]] do
      raises("label options must be a keyword list", fn ->
        Options.validate!(opts, "label", [:a])
      end)
    end

    raises("unknown or duplicate label options: [:b, :a]", fn ->
      Options.validate!([a: @secret, b: @secret, a: @secret], "label", [:a])
    end)

    raises("missing required label options: [:a]", fn ->
      Options.validate!([b: @secret], "label", [:a, :b], [:a])
    end)

    assert Options.validate!([a: 1], "label", [:a, b: 2]) == [a: 1, b: 2]
  end

  test "ExAgent.new/1 rejects statically invalid definitions" do
    for {opts, message} <- [
          {[output_type: :text], "unknown or duplicate ExAgent.new options: [:output_type]"},
          {[output_mode: :native], "option :output_mode: expected :tool for text output"},
          {[output: NotASchema], "option :output: expected :text or an Ecto schema module"},
          {[output: nil], "option :output: expected :text for plain text"},
          {[output: nil, output_mode: :native], "option :output: expected :text for plain text"},
          {[max_payload_bytes: 0], "option :max_payload_bytes: expected an integer from 1"},
          {[usage_limits: %ExAgent.UsageLimits{request_limit: -1}],
           "option :usage_limits: expected a valid :request_limit"},
          {[capabilities: [ExAgent.ConfigurationBoundaryTest.Missing]], "option :capabilities"},
          {[observability: :on], "option :observability"},
          {[model_settings: [temprature: 0.2]],
           "unknown or duplicate model_settings options: [:temprature]"}
        ] do
      raises(message, fn -> ExAgent.new([model: watched()] ++ opts) end)
    end

    refute_received :model_called
  end

  test "ExAgent.run/3 checks run options and revalidates updated definitions before IO" do
    agent = ExAgent.new(model: watched())
    continuation = %{id: "conversation"}

    for {opts, message} <- [
          {[usage_limits: %ExAgent.UsageLimits{request_limit: -1}],
           "invalid run option :usage_limits: expected a valid :request_limit"},
          {[permissions: %{default: :deny}], "invalid run option :permissions"},
          {[deadline: "later"], "invalid run option :deadline"},
          {[max_concurrent_requests: 0], "invalid run option :max_concurrent_requests"},
          {[estimate_cost: fn _, _, _ -> 0 end], "invalid run option :estimate_cost"},
          {[model_settings: [timeout: 0]], "invalid model_settings option :timeout"},
          {[approve: fn _ -> :approve end, continuation: continuation],
           "invalid run option :approve: expected no callback with :continuation"}
        ] do
      raises(message, fn -> ExAgent.run(agent, "go", opts) end)
    end

    raises("invalid ExAgent.new option :max_steps", fn ->
      ExAgent.run(%{agent | max_steps: 0}, "go")
    end)

    refute_received :model_called
  end

  test "direct run and stream intersect the execution cap with the definition" do
    for {definition, execution} <- [{nil, 0}, {0, nil}, {0, 3}, {3, 0}] do
      limits = fn cap -> if cap, do: %ExAgent.UsageLimits{request_limit: cap} end
      agent = ExAgent.new(model: watched(), usage_limits: limits.(definition))
      opts = [usage_limits: limits.(execution)]

      assert {:error, %ExAgent.RunError{reason: {:usage_limit_exceeded, :requests, 0}}} =
               ExAgent.run(agent, "go", opts)

      assert {:error, %ExAgent.RunError{reason: {:usage_limit_exceeded, :requests, 0}}} =
               agent |> ExAgent.run_stream("go", opts) |> Enum.at(-1)
    end

    refute_received :model_called
  end

  test "model constructors validate types and enumerations offline" do
    for {opts, message} <- [
          {[model: "openai:gpt-4o", api_key: {:secret, @secret}], "option :api_key"},
          {[model: "openai:gpt-4o", profile: :tools], "option :profile"},
          {[model: "openai:gpt-4o", reasoning_mode: :none], "option :reasoning_mode"},
          {[model: "openai:gpt-4o", total_timeout: 300_001], "option :total_timeout"},
          {[model: "openai:gpt-4o", tool_profile: :chat_tools_v1],
           "unknown or duplicate Models.ReqLLM options"},
          {[model: "openai:gpt-4o", foreign_history: :keep], "option :foreign_history"},
          {[model: "openai:gpt-4o", key: @secret], "unknown or duplicate Models.ReqLLM options"}
        ] do
      raises(message, fn -> ReqLLM.new(opts) end)
    end

    raises("missing required Models.Fallback options: [:models]", fn ->
      ExAgent.Models.Fallback.new(max_retries: 1)
    end)
  end

  test "tool, skill and context constructors reject invalid keys and values" do
    for {fun, message} <- [
          {fn -> Tool.new(name: "t", timeout: 0) end, "invalid Tool option :timeout"},
          {fn -> Tool.new(name: "t", call: fn _ -> :ok end, scheme: %{}) end,
           "unknown or duplicate Tool options: [:scheme]"},
          {fn -> Skill.new(name: "s") end, "missing required Skill options: [:description]"},
          {fn -> Tool.Search.new(max_results: 3) end,
           "missing required Tool.Search options: [:deferred]"},
          {fn -> Compaction.capability(Compaction.Summary, keep_recent: 2) end,
           "missing required Compaction.Summary options: [:summarize]"},
          {fn ->
             Compaction.capability(Compaction.Summary,
               summarize: fn _, _ -> "s" end,
               keep_recent: -1
             )
           end, "invalid Compaction.Summary option :keep_recent"},
          {fn -> Permissions.new!(default: :approve, rules: [{@secret, :allow}]) end,
           "invalid Permissions option :default"},
          {fn -> OpenTelemetry.new(content: :all) end,
           "invalid Observability.OpenTelemetry option :content"},
          {fn -> ModelSettings.new(max_tokens: 1.5) end,
           "invalid model_settings option :max_tokens"}
        ] do
      raises(message, fun)
    end
  end

  test "delegation tools check child run options at construction" do
    child = ExAgent.new(model: watched())

    raises("unknown or duplicate delegation_tool options: [:usage_limits]", fn ->
      Coordination.delegation_tool(child, name: "child", usage_limits: %ExAgent.UsageLimits{})
    end)

    raises("invalid delegation_tool option :deadline", fn ->
      Coordination.delegation_tool(child, name: "child", deadline: "later")
    end)

    refute_received :model_called
  end

  test "public data constructors reject unknown and repeated keys before consuming values" do
    for {build, base, valid_key, typo} <- [
          {&ExAgent.Message.new_request([], &1), [], :instructions, :instruction},
          {&ExAgent.Message.new_response([], &1), [], :finish_reason, :finish_reasn},
          {&ExAgent.Session.Participant.new/1, [id: "p"], :kind, :knd},
          {&ExAgent.Event.new/1, [type: :run_started, seq: 1], :id, :event_id},
          {&ExAgent.RunContext.new/1, [], :agent_name, :agent_nam},
          {&ExAgent.Server.Snapshot.new/1, [agent_id: "a"], :history, :histroy},
          {&Skill.parse("", &1), [], :path, :paths},
          {&Skill.from_dir("absent", &1), [], :tools, :path},
          {&ExAgent.Skills.from_dir("absent", &1), [], :tools, :tool}
        ] do
      raises(inspect(typo), fn -> build.(base ++ [{typo, @secret}]) end)

      raises(inspect(valid_key), fn ->
        build.(base ++ [{valid_key, @secret}, {valid_key, @secret}])
      end)

      raises("options must be a keyword list", fn -> build.(%{value: @secret}) end)
    end
  end

  test "MCP clients accept only the options of their transport and spawn nothing otherwise" do
    Process.flag(:trap_exit, true)

    for {opts, message} <- [
          {[command: "true", url: "http://127.0.0.1:1/mcp"],
           "unknown or duplicate MCP.Client (stdio) options: [:url]"},
          {[command: "true", protocol_version: "2025-06-18"],
           "unknown or duplicate MCP.Client (stdio) options: [:protocol_version]"},
          {[transport: :streamable_http, url: "http://127.0.0.1:1/mcp", finch: Finch, cd: "/"],
           "unknown or duplicate MCP.Client (streamable_http) options: [:cd]"},
          {[transport: :websocket, command: "true"], "invalid MCP.Client option :transport"}
        ] do
      raises(message, fn -> Client.start_link(opts) end)
    end

    refute_received {:EXIT, _, _}
  end
end
