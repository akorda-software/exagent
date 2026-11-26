defmodule ExAgent.WorkspaceAndPlanTest do
  use ExUnit.Case, async: true
  alias ExAgent.{Continuation, Memory, Permissions, Plan, Store, Tool, Workspace}
  alias ExAgent.Message.Part
  alias ExAgent.Models.Test, as: TestModel

  defp call(name, id, args), do: %Part.ToolCall{tool_name: name, tool_call_id: id, args: args}
  defp batch(calls), do: {:tool_calls, List.wrap(calls)}
  defp agent(caps, script), do: ExAgent.new(model: %TestModel{script: script}, capabilities: caps)
  defp item(status), do: %{"id" => "p1", "content" => "Verify receipt", "status" => status}
  defp todos(id, items), do: call("write_todos", id, %{"items" => items})
  defp write(id, path, text), do: call("write_file", id, %{"path" => path, "text" => text})

  defp returns(result) do
    for %Part.ToolReturn{} = p <- ExAgent.Message.parts(result.new_messages),
        into: %{},
        do: {p.tool_call_id, {p.status, p.content}}
  end

  defp invoke(cap, name, args, ctx \\ %ExAgent.RunContext{}) do
    tool = Enum.find(Workspace.tools(cap), &(&1.name == name))
    {:ok, _} = Tool.validate_args(tool, args)
    tool.call.(ctx, args)
  end

  defp reminders(messages),
    do:
      for(
        %Part.User{content: "Current run checklist (task data):\n" <> data} <-
          ExAgent.Message.parts(messages),
        do: data
      )

  test "plan replaces, clears and projects the current checklist without adding system or result copies to history" do
    owner = self()
    first = item("pending")
    last = item("completed")

    observe = fn next ->
      fn messages, _ ->
        send(owner, {:reminders, reminders(messages)})
        next
      end
    end

    script = [
      observe.(batch(todos("one", [first]))),
      observe.(batch(todos("two", [last]))),
      observe.("done")
    ]

    a = agent([Plan.capability()], script)
    assert {:result, result} = ExAgent.run_stream(a, "go") |> Enum.at(-1)
    assert result.plan == [last]
    assert_receive {:reminders, []}
    assert_receive {:reminders, [pending]}
    assert pending =~ "pending"
    assert_receive {:reminders, [completed]}
    assert completed =~ "completed"
    assert reminders(result.messages) == []
    assert returns(result)["two"] == {:succeeded, "Plan updated."}
    fresh = agent([Plan.capability()], [observe.("done")])
    assert {:ok, %{plan: []}} = ExAgent.run(fresh, "next", message_history: result.messages)
    assert_receive {:reminders, []}

    assert {:ok, %{plan: []}} =
             ExAgent.run(
               agent([Plan.capability()], [
                 batch(todos("one", [first])),
                 batch(todos("clear", [])),
                 "done"
               ]),
               "clear"
             )
  end

  test "plan rejects invalid statuses, item count, duplicate IDs and encoded byte excess" do
    cap = Plan.capability(max_items: 2, max_bytes: 125)
    [tool] = Plan.tools(cap)
    one = item("pending")
    assert {:error, _} = Tool.validate_args(tool, %{items: [one, one, one]})
    assert {:error, _} = Tool.validate_args(tool, %{items: [item("unknown")]})

    for bad <- [[one, one], [%{one | "content" => String.duplicate("π", 70)}]] do
      a = agent([cap], [batch(todos("one", [one])), batch(todos("bad", bad)), "done"])
      assert {:ok, result} = ExAgent.run(a, "go")
      assert result.plan == [one]
      assert {:tool_error, _} = returns(result)["bad"]
    end

    assert_raise ArgumentError, fn -> Plan.capability(max_bytes: 0) end
  end

  test "the checklist follows the entire signed exchange as user data in either capability order" do
    alias ExAgent.Message.{Request, Response}
    owner = self()

    clear =
      ExAgent.Compaction.capability(ExAgent.Compaction.ClearToolResults,
        threshold_tokens: 0,
        keep_recent: 0
      )

    thought = %Part.Thinking{content: "considering", signature: "signature"}

    for caps <- [[Plan.capability(), clear], [clear, Plan.capability()]] do
      script = [
        fn messages, _ ->
          send(owner, {:first, messages})
          %Response{finish_reason: :tool_calls, parts: [thought, todos("p", [item("pending")])]}
        end,
        fn messages, _ ->
          send(owner, {:second, messages})
          "done"
        end
      ]

      assert {:ok, result} = ExAgent.run(agent(caps, script), "go")
      assert_received {:first, [initial]}

      assert_received {:second,
                       [^initial, response, returns, %Request{parts: [%Part.User{content: note}]}]}

      assert note =~ "Verify receipt"
      assert [^initial, ^response, ^returns, _] = result.messages
      assert [^thought, %Part.ToolCall{}] = response.parts
      assert [%Part.ToolReturn{content: "Plan updated."}] = returns.parts
    end
  end

  test "working plan, scratch and scoped memory own the bytes charged to their quotas" do
    slice = binary_part(:binary.copy("x", 2048), 10, 80)
    assert :binary.referenced_byte_size(slice) == 2048
    scope = "own-bytes-#{System.unique_integer([:positive])}"
    on_exit(fn -> Memory.clear(:ets, scope) end)

    cap =
      Workspace.capability(
        mounts: [{"/m", Workspace.memory(:ets, scope), :read_write}],
        max_file_bytes: 80,
        max_total_bytes: 80
      )

    assert {:ok, _} = invoke(cap, "write_file", %{path: "/m/a", text: slice})
    assert {:ok, %{"/memories/a" => saved}} = Memory.files(:ets, scope)
    assert :binary.referenced_byte_size(saved) == 80
    assert {:ok, %{"a" => scratch}} = Workspace.Tree.put(%{}, "a", :any, slice, cap.limits)
    assert :binary.referenced_byte_size(scratch) == 80
    todo = %{item("pending") | "content" => slice}

    assert {:ok, %{plan: [%{"content" => text}]}} =
             ExAgent.run(agent([Plan.capability()], [batch(todos("t", [todo])), "done"]), "go")

    assert :binary.referenced_byte_size(text) == 80
  end

  defmodule MeasuredReads do
    @behaviour ExAgent.Workspace.Backend
    def entries(_, _, _, _), do: {:ok, [{"one", :file}, {"two", :file}, {"z", :file}]}

    def read(owner, _, path, limits) do
      send(owner, {:read, path, limits.file_bytes})
      {:ok, :binary.copy("x", limits.file_bytes)}
    end

    def put(_, _, _, _, _, _), do: {:error, :read_only}
  end

  test "grep gives each read the remaining budget and stops before the next file" do
    cap =
      Workspace.capability(
        mounts: [{"/m", {MeasuredReads, self()}, :read_only}],
        max_file_bytes: 4,
        max_total_bytes: 6
      )

    assert {:tool_error, "Workspace: scan_limit"} =
             invoke(cap, "grep", %{path: "/m", pattern: "absent"})

    assert_received {:read, "one", 4}
    assert_received {:read, "two", 2}
    refute_received {:read, _, _}
  end

  @tag :tmp_dir
  test "case variants charge quota according to the filesystem's resolved destination", %{
    tmp_dir: tmp
  } do
    {module, cfg} = Workspace.directory(tmp)
    limits = %{file_bytes: 4, total_bytes: 4, entries: 1}
    assert :ok = module.put(cfg, nil, "Note", :any, "full", limits)

    if File.exists?(Path.join(tmp, "NOTE")) do
      assert :ok = module.put(cfg, nil, "NOTE", "full", "next", limits)
      assert File.read!(Path.join(tmp, "Note")) == "next"
    else
      assert {:error, :file_limit} = module.put(cfg, nil, "NOTE", :any, "next", limits)
      assert :ok = module.put(cfg, nil, "Note", "full", "next", limits)
    end

    assert length(File.ls!(tmp)) == 1
  end

  @tag :tmp_dir
  test "hidden descendants consume byte and entry quotas without becoming accessible", %{
    tmp_dir: tmp
  } do
    File.mkdir_p!(Path.join(tmp, ".cache/sub"))
    File.write!(Path.join(tmp, ".cache/sub/prior"), "1234")
    File.ln_s!(tmp, Path.join(tmp, ".cache/link"))
    {module, cfg} = Workspace.directory(tmp)
    limits = %{file_bytes: 4, total_bytes: 4, entries: 5}
    assert {:ok, []} = module.entries(cfg, nil, "", limits)
    assert {:error, :invalid_path} = module.read(cfg, nil, ".cache/sub/prior", limits)
    assert {:error, :file_limit} = module.put(cfg, nil, "new", :any, "x", limits)
    assert {:error, :file_limit} = module.put(cfg, nil, "new", :any, "", %{limits | entries: 4})
    refute File.exists?(Path.join(tmp, "new"))
    assert :ok = module.put(cfg, nil, "new", :any, "", limits)
  end

  test "scratch is exclusive, bounded and isolated per run and mount" do
    cap =
      Workspace.capability(
        mounts: [{"/a", :scratch, :read_write}, {"/b", :scratch, :read_write}],
        max_results: 1,
        max_file_bytes: 12,
        max_total_bytes: 20,
        max_entries: 4
      )

    calls = [
      write("write", "/a/d/test.txt", "λλxyz"),
      write("other", "/a/d/b.txt", "xyz"),
      call("ls", "ls", %{path: "/a"}),
      call("glob", "glob", %{path: "/a", pattern: "*.txt"}),
      call("grep", "grep", %{path: "/a", pattern: "xyz"}),
      call("read_file", "page", %{path: "/a/d/test.txt", offset: 0, limit: 4}),
      call("read_file", "range", %{path: "/a/d/test.txt", offset: 1}),
      call("edit_file", "edit", %{path: "/a/d/test.txt", old: "xyz", new: "ok"}),
      call("read_file", "after", %{path: "/a/d/test.txt"}),
      call("ls", "other_mount", %{path: "/b"}),
      write("long", "/a/file", String.duplicate("a", 13)),
      write("amb", "/a/file", "aaa"),
      call("edit_file", "overlap", %{path: "/a/file", old: "aa", new: "b"}),
      write("too_many", "/a/fifth", "x")
    ]

    assert {:ok, result} = ExAgent.run(agent([cap], [batch(calls), "done"]), "go")
    r = returns(result)
    assert r["ls"] == {:succeeded, %{"paths" => ["/a/d"], "truncated" => false}}
    assert r["glob"] == {:succeeded, %{"paths" => ["/a/d/b.txt"], "truncated" => true}}
    assert r["grep"] == r["glob"]
    assert r["page"] == {:succeeded, %{"text" => "λλ", "next_offset" => 4}}
    assert {:tool_error, _} = r["range"]
    assert {:succeeded, %{"text" => "λλok"}} = r["after"]
    assert {:succeeded, %{"paths" => []}} = r["other_mount"]
    assert {:tool_error, _} = r["overlap"]
    assert {:tool_error, _} = r["too_many"]
    assert elem(r["long"], 0) in [:validation_error, :tool_error]

    assert {:ok, fresh} =
             ExAgent.run(agent([cap], [batch(call("ls", "ls", %{path: "/a"})), "done"]), "go")

    assert {:succeeded, %{"paths" => []}} = returns(fresh)["ls"]
  end

  test "virtual path validation, read-only authority and Memory interoperability" do
    scope = "work-#{System.unique_integer([:positive])}"
    on_exit(fn -> Memory.clear(:ets, scope) end)
    backend = Workspace.memory(:ets, fn _ -> scope end)

    cap =
      Workspace.capability(
        mounts: [{"/notes", backend, :read_write}, {"/ro", backend, :read_only}]
      )

    for path <- [
          "../notes/a",
          "/notes/../a",
          "/notes//a",
          "//etc/passwd",
          "/etc/passwd",
          "/notes/./x",
          "/notes/a\\b"
        ] do
      assert {:tool_error, _} = invoke(cap, "write_file", %{path: path, text: "x"})
    end

    assert {:ok, _} = invoke(cap, "write_file", %{path: "/notes/a", text: "α"})
    assert {:tool_error, _} = invoke(cap, "write_file", %{path: "/ro/a", text: "changed"})
    assert {:ok, %{"/memories/a" => "α"}} = Memory.files(:ets, scope)
    assert {:ok, _} = invoke(cap, "edit_file", %{path: "/notes/a", old: "α", new: "β"})
    {module, handle} = backend

    assert {:error, :conflict} =
             module.put(handle, %ExAgent.RunContext{}, "a", "α", "stale", cap.limits)

    assert {:ok, _} = invoke(cap, "write_file", %{path: "/notes/a", text: "α"})
    assert {:ok, %{"text" => "α"}} = invoke(cap, "read_file", %{path: "/ro/a"})

    assert_raise ArgumentError, fn ->
      Workspace.capability(mounts: [{"/a", :scratch, :read_only}, {"/a", :scratch, :read_write}])
    end

    assert_raise ArgumentError, fn -> Workspace.capability(max_entries: 0) end
  end

  @tag :tmp_dir
  test "directory enforces quotas, conditional edits and single-link regular files",
       %{tmp_dir: tmp} do
    root = Path.join(tmp, "root")
    File.mkdir!(root)
    File.mkdir!(Path.join(root, "sub"))
    File.write!(Path.join(tmp, "private"), "private")
    File.ln_s!(tmp, Path.join(root, "portal"))
    File.ln_s!(Path.join(tmp, "private"), Path.join(root, "alias"))

    cap =
      Workspace.capability(
        mounts: [{"/disk", Workspace.directory(root), :read_write}],
        max_file_bytes: 8,
        max_entries: 6,
        max_total_bytes: 12
      )

    for path <- ["/disk/portal/private", "/disk/alias"] do
      assert {:tool_error, _} = invoke(cap, "read_file", %{path: path})
      assert {:tool_error, _} = invoke(cap, "write_file", %{path: path, text: "oops"})
    end

    assert {:ok, _} = invoke(cap, "write_file", %{path: "/disk/sub/file", text: "aaa"})

    assert {:tool_error, _} =
             invoke(cap, "edit_file", %{path: "/disk/sub/file", old: "aa", new: "x"})

    assert {:ok, :ok} =
             File.open(Path.join(root, "sub/file"), [:read, :binary, :raw], fn previous ->
               assert {:ok, _} =
                        invoke(cap, "edit_file", %{
                          path: "/disk/sub/file",
                          old: "aaa",
                          new: "done"
                        })

               assert {:ok, "aaa"} = :file.read(previous, 8)
               :ok
             end)

    assert File.read!(Path.join(root, "sub/file")) == "done"
    assert Bitwise.band(File.stat!(Path.join(root, "sub/file")).mode, 0o777) == 0o600

    assert {:ok, %{"paths" => ["/disk/sub/file"]}} =
             invoke(cap, "glob", %{path: "/disk", pattern: "*"})

    assert {:ok, %{"paths" => []}} = invoke(cap, "grep", %{path: "/disk", pattern: "private"})
    File.write!(Path.join(root, "large"), "more-than-eight")
    assert {:tool_error, _} = invoke(cap, "read_file", %{path: "/disk/large"})
    assert {:tool_error, _} = invoke(cap, "write_file", %{path: "/disk/new", text: "xxx"})
    for n <- 1..2, do: File.write!(Path.join(root, "extra#{n}"), "")

    assert {:tool_error, "Workspace: scan_limit"} =
             invoke(cap, "glob", %{path: "/disk", pattern: "*"})

    assert File.read!(Path.join(tmp, "private")) == "private"
  end

  @tag :tmp_dir
  test "directory rejects a symlink inserted into an intermediate component", %{tmp_dir: tmp} do
    root = Path.join(tmp, "root")
    nested = Path.join(root, "a/b")
    File.mkdir_p!(nested)
    cap = Workspace.capability(mounts: [{"/d", Workspace.directory(root), :read_write}])
    file = %{path: "/d/a/b/note"}
    assert {:ok, _} = invoke(cap, "write_file", Map.put(file, :text, "original"))

    moved = Path.join(tmp, "moved")
    File.rename!(nested, moved)
    File.mkdir!(Path.join(moved, "sub"))
    File.ln_s!(moved, nested)
    assert {:tool_error, "Workspace: not_directory"} = invoke(cap, "read_file", file)
    assert {:tool_error, "Workspace: not_directory"} = invoke(cap, "ls", %{path: "/d/a/b"})

    assert {:tool_error, "Workspace: not_directory"} =
             invoke(cap, "write_file", Map.put(file, :text, "changed"))

    assert {:ok, %{"paths" => []}} = invoke(cap, "ls", %{path: "/d/a"})
    assert File.read!(Path.join(moved, "note")) == "original"
    assert_raise ArgumentError, fn -> Workspace.directory(Path.join(nested, "sub")) end
  end

  @tag :tmp_dir
  test "directory detects a root swap and only a newly mounted root sees the replacement", %{
    tmp_dir: tmp
  } do
    root = Path.join(tmp, "root")
    File.mkdir!(root)

    mount = fn ->
      Workspace.capability(mounts: [{"/d", Workspace.directory(root), :read_write}])
    end

    cap = mount.()
    file = %{path: "/d/note"}
    assert {:ok, _} = invoke(cap, "write_file", Map.put(file, :text, "original"))
    moved = Path.join(tmp, "old")
    File.rename!(root, moved)
    File.mkdir!(root)
    File.write!(Path.join(root, "note"), "replacement")
    assert {:tool_error, "Workspace: invalid_path"} = invoke(cap, "read_file", file)
    assert {:tool_error, "Workspace: invalid_path"} = invoke(cap, "ls", %{path: "/d"})

    assert {:tool_error, "Workspace: invalid_path"} =
             invoke(cap, "write_file", Map.put(file, :text, "changed"))

    assert {:ok, %{"text" => "replacement"}} = invoke(mount.(), "read_file", file)
    assert File.read!(Path.join(moved, "note")) == "original"
    assert File.ls!(root) == ["note"]
  end

  @tag :tmp_dir
  test "directory writers share an exclusive root lock and reserve quotas while locked", %{
    tmp_dir: tmp
  } do
    {module, cfg} = Workspace.directory(tmp)
    limits = %{entries: 1, file_bytes: 5, total_bytes: 5}
    ctx = %ExAgent.RunContext{}
    lock = Path.join(tmp, ".exagent-write-lock")
    File.mkdir!(lock)
    assert {:error, :conflict} = module.put(cfg, ctx, "a", :any, "a", limits)
    assert File.dir?(lock)
    File.rmdir!(lock)

    results =
      1..8
      |> Task.async_stream(
        fn n ->
          module.put(cfg, ctx, "file#{n}", :any, "hello", limits)
        end,
        max_concurrency: 8
      )
      |> Enum.map(fn {:ok, value} -> value end)

    assert Enum.count(results, &(&1 == :ok)) == 1
    assert Enum.all?(results, &(&1 in [:ok, {:error, :conflict}, {:error, :file_limit}]))
    assert [winner] = File.ls!(tmp)
    assert {:error, :conflict} = module.put(cfg, ctx, winner, "stale", "new", limits)
    assert {:ok, "hello"} = module.read(cfg, ctx, winner, limits)

    for bad <- ["../outside", "/absolute", "a/../escape", ".exagent-write-lock"] do
      assert {:error, :invalid_path} = module.put(cfg, ctx, bad, :any, "x", limits)
    end

    :ok = :file.write_file(tmp <> "/raw-" <> <<255>>, "large")
    assert {:error, :scan_limit} = module.entries(cfg, ctx, "", limits)

    assert {:error, :file_limit} =
             module.put(cfg, ctx, winner, :any, "hello", %{limits | entries: 5})
  end

  @tag :tmp_dir
  test "directory rejects sockets and hard links", %{tmp_dir: tmp} do
    socket_path = Path.join(tmp, "s")
    {:ok, socket} = :socket.open(:local, :stream, :default)

    try do
      :ok = :socket.bind(socket, %{family: :local, path: Path.relative_to_cwd(socket_path)})
      File.write!(Path.join(tmp, "text"), "original")
      File.ln!(Path.join(tmp, "text"), Path.join(tmp, "alias"))
      cap = Workspace.capability(mounts: [{"/d", Workspace.directory(tmp), :read_write}])

      for path <- ["/d/s", "/d/text", "/d/alias"] do
        assert {:tool_error, "Workspace: not_file"} = invoke(cap, "read_file", %{path: path})

        assert {:tool_error, "Workspace: not_file"} =
                 invoke(cap, "write_file", %{path: path, text: "changed"})
      end

      assert {:ok, %{"paths" => []}} = invoke(cap, "ls", %{path: "/d"})
      assert File.read!(Path.join(tmp, "text")) == "original"
    after
      :socket.close(socket)
    end
  end

  test "result references preserve run and enumeration boundaries" do
    store = {Tool.ResultStore.ETS, start_supervised!(Tool.ResultStore.ETS)}
    cap = Workspace.capability(mounts: [{"/results", Workspace.results(store), :read_only}])
    {:ok, ref} = Tool.ResultStore.write(store, "owner", "private result")
    args = %{path: "/results/" <> ref}

    assert {:ok, %{"text" => "private result"}} =
             invoke(cap, "read_file", args, %ExAgent.RunContext{run_id: "owner"})

    assert {:tool_error, _} = invoke(cap, "read_file", args, %ExAgent.RunContext{run_id: "other"})
    assert {:tool_error, _} = invoke(cap, "ls", %{path: "/results"})
  end

  defmodule EditPlan do
    use ExAgent.Capability

    def before_tool_call(_, %{tool_name: "write_todos"} = call, _) do
      {:ok, %{call | args: put_in(call.args, ["items", Access.at(0), "content"], "Reviewed")}}
    end

    def before_tool_call(_, call, _), do: {:ok, call}
  end

  defp config(store, id),
    do: %{
      store: store,
      id: id,
      durability: :ephemeral,
      expires_at: nil,
      lease_ms: 60_000,
      definition: %{"id" => "work", "version" => "1"},
      policy: %{"id" => "policy", "version" => "1"},
      model_ref: %{"id" => "fixture", "version" => "1"},
      model_codec: %{
        dump: fn m -> {:ok, %{"i" => m.index}} end,
        load: fn m, %{"i" => i} -> {:ok, %{m | index: i}} end
      }
    }

  test "approval pauses before a durable write and resume restores the confirmed effective plan" do
    start_supervised!({Store.ETS, name: __MODULE__})
    store = Store.scoped({Store.ETS, __MODULE__}, "workspace")
    scope = "durable-work"
    on_exit(fn -> Memory.clear(:ets, scope) end)

    workspace =
      Workspace.capability(mounts: [{"/notes", Workspace.memory(:ets, scope), :read_write}])

    owner = self()

    script = [
      batch(todos("p", [item("in_progress")])),
      batch(write("w", "/notes/file", "approved")),
      fn messages, _ ->
        send(owner, {:restored, reminders(messages)})
        "done"
      end
    ]

    a = agent([Plan.capability(), EditPlan, workspace], script)

    opts = [
      continuation: config(store, "durable"),
      permissions: Permissions.new!(rules: [{"write_file", :ask}])
    ]

    assert {:ok, %{status: :paused, plan: [%{"content" => "Reviewed"}], continuation: ref}} =
             ExAgent.run(a, "go", opts)

    assert {:ok, files} = Memory.files(:ets, scope)
    assert files == %{}
    assert {:ok, [request]} = Continuation.pending(store, "durable")

    assert {:ok, approved} =
             Continuation.decide(store, request, :approve,
               actor: :owner,
               authorize: fn _, _, _ -> {:ok, "owner"} end
             )

    assert {:result, result} =
             ExAgent.resume_stream(a, %{ref | revision: approved.revision}, opts) |> Enum.at(-1)

    assert result.plan == [%{item("in_progress") | "content" => "Reviewed"}]
    assert_received {:restored, [reminder]}
    assert reminder =~ "Reviewed"
    assert reminders(result.messages) == []
    assert {:ok, %{"/memories/file" => "approved"}} = Memory.files(:ets, scope)
  end

  defmodule LostAck do
    @behaviour ExAgent.Memory
    def load(_, _), do: {:ok, 0, %{}}

    def store(owner, _, _, _) do
      send(owner, :committed)
      {:error, :ack_lost}
    end
  end

  test "scratch files are reconstructed from confirmed writes and unique edits after a pause" do
    start_supervised!({Store.ETS, name: __MODULE__})
    store = Store.scoped({Store.ETS, __MODULE__}, "scratch")

    script = [
      batch([
        write("w", "/scratch/tmp", "first"),
        call("edit_file", "e", %{path: "/scratch/tmp", old: "first", new: "second"})
      ]),
      batch(call("read_file", "r", %{path: "/scratch/tmp"})),
      "done"
    ]

    a = agent([Workspace.capability()], script)

    opts = [
      continuation: config(store, "scratch"),
      permissions: Permissions.new!(rules: [{"read_file", :ask}])
    ]

    assert {:ok, %{status: :paused, continuation: ref}} = ExAgent.run(a, "go", opts)
    assert {:ok, [request]} = Continuation.pending(store, "scratch")

    assert {:ok, approved} =
             Continuation.decide(store, request, :approve,
               actor: :trusted,
               authorize: fn _, _, _ -> {:ok, "owner"} end
             )

    assert {:ok, result} = ExAgent.resume(a, %{ref | revision: approved.revision}, opts)
    assert {:succeeded, %{"text" => "second"}} = returns(result)["r"]
  end

  test "composition admits workspace calls alongside a plan" do
    alias ExAgent.Coordination.Composition
    start_supervised!({Store.ETS, name: __MODULE__})
    store = Store.scoped({Store.ETS, __MODULE__}, "composition")
    base = config(store, "work")

    builder = fn caps ->
      script = [
        batch(write("write", "/scratch/file", "x")),
        batch(call("read_file", "read", %{path: "/scratch/file"})),
        "done"
      ]

      step = %{
        id: "step",
        agent: agent(caps, script),
        definition: base.definition,
        policy: base.policy,
        model_ref: base.model_ref,
        model_codec: base.model_codec,
        output_ref: %{id: "text", version: "1"}
      }

      Composition.new(id: "work", version: "1", steps: [step])
    end

    cfg = Map.drop(base, [:definition, :model_ref, :model_codec])

    assert {:ok, %{status: :succeeded, steps: [step]}} =
             Composition.run(builder.([Plan.capability(), Workspace.capability()]), "go",
               continuation: cfg
             )

    assert Enum.any?(
             ExAgent.Message.parts(step.messages),
             &match?(%Part.ToolReturn{tool_call_id: "read", content: %{"text" => "x"}}, &1)
           )
  end

  defp workflow(engine, base, caps, script) do
    step = %{
      id: "leaf",
      agent: agent(caps, script),
      definition: base.definition,
      policy: base.policy,
      model_ref: base.model_ref,
      model_codec: base.model_codec,
      output_ref: %{id: "text", version: "1"}
    }

    kind = if engine == ExAgent.Coordination.Flow, do: :parallel, else: :sequence
    engine.new(id: "work", version: "1", kind: kind, steps: [step])
  end

  defmodule PrepareChecklist do
    use ExAgent.Capability
    defstruct [:owner]

    @impl true
    def before_tool_call(cap, %{tool_call_id: id} = call, _) do
      send(cap.owner, {:prepared, id})

      if id == "veto",
        do: {:skip, {:deny, "Keep the existing checklist"}},
        else:
          {:ok,
           update_in(call.args["items"], fn items ->
             Enum.map(items, &Map.update!(&1, "content", fn s -> String.trim(s) end))
           end)}
    end
  end

  for engine <- [ExAgent.Coordination.Composition, ExAgent.Coordination.Flow] do
    @tag engine: engine
    test "#{inspect(engine)} dispatches only the checklist accepted by its preparation hook", %{
      engine: engine
    } do
      start_supervised!({Store.ETS, name: __MODULE__})
      store = Store.scoped({Store.ETS, __MODULE__}, "prepared")
      base = config(store, "run")
      plan = Plan.capability()
      owner = self()
      clean = item("pending")
      padded = %{clean | "content" => "  Verify receipt  "}

      script = [
        batch(todos("veto", [padded])),
        fn messages, _ ->
          send(owner, {:after_veto, reminders(messages)})
          batch(todos("allowed", [padded]))
        end,
        fn messages, _ ->
          send(owner, {:after_approval, reminders(messages)})
          "done"
        end
      ]

      definition = workflow(engine, base, [plan, %PrepareChecklist{owner: owner}], script)

      opts = [
        continuation: Map.drop(base, [:definition, :model_ref, :model_codec]),
        step_options: %{"leaf" => [permissions: Permissions.new!(rules: [{"write_todos", :ask}])]}
      ]

      assert {:ok, %{status: :paused}} = engine.run(definition, "go", opts)
      assert_received {:after_veto, []}
      assert {:ok, [request]} = Continuation.pending(store, "run")
      assert request.decisions == [:approve, :deny]
      assert request.args == %{"items" => [clean]}
      [tool] = Plan.tools(plan)
      host = [actor: :owner, authorize: fn _, _, _ -> {:ok, "owner"} end, tool: tool]

      assert {:error, :unsupported_decision} =
               Continuation.decide(store, request, {:approve, args: %{"items" => [padded]}}, host)

      assert {:ok, receipt} = Continuation.decide(store, request, :approve, host)
      assert {:ok, %{status: :succeeded}} = engine.resume(definition, receipt.continuation, opts)
      assert_received {:after_approval, [reminder]}
      assert Jason.decode!(reminder) == [clean]
      assert_received {:prepared, "veto"}
      assert_received {:prepared, "allowed"}
      refute_received {:prepared, _}
    end

    @tag engine: engine
    test "#{inspect(engine)} preserves the input guard's approved arguments", %{engine: engine} do
      start_supervised!({Store.ETS, name: __MODULE__})
      store = Store.scoped({Store.ETS, __MODULE__}, "guarded")
      base = config(store, "run")
      plan = Plan.capability()
      owner = self()

      guard =
        ExAgent.Guardrail.tool_input("plan_check", fn call ->
          send(owner, {:checked, call.args})
          :ok
        end)

      script = [batch(todos("p", [item("pending")])), "done"]
      definition = workflow(engine, base, [plan, guard], script)

      opts = [
        continuation: Map.drop(base, [:definition, :model_ref, :model_codec]),
        step_options: %{"leaf" => [permissions: Permissions.new!(rules: [{"write_todos", :ask}])]}
      ]

      assert {:ok, %{status: :paused}} = engine.run(definition, "go", opts)
      assert {:ok, [request]} = Continuation.pending(store, "run")
      assert request.decisions == [:approve, :deny]
      [tool] = Plan.tools(plan)
      host = [actor: :owner, authorize: fn _, _, _ -> {:ok, "owner"} end, tool: tool]

      assert {:error, :unsupported_decision} =
               Continuation.decide(store, request, {:approve, args: %{"items" => []}}, host)

      assert {:ok, approved} = Continuation.decide(store, request, :approve, host)
      assert {:ok, %{status: :succeeded}} = engine.resume(definition, approved.continuation, opts)
      assert_received {:checked, %{"items" => [%{"status" => "pending"}]}}
      refute_received {:checked, _}
    end

    @tag engine: engine
    test "#{inspect(engine)} never replays an unconfirmed projected request", %{engine: engine} do
      start_supervised!({Store.ETS, name: __MODULE__})
      store = Store.scoped({Store.ETS, __MODULE__}, "uncertain")
      base = config(store, "run")
      owner = self()

      script = [
        batch(todos("p", [item("pending")])),
        fn messages, _ ->
          send(owner, {:dispatched, reminders(messages)})
          raise "model acknowledgement lost"
        end
      ]

      definition = workflow(engine, base, [Plan.capability()], script)

      opts = [
        continuation: Map.drop(%{base | lease_ms: 3_000}, [:definition, :model_ref, :model_codec])
      ]

      assert {:error, %ExAgent.RunError{}} = engine.run(definition, "go", opts)
      assert_received {:dispatched, [_]}
      assert {:ok, record} = Store.load_record(store, :agent, "run")

      receive do
      after
        max(0, record["execution"]["lease_until"] - System.system_time(:millisecond) + 1) -> :ok
      end

      admin = [
        record_id: record["record_id"],
        revision: record["revision"],
        operation_id: "recover",
        actor: :owner,
        authorize: fn _, _, _ -> {:ok, "owner"} end
      ]

      assert {:ok, %{status: :uncertain}} = Continuation.recover(store, "run", admin)

      assert {:ok, %{record: uncertain, retryable_effects: retryable}} =
               Continuation.get(store, "run", diagnostics: true)

      if engine == ExAgent.Coordination.Flow do
        assert [%{effect_id: _}] = retryable
      else
        assert retryable == []
      end

      assert {:error, %ExAgent.RunError{reason: {:continuation_not_ready, :uncertain}}} =
               engine.resume(
                 definition,
                 ExAgent.SequenceApprovalFixture.reference(uncertain),
                 opts
               )

      assert {:ok, ^uncertain} = Store.load_record(store, :agent, "run")
      refute_received {:dispatched, _}
    end

    @tag engine: engine
    test "#{inspect(engine)} binds the approved checklist to each request across two resumes", %{
      engine: engine
    } do
      alias ExAgent.Continuation.Record
      start_supervised!({Store.ETS, name: __MODULE__})
      store = Store.scoped({Store.ETS, __MODULE__}, "plan")
      base = config(store, "review")
      owner = self()
      plan = Plan.capability()
      [tool] = Plan.tools(plan)
      revised = %{item("in_progress") | "content" => "Reviewed"}

      observe = fn step, answer ->
        fn messages, _ ->
          send(owner, {:request, step, messages})
          answer
        end
      end

      script = [
        observe.(1, batch(todos("write", [item("pending")]))),
        observe.(2, batch(todos("write", []))),
        observe.(3, "done")
      ]

      definition = workflow(engine, base, [plan], script)

      opts = [
        continuation: Map.drop(base, [:definition, :model_ref, :model_codec]),
        step_options: %{"leaf" => [permissions: Permissions.new!(rules: [{"write_todos", :ask}])]}
      ]

      review = [
        tool: tool,
        actor: :reviewer,
        authorize: fn :reviewer, _, _ -> {:ok, "reviewer"} end
      ]

      assert {:ok, %{status: :paused}} = engine.run(definition, "go", opts)
      assert_received {:request, 1, initial}
      assert reminders(initial) == []
      assert {:ok, [first]} = Continuation.pending(store, "review")
      assert :edit in first.decisions

      assert {:error, {:invalid_args, _}} =
               Continuation.decide(
                 store,
                 first,
                 {:approve, args: %{"items" => [revised, revised]}},
                 review
               )

      assert {:ok, approved} =
               Continuation.decide(
                 store,
                 first,
                 {:approve, args: %{"items" => [revised]}},
                 review
               )

      assert {:ok, %{status: :paused}} = engine.resume(definition, approved.continuation, opts)
      assert_received {:request, 2, second}
      assert [text] = reminders(second)
      assert Jason.decode!(text) == [revised]
      assert {:ok, [next]} = Continuation.pending(store, "review")
      assert {:ok, cleared} = Continuation.decide(store, next, :approve, review)
      assert {:ok, %{status: :succeeded}} = engine.resume(definition, cleared.continuation, opts)
      assert_received {:request, 3, last}
      assert reminders(last) == ["[]"]
      refute_received {:request, _, _}

      assert {:ok, record} = Store.load_record(store, :agent, "review")
      key = {store.namespace, :agent, "review"}
      assert :ok = Record.validate(record, key)
      effects = record["execution"]["effects"]

      [{_, first_data}, {model_id, second_data}, {_, last_data}] =
        for(
          {id, %{"intent" => %{"kind" => "model", "payload" => p}}} <- effects,
          do: {p["step"], {id, p["request_data"]}}
        )
        |> Enum.sort()
        |> Enum.map(&elem(&1, 1))

      assert first_data["plan_projection"]["source"] == nil
      source = second_data["plan_projection"]["source"]
      assert effects[source]["intent"]["payload"]["args"] == %{"items" => [revised]}
      assert last_data["plan_projection"]["source"] != source
      assert second_data["messages"] == ExAgent.Message.to_json(second)
      path = ["execution", "effects", model_id, "intent", "payload", "request_data"]

      assert {:error, _} =
               Record.validate(
                 put_in(record, path ++ ["plan_projection", "hash"], String.duplicate("0", 64)),
                 key
               )

      assert {:error, _} =
               Record.validate(
                 put_in(
                   record,
                   ["execution", "effects", source, "intent", "payload", "args"],
                   first.args
                 ),
                 key
               )

      [node] = Map.values(record["execution"]["progress"]["runtime"]["children"])
      assert {:ok, canonical} = ExAgent.Message.from_json(node["snapshot"]["message_history"])
      assert reminders(canonical) == []

      assert Enum.any?(
               ExAgent.Message.parts(canonical),
               &match?(%Part.ToolCall{args: %{"items" => [%{"status" => "pending"}]}}, &1)
             )

      # Recompute the fingerprint after changing the evidence: a valid hash
      # alone cannot certify a future write, changed reminder, or reordered input.
      for corrupt <- [
            put_in(
              second_data,
              ["plan_projection", "source"],
              last_data["plan_projection"]["source"]
            ),
            Map.put(second_data, "messages", last_data["messages"]),
            Map.put(second_data, "messages", ExAgent.Message.to_json(Enum.reverse(second)))
          ] do
        {proof, data} = Map.pop!(corrupt, "plan_projection")
        {:ok, hash} = Record.digest([data, Map.delete(proof, "hash")])
        changed = put_in(corrupt, ["plan_projection", "hash"], hash)
        assert {:error, _} = Record.validate(put_in(record, path, changed), key)
      end
    end
  end

  test "a lost write acknowledgement leaves an uncertain effect and refuses blind resume" do
    start_supervised!({Store.ETS, name: __MODULE__})
    store = Store.scoped({Store.ETS, __MODULE__}, "workspace")

    cap =
      Workspace.capability(
        mounts: [{"/v", Workspace.memory({LostAck, self()}, "s"), :read_write}]
      )

    a = agent([cap], [batch(write("w", "/v/file", "data")), "unreachable"])
    opts = [continuation: config(store, "uncertain")]

    assert {:error,
            %{
              reason: {:tool_execution_failed, "write_file", :result_unconfirmed},
              partial: partial
            }} = ExAgent.run(a, "go", opts)

    assert {:unknown, _} = returns(partial)["w"]
    assert_received :committed
    assert {:ok, %{status: :uncertain}} = Continuation.get(store, "uncertain")
    assert {:error, _} = ExAgent.resume(a, partial.continuation, opts)
    refute_received :committed
  end
end
