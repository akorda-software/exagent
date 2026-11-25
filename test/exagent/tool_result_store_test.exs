defmodule ExAgent.ToolResultStoreTest do
  use ExUnit.Case, async: true

  alias ExAgent.Message.Part
  alias ExAgent.Tool
  alias ExAgent.Tool.{OutputLimit, ResultStore}
  alias ExAgent.Tool.ResultStore.ETS

  test "Postgres validates host options and cleanup limits before SQL" do
    alias ExAgent.Tool.ResultStore.Postgres

    for opts <- [
          [],
          [scope: ""],
          [scope: "a", extra: 1],
          [scope: "a", scope: "b"],
          [scope: "a", max_entries: 0],
          [scope: "a", max_bytes: -1],
          [scope: "a", ttl_ms: 4_294_967_296]
        ] do
      assert_raise ArgumentError, fn -> Postgres.new(ExAgent.TestRepo, opts) end
    end

    assert_raise ArgumentError, fn -> Postgres.new(Map, scope: "a") end
    assert_raise ArgumentError, fn -> Postgres.cleanup_expired(ExAgent.TestRepo, 1001) end
    handle = Postgres.new(ExAgent.TestRepo, scope: "a")
    assert_raise ArgumentError, fn -> Postgres.delete_run(handle, "r", 0) end
  end

  test "stream offers readers with offload and returns a bounded structured-result preview" do
    store = start_supervised!(ETS)
    value = %{"text" => String.duplicate("ñ", 1000)}
    log = Tool.new(name: "log", call: fn _, _ -> value end)
    owner = self()

    offered = fn _, params ->
      send(owner, {:names, Enum.map(params.function_tools, & &1.name)})
      {:tool_calls, [%Part.ToolCall{tool_name: "log", tool_call_id: "log", args: %{}}]}
    end

    model = %ExAgent.Models.Test{script: [offered, "done"]}

    plain =
      ExAgent.new(model: model, tools: [log], capabilities: [OutputLimit.new(max_bytes: 256)])

    assert {:ok, _} = ExAgent.run(plain, "go")
    assert_received {:names, ["log"]}
    cap = OutputLimit.new(max_bytes: 256, offload: {ETS, store})

    read = fn messages, _ ->
      %Part.ToolReturn{content: preview} = List.last(ExAgent.Message.parts(messages))
      args = %{"ref" => OutputLimit.reference(preview), "limit" => 8}
      {:tool_calls, [%Part.ToolCall{tool_name: "read_result", tool_call_id: "page", args: args}]}
    end

    model = %{model | script: [offered, read, "done"]}
    agent = ExAgent.new(model: model, tools: [log], capabilities: [cap])
    assert {:result, result} = ExAgent.run_stream(agent, "go") |> Enum.to_list() |> List.last()
    assert_received {:names, ["log", "read_result", "grep_result"]}

    [%Part.ToolReturn{content: preview}, %Part.ToolReturn{status: :succeeded, content: page}] =
      for %Part.ToolReturn{} = part <- ExAgent.Message.parts(result.messages), do: part

    assert page == %{"text" => ~s({"text":), "next_offset" => 8}
    assert byte_size(preview) <= 256 and String.valid?(preview)
    bytes = byte_size(Jason.encode!(value))
    assert preview =~ "#{bytes} bytes]"
    ref = OutputLimit.reference(preview)
    assert {:ok, full} = ETS.fetch(store, result.run_id, ref)
    assert Jason.decode!(full) == value
    assert {:error, :expired} = ETS.fetch(store, "other", ref)
  end

  test "a preview of a compact integer list fits its slot in every progress notification" do
    cache = start_supervised!(ETS)
    value = List.duplicate(100, 3000)
    source = Tool.new(name: "rows", call: fn _, _ -> value end)
    call = %Part.ToolCall{tool_name: "rows", tool_call_id: "r", args: %{}}
    cap = OutputLimit.new(max_bytes: 9000, offload: {ETS, cache})

    agent =
      ExAgent.new(
        model: %ExAgent.Models.Test{script: [{:tool_calls, [call]}, "done"]},
        tools: [source],
        capabilities: [cap]
      )

    owner = self()

    progress = fn result ->
      for %Part.ToolReturn{status: :succeeded} = part <- ExAgent.Message.parts(result.messages) do
        send(owner, {:preview_fits, ExAgent.Retention.bytes(part) <= 8192})
      end
    end

    assert {:ok, result} =
             ExAgent.run(agent, "go", max_payload_bytes: 8192, on_progress: progress)

    [part] = for %Part.ToolReturn{} = p <- ExAgent.Message.parts(result.messages), do: p
    assert is_binary(OutputLimit.reference(part.content))
    assert_received {:preview_fits, true}
    refute_received {:preview_fits, false}
  end

  test "read ranges and bounded literal grep use resumable byte offsets" do
    store = start_supervised!(ETS)
    text = "abc😀" <> String.duplicate("x", 65_534 - 7) <> "[a]*" <> String.duplicate("[a]*", 100)
    {:ok, ref} = ResultStore.write({ETS, store}, "run", text)
    [read, grep] = OutputLimit.tools(OutputLimit.new(offload: {ETS, store}))
    ctx = %ExAgent.RunContext{run_id: "run"}
    assert %{"text" => "abc", "next_offset" => 3} = read.call.(ctx, %{ref: ref, limit: 4})

    assert %{"text" => "😀", "next_offset" => 7} =
             read.call.(ctx, %{ref: ref, limit: 4, offset: 3})

    assert {:tool_error, _} = read.call.(ctx, %{ref: ref, offset: 4})
    assert {:tool_error, _} = read.call.(ctx, %{ref: ref, offset: byte_size(text) + 1})

    assert %{"text" => "", "next_offset" => nil} =
             read.call.(ctx, %{ref: ref, offset: byte_size(text)})

    assert {:error, _} = Tool.validate_args(read, %{ref: ref, limit: 4097})
    assert {:error, _} = Tool.validate_args(grep, %{ref: ref, pattern: "x", limit: 65})
    assert {:tool_error, _} = grep.call.(ctx, %{ref: ref, pattern: String.duplicate("😀", 65)})

    assert %{"offsets" => [65_534], "next_offset" => 65_538} =
             grep.call.(ctx, %{ref: ref, pattern: "[a]*"})

    assert %{"offsets" => [65_538, 65_542], "next_offset" => 65_546} =
             grep.call.(ctx, %{ref: ref, pattern: "[a]*", offset: 65_538, limit: 2})

    assert %{"offsets" => [], "next_offset" => 65_536} =
             grep.call.(ctx, %{ref: ref, pattern: "absent"})

    assert {:tool_error, expired} = read.call.(%{ctx | run_id: "other"}, %{ref: ref})

    assert {:tool_error, ^expired} =
             grep.call.(ctx, %{ref: String.duplicate("0", 32), pattern: "x"})
  end

  test "restricted regex finds literal alternatives and rejects unbounded operators" do
    store = start_supervised!(ETS)
    {:ok, ref} = ResultStore.write({ETS, store}, "run", "INFO WARN ERROR tail")
    [_, grep] = OutputLimit.tools(OutputLimit.new(offload: {ETS, store}))
    ctx = %ExAgent.RunContext{run_id: "run"}
    args = %{ref: ref, mode: "regex", pattern: "WAR|WARN|ERROR"}
    assert %{"offsets" => [5], "next_offset" => 9} = grep.call.(ctx, Map.put(args, :limit, 1))
    assert %{"offsets" => [5, 10], "next_offset" => nil} = grep.call.(ctx, args)

    for pattern <- ["a.*", "ERROR|", "(a+)+", Enum.join(1..17, "|")] do
      assert {:tool_error, _} = grep.call.(ctx, %{args | pattern: pattern})
    end
  end

  test "entry and byte budgets evict oldest writes globally; oversized writes preserve entries" do
    store = start_supervised!({ETS, max_entries: 2, max_bytes: 6})
    put = fn scope, ref, value -> ETS.put(store, scope, ref, value) end
    assert :ok = put.("a", "1", "aa")
    assert :ok = put.("b", "2", "bb")
    assert {:ok, "aa"} = ETS.fetch(store, "a", "1")
    assert :ok = put.("a", "3", "cc")
    assert {:error, :expired} = ETS.fetch(store, "a", "1")
    assert {:error, :too_large} = put.("a", "4", "1234567")
    assert {:ok, "bb"} = ETS.fetch(store, "b", "2")
    assert :ok = put.("b", "5", "12345")
    assert {:error, :expired} = ETS.fetch(store, "a", "3")
    assert {:ok, "12345"} = ETS.fetch(store, "b", "5")
  end

  test "TTL removes content from the private table even without new writes or reads" do
    store = start_supervised!({ETS, ttl_ms: 20})
    {:ok, ref} = ResultStore.write({ETS, store}, "run", "private")
    table = :sys.get_state(store).table
    assert :ets.info(table, :protection) == :private
    deadline = System.monotonic_time(:millisecond) + 1500
    wait_for_cleanup(table, deadline)
    assert :ets.info(table, :size) == 0
    assert {:error, :expired} = ETS.fetch(store, "run", ref)
  end

  defp wait_for_cleanup(table, deadline) do
    if :ets.info(table, :size) > 0 and System.monotonic_time(:millisecond) < deadline do
      Process.sleep(10)
      wait_for_cleanup(table, deadline)
    end
  end

  test "offload cannot rescue a return that exceeds its retention reservation" do
    cache = start_supervised!(ETS)
    tool = Tool.new(name: "large", call: fn _, _ -> String.duplicate("x", 20_000) end)
    call = %Part.ToolCall{tool_name: "large", tool_call_id: "c", args: %{}}

    agent =
      ExAgent.new(
        model: %ExAgent.Models.Test{script: [{:tool_calls, [call]}]},
        tools: [tool],
        capabilities: [OutputLimit.new(max_bytes: 256, offload: {ETS, cache})]
      )

    assert {:error,
            %ExAgent.RunError{reason: {:retention_limit_exceeded, %{boundary: :tool_return}}}} =
             ExAgent.run(agent, "go", max_payload_bytes: 8192)

    assert :ets.info(:sys.get_state(cache).table, :size) == 0
  end

  test "failed writes yield bounded previews without a reference and options fail early" do
    store = start_supervised!({ETS, max_bytes: 32})
    limit = OutputLimit.new(max_bytes: 256, offload: {ETS, store})
    call = %Part.ToolCall{tool_name: "log", tool_call_id: "1"}

    part = %Part.ToolReturn{
      tool_name: "log",
      tool_call_id: "1",
      status: :tool_error,
      content: String.duplicate("z", 1000)
    }

    assert {:ok, %{status: :tool_error, content: preview}} =
             OutputLimit.after_tool_call(limit, part, call, %ExAgent.RunContext{run_id: "run"})

    assert preview =~ "Full result unavailable"
    refute OutputLimit.reference(preview)
    assert_raise ArgumentError, fn -> OutputLimit.new(offload: {Map, []}) end

    assert_raise ArgumentError, fn ->
      OutputLimit.new(offload: {ETS, store}, on_truncate: &inspect/1)
    end

    assert_raise ArgumentError, fn -> ETS.start_link(max_entries: 0) end
  end
end
