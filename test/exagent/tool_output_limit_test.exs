defmodule ExAgent.ToolOutputLimitTest do
  use ExUnit.Case, async: true

  alias ExAgent.Message.{Part, Request}
  alias ExAgent.Tool
  alias ExAgent.Tool.OutputLimit

  defp tool(name, result) do
    Tool.new(
      name: name,
      parameters_json_schema: %{type: "object"},
      takes_ctx: false,
      call: fn _ -> result end
    )
  end

  defp run(tools, calls, limit) do
    script = [
      {:tool_calls, Enum.map(calls, &%Part.ToolCall{tool_name: &1, tool_call_id: &1, args: %{}})},
      "done"
    ]

    agent =
      ExAgent.new(
        model: %ExAgent.Models.Test{script: script},
        tools: tools,
        capabilities: [limit]
      )

    assert {:ok, %{output: "done", messages: messages}} = ExAgent.run(agent, "go")
    assert is_binary(ExAgent.Message.to_json(messages))

    for %Request{parts: parts} <- messages,
        %Part.ToolReturn{} = p <- parts,
        into: %{},
        do: {p.tool_name, p}
  end

  test "large text keeps its beginning and end with a notice, within max_bytes" do
    big = "BEGIN " <> String.duplicate("x", 5_000) <> " END"

    returns =
      run(
        [tool("log", big), tool("small", "ok")],
        ["log", "small"],
        OutputLimit.new(max_bytes: 1_000)
      )

    content = returns["log"].content
    assert returns["log"].status == :succeeded
    assert byte_size(content) <= 1_000
    assert String.starts_with?(content, "BEGIN ")
    assert String.ends_with?(content, " END")

    assert content =~
             ~r/\[\.\.\. \d+ of #{byte_size(big)} bytes omitted from this tool result\. \.\.\.\]/

    assert returns["small"].content == "ok"
  end

  test "multibyte text is cut on character boundaries" do
    big = String.duplicate("ñ€😀", 2_000)

    for keep <- [:head_tail, :head, :tail], max <- [256, 301, 777] do
      out = OutputLimit.shorten(big, OutputLimit.new(max_bytes: max, keep: keep))
      assert String.valid?(out) and byte_size(out) <= max, inspect({keep, max})
    end
  end

  test "only oversized valid text invokes on_truncate at the byte boundary" do
    owner = self()

    limit =
      OutputLimit.new(
        max_bytes: 256,
        on_truncate: fn info ->
          send(owner, {:truncated, info.bytes})
          nil
        end
      )

    exact = String.duplicate("😀", 64)
    returns = run([tool("fits", exact), tool("over", exact <> "a")], ["fits", "over"], limit)
    assert returns["fits"].content == exact
    preview = returns["over"].content
    assert String.valid?(preview) and byte_size(preview) <= 256
    assert preview =~ "of 257 bytes omitted"
    assert_received {:truncated, 257}

    invalid = %Part.ToolReturn{
      tool_name: "over",
      tool_call_id: "over",
      status: :succeeded,
      content: exact <> <<255>>
    }

    call = %Part.ToolCall{tool_name: "over", tool_call_id: "over"}
    assert {:ok, ^invalid} = OutputLimit.after_tool_execute(limit, nil, call, {:ok, invalid})
    refute_received {:truncated, _}
  end

  test "structured results are limited as their JSON encoding" do
    rows = for i <- 1..500, do: %{"id" => i, "name" => "row #{i}"}
    returns = run([tool("query", rows)], ["query"], OutputLimit.new(max_bytes: 600, keep: :head))

    content = returns["query"].content
    assert is_binary(content) and byte_size(content) <= 600
    assert String.starts_with?(content, ~s([{"id":1,))
  end

  test "structured results at the byte limit stay intact and one extra byte triggers the hook" do
    owner = self()
    text = String.duplicate("€\"\n", 64)
    fits = %{"text" => text}
    over = %{"text" => text <> "x"}
    max = byte_size(Jason.encode!(fits))
    bytes = max + 1

    limit =
      OutputLimit.new(
        max_bytes: max,
        on_truncate: fn info ->
          send(owner, {:truncated, info.content, info.bytes})
          nil
        end
      )

    returns = run([tool("fits", fits), tool("over", over)], ["fits", "over"], limit)
    assert returns["fits"].content === fits
    assert returns["over"].content == OutputLimit.shorten(Jason.encode!(over), limit, nil)
    assert_received {:truncated, ^over, ^bytes}
    refute_received {:truncated, _, _}
  end

  test "the size check and preview use one invocation of a JSON encoder" do
    fragment =
      Jason.Fragment.new(fn _ ->
        send(self(), :encoded)
        [?", String.duplicate("x", 255), ?"]
      end)

    call = %Part.ToolCall{tool_name: "query", tool_call_id: "r"}
    part = %Part.ToolReturn{tool_name: "query", tool_call_id: "r", content: fragment}

    for max <- [256, 257] do
      limit = OutputLimit.new(max_bytes: max)
      assert {:ok, updated} = OutputLimit.after_tool_execute(limit, nil, call, {:ok, part})
      if max == 257, do: assert(updated === part), else: assert(is_binary(updated.content))
      assert_received :encoded
      refute_received :encoded
    end
  end

  test "on_truncate receives the full result and its hint reaches the model" do
    owner = self()
    big = String.duplicate("line\n", 1_000)

    limit =
      OutputLimit.new(
        max_bytes: 512,
        on_truncate: fn info ->
          send(owner, {:full, info})
          "Full output stored as out-1; call read_output to page through it."
        end
      )

    returns = run([tool("cmd", big)], ["cmd"], limit)
    assert_receive {:full, %{tool_name: "cmd", tool_call_id: "cmd", content: ^big, bytes: 5_000}}
    assert returns["cmd"].content =~ "Full output stored as out-1"
    assert byte_size(returns["cmd"].content) <= 512
  end

  test "a recovery hint is included whole or the preview keeps its original byte budget" do
    source = tool("read", "BEGIN " <> String.duplicate("ñ€😀", 200) <> " END")

    preview = fn hint ->
      limit = OutputLimit.new(max_bytes: 256, on_truncate: fn _ -> hint end)
      run([source], ["read"], limit)["read"].content
    end

    plain = preview.(nil)
    assert String.starts_with?(plain, "BEGIN ") and String.ends_with?(plain, " END")
    long_id = "Fetch the exact ID " <> String.duplicate("abc123", 100)
    assert preview.(long_id) == plain

    # At exact fit, the notice occupies every byte and the full value is omitted.
    full_notice = "\n\n[... 1810 of 1810 bytes omitted from this tool result. "
    suffix = " ...]\n\n"
    room = 256 - byte_size(full_notice <> suffix)
    exact = String.duplicate("a", room - byte_size("é")) <> "é"
    assert preview.(exact) == full_notice <> exact <> suffix
    assert preview.(exact <> "x") == plain
    assert preview.(String.duplicate("a", room - 1) <> "é") == plain
  end

  test "invalid UTF-8 in a recovery hint leaves the same preview as nil" do
    source = tool("read", "BEGIN " <> String.duplicate("x", 1_000) <> " END")

    [without_hint, invalid_hint] =
      for hint <- [nil, <<"Read receipt A", 255, "B">>] do
        limit = OutputLimit.new(max_bytes: 256, on_truncate: fn _ -> hint end)
        run([source], ["read"], limit)["read"].content
      end

    assert invalid_hint == without_hint
    assert String.starts_with?(invalid_hint, "BEGIN ")
    assert String.ends_with?(invalid_hint, " END")
    assert invalid_hint =~ "bytes omitted"
    refute invalid_hint =~ "Read receipt A"
  end

  test "only selected tools and successful results are limited" do
    big = String.duplicate("y", 2_000)
    limit = OutputLimit.new(max_bytes: 300, tools: ["limited"])
    returns = run([tool("limited", big), tool("free", big)], ["limited", "free"], limit)

    assert byte_size(returns["limited"].content) <= 300
    assert returns["free"].content == big

    failed = %Part.ToolReturn{tool_name: "x", tool_call_id: "x", status: :failed, content: big}

    assert {:ok, ^failed} =
             OutputLimit.after_tool_execute(
               OutputLimit.new(max_bytes: 300),
               %{},
               failed,
               {:ok, failed}
             )

    assert {:error, :e} =
             OutputLimit.after_tool_execute(OutputLimit.new(), %{}, failed, {:error, :e})
  end

  test "invalid options are rejected" do
    for opts <- [[max_bytes: 10], [keep: :middle], [tools: [:atom]], [on_truncate: fn -> nil end]] do
      assert_raise ArgumentError, fn -> OutputLimit.new(opts) end
    end
  end

  test "empty and malformed name filters have consistent semantics at construction and use" do
    alias ExAgent.Tool.RepeatGuard

    part = %Part.ToolReturn{
      tool_name: "later",
      tool_call_id: "r",
      content: String.duplicate("x", 512)
    }

    for {filter, bytes} <- [
          {[], 512},
          {{:except, []}, 256},
          {:all, 256},
          {["later", "later", <<255>>], 256}
        ] do
      assert %RepeatGuard{tools: ^filter} = RepeatGuard.new(tools: filter)
      limit = OutputLimit.new(tools: filter, max_bytes: 256)
      assert {:ok, limited} = OutputLimit.after_tool_execute(limit, nil, part, {:ok, part})
      assert byte_size(limited.content) == bytes
    end

    for filter <- [
          ["a" | :tail],
          {:except, :all},
          {:except, ["a" | :tail]},
          {:except, [:atom]},
          {:other, []}
        ] do
      assert_raise ArgumentError, fn -> OutputLimit.new(tools: filter) end
      assert_raise ArgumentError, fn -> RepeatGuard.new(tools: filter) end

      assert_raise ArgumentError, fn ->
        OutputLimit.after_tool_execute(%OutputLimit{tools: filter}, nil, part, {:ok, part})
      end

      assert_raise ArgumentError, fn ->
        RepeatGuard.before_model_request(%RepeatGuard{tools: filter}, %{
          messages: [],
          request_messages: nil
        })
      end
    end
  end

  test "duplicate options are rejected before a later value can override the limit" do
    defaults = [max_bytes: 2048, tools: [], keep: :tail, on_truncate: nil]
    overrides = [max_bytes: 256, tools: ["log"], keep: :head, on_truncate: fn _ -> "saved" end]

    for {key, _} = option <- overrides do
      message = "unknown or duplicate Tool.OutputLimit options: #{inspect([key])}"
      assert_raise ArgumentError, message, fn -> OutputLimit.new([option | defaults]) end
    end

    opts = Keyword.merge(defaults, overrides)
    limit = OutputLimit.new(opts)
    assert limit.max_bytes == 256 and limit.tools == ["log"]
  end

  test "options are a keyword list with known keys" do
    assert_raise ArgumentError,
                 "unknown or duplicate Tool.OutputLimit options: [:max_byte]",
                 fn ->
                   OutputLimit.new(max_byte: 256)
                 end

    for opts <- [%{max_bytes: 256}, Stream.map([max_bytes: 256], & &1)] do
      assert_raise ArgumentError, "Tool.OutputLimit options must be a keyword list", fn ->
        OutputLimit.new(opts)
      end
    end
  end
end
