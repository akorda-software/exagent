defmodule ExAgent.InstallTest do
  use ExUnit.Case, async: true
  import Igniter.Test

  @fixtures Path.expand("../fixtures", __DIR__)
  @skeleton Path.join(@fixtures, "phx_skeleton")

  # Igniter.Test matches globs against absolute paths. Load the virtual files
  # explicitly so projects inside hidden CI work directories behave identically.
  defp compose_task(project, task, args) do
    Enum.reduce(Map.keys(project.assigns.test_files), project, fn path, acc ->
      Igniter.include_existing_file(acc, path)
    end)
    |> Igniter.compose_task(task, args)
  end

  defp skeleton do
    for path <- [
          "mix.exs",
          "config/config.exs",
          "lib/chat_host/application.ex",
          "lib/chat_host/repo.ex",
          "lib/chat_host_web/router.ex",
          "lib/chat_host/accounts/scope.ex"
        ],
        into: %{} do
      {path, File.read!(Path.join(@skeleton, path <> ".source"))}
    end
  end

  for variant <- [:auth, :no_auth] do
    @variant variant
    test "generate #{@variant}, verify contracts and repeat" do
      opts = if @variant == :auth, do: ["Chat"], else: ["Chat", "--no-auth"]
      initial = test_project(app_name: :chat_host, files: skeleton())
      installed = initial |> compose_task("exagent.install", []) |> apply_igniter!()
      installed |> compose_task("exagent.install", []) |> assert_unchanged()
      config = installed.assigns.test_files["config/config.exs"]
      assert config =~ "exagent_doctor:"

      assert config =~
               ~s|store: {ExAgent.Store.Postgres, {ChatHost.Repo, table: "exagent_snapshots"}}|

      assert config =~ "conversations: ChatHost.Agents.Conversations"
      refute installed.assigns.test_files["lib/chat_host/agents.ex"] =~ "Agents.Chat"

      generated = installed |> compose_task("exagent.gen.live", opts) |> apply_igniter!()
      generated |> compose_task("exagent.gen.live", opts) |> assert_unchanged()
      root = Path.join([@fixtures, "gen_live/golden", to_string(@variant)])

      files =
        for {name, text} <- generated.assigns.test_files,
            initial.assigns.test_files[name] != text,
            into: %{} do
          verify_calls!(Code.string_to_quoted!(text))
          path = Regex.replace(~r{(migrations/)\d+_}, name, "\\1")
          {path <> ".source", text}
        end

      show = Map.fetch!(files, "lib/chat_host_web/chat_live/show.ex.source")
      assert show =~ "ChatView.new("
      assert show =~ "Reader.history("
      assert show =~ "Reader.notice(pid, socket.assigns.view, notice)"
      assert show =~ "Reader.cancellation("
      assert show =~ "Server.abort_run("
      assert show =~ "delivery: :demand"
      assert show =~ "Server.ack_events(pid, notice, cursor)"
      assert show =~ "This conversation family has reached its limit of 64 branches."
      refute show =~ "PubSub.subscribe"
      refute show =~ "Server.history("
      refute show =~ "Server.events_since("
      refute show =~ "new_messages:"
      assert map_size(files) >= 12

      agent = Map.fetch!(files, "lib/chat_host/agents/chat.ex.source")
      assert agent =~ ~s|@policy %{"id" => "chat-policy", "version" => "1"}|
      refute agent =~ "review_note_v1"
      refute agent =~ "legacy_generated_binding"

      if System.get_env("EXAGENT_UPDATE_GOLDEN") == "1" do
        for {name, content} <- files do
          dest = Path.join(root, name)
          File.mkdir_p!(Path.dirname(dest))
          File.write!(dest, content)
        end
      end

      expected =
        for path <- Path.wildcard(root <> "/**/*.source"),
            into: %{},
            do: {Path.relative_to(path, root), File.read!(path)}

      assert Map.keys(files) |> Enum.sort() == Enum.sort(Map.keys(expected))
      for {name, text} <- files, do: assert(text == expected[name], name)
    end
  end

  test "generator help and the missing positional error give the supported command" do
    task = Mix.Tasks.Exagent.Gen.Live
    assert Mix.Task.moduledoc(task) =~ "mix exagent.gen.live Chat"

    assert_raise ArgumentError, ~r/Command: `mix exagent.gen.live Chat`/, fn ->
      task.parse_argv([])
    end

    test_project(app_name: :chat_host, files: skeleton())
    |> compose_task("exagent.gen.live", ["Messages"])
    |> assert_has_issue("Expected mix exagent.gen.live Chat")
  end

  test "generating and installing reject repeated ExAgent switches" do
    project = test_project(app_name: :chat_host, files: skeleton())

    assert_raise ArgumentError, ~r/duplicate.*auth/, fn ->
      compose_task(project, "exagent.gen.live", ~w(Chat --auth --no-auth))
    end

    assert_raise ArgumentError, ~r/duplicate.*repo/, fn ->
      compose_task(project, "exagent.install", ~w(--repo First --repo Second))
    end
  end

  test "generation consumes exactly one positional argument alongside Igniter and task switches" do
    task = Mix.Tasks.Exagent.Gen.Live
    assert %{positional: %{Chat: "Chat"}} = task.parse_argv(~w(--yes Chat --model provider:name))

    assert_raise ArgumentError, fn ->
      task.parse_argv(~w(--yes Chat --model provider:name Wrong))
    end
  end

  test "an explicit Repo must exist before the installer writes host files" do
    project = test_project(app_name: :chat_host, files: skeleton())
    rejected = compose_task(project, "exagent.install", ~w(--repo ChatHost.TypoRepo))
    assert_has_issue(rejected, "Unknown Ecto Repo: ChatHost.TypoRepo")
    refute Igniter.exists?(rejected, "lib/chat_host/agents.ex")
    assert %{issues: []} = compose_task(project, "exagent.install", ~w(--repo ChatHost.Repo))
  end

  test "installs and generates when Phoenix names its directories after a different app name" do
    files =
      for {path, source} <- skeleton(), into: %{} do
        {String.replace(path, "chat_host", "support_saas"),
         source
         |> String.replace("chat_host", "support_saas")
         |> String.replace("ChatHost", "SupportSaaS")}
      end

    project = test_project(app_name: :support_saas, files: files)
    installed = project |> compose_task("exagent.install", []) |> apply_igniter!()
    agents = "lib/support_saas/agents.ex"
    assert installed.assigns.test_files[agents] =~ "defmodule SupportSaaS.Agents"
    installed |> compose_task("exagent.install", []) |> assert_unchanged()

    generated =
      installed |> compose_task("exagent.gen.live", ~w(Chat --model test)) |> apply_igniter!()

    assert generated.assigns.test_files["lib/support_saas_web/router.ex"] =~ ~s|live("/chat"|

    chat = generated.assigns.test_files["lib/support_saas/agents/chat.ex"]
    assert chat =~ ~s|@default_model "test"|
    assert chat =~ ~s|Application.get_env(:support_saas, :chat_model, @default_model)|

    for path <- Path.wildcard(Path.join(@fixtures, "gen_live/golden/auth/{lib,test}/**/*.source")) do
      relative = Path.relative_to(path, Path.join(@fixtures, "gen_live/golden/auth"))
      target = relative |> Path.rootname(".source") |> String.replace("chat_host", "support_saas")

      expected =
        path
        |> File.read!()
        |> String.replace("ChatHost", "SupportSaaS")
        |> String.replace("chat_host", "support_saas")
        |> String.replace("anthropic:claude-sonnet-5-5", "test")

      actual = Map.fetch!(generated.assigns.test_files, target)

      assert Macro.to_string(Code.string_to_quoted!(actual)) ==
               Macro.to_string(Code.string_to_quoted!(expected)),
             target
    end

    generated |> compose_task("exagent.gen.live", ~w(Chat --model test)) |> assert_unchanged()

    # Earlier candidates placed newly generated modules in a separate directory tree.
    legacy_files =
      for {path, contents} <- generated.assigns.test_files, into: %{} do
        path =
          if Map.has_key?(files, path),
            do: path,
            else: String.replace(path, "support_saas", "support_saa_s")

        {path, contents}
      end

    test_project(app_name: :support_saas, files: legacy_files)
    |> compose_task("exagent.gen.live", ~w(Chat --model test))
    |> assert_unchanged()
  end

  test "finds the existing Agents and router by module in host-owned paths" do
    agents = "lib/domain/runtime.ex"
    router = "lib/ui/routes.ex"

    files =
      skeleton()
      |> Map.put(agents, """
      defmodule ChatHost.Agents do
        alias ChatHost.Repo, as: ChatRepo
        def repo, do: ChatRepo
        def server_options(_key), do: []
      end
      """)
      |> Map.put(router, skeleton()["lib/chat_host_web/router.ex"])
      |> Map.delete("lib/chat_host_web/router.ex")

    installed =
      test_project(app_name: :chat_host, files: files)
      |> compose_task("exagent.install", [])
      |> apply_igniter!()

    refute Map.has_key?(installed.assigns.test_files, "lib/chat_host/agents.ex")
    assert installed.assigns.test_files[agents] == files[agents]

    generated = installed |> compose_task("exagent.gen.live", ["Chat"]) |> apply_igniter!()
    assert generated.assigns.test_files[router] =~ ~s|live("/chat"|
    assert generated.assigns.test_files[agents] == files[agents]
    assert Map.has_key?(generated.assigns.test_files, "lib/domain/agents/chat.ex")
    assert Map.has_key?(generated.assigns.test_files, "lib/ui/chat_live/show.ex")
    assert Map.has_key?(generated.assigns.test_files, "test/domain/agents/resume_worker_test.exs")
    assert Map.has_key?(generated.assigns.test_files, "test/ui/chat_live_test.exs")
  end

  test "without Repo install is ephemeral and live generation refuses" do
    project =
      test_project(app_name: :chat_host, files: Map.delete(skeleton(), "lib/chat_host/repo.ex"))

    installed = project |> compose_task("exagent.install", [])
    assert Enum.any?(installed.warnings, &String.contains?(&1, "ephemeral"))
    installed = apply_igniter!(installed)
    assert installed.assigns.test_files["config/config.exs"] =~ "store: :ets"

    installed
    |> compose_task("exagent.gen.live", ["Chat"])
    |> assert_has_issue("Chat requires a PostgreSQL Repo")
  end

  test "immutable initial migration and identifier validation" do
    assert ExAgent.Store.Postgres.migration_sql(:up, version: 1) ==
             [
               ~s(CREATE TABLE IF NOT EXISTS "exagent_snapshots" \() <>
                 "key text PRIMARY KEY, data text NOT NULL, updated_at timestamptz NOT NULL DEFAULT now())"
             ]

    assert ExAgent.Store.Postgres.migration_sql(:down, table: "custom", version: 1) == [
             ~s(DROP TABLE IF EXISTS "custom")
           ]

    assert_raise ArgumentError, fn ->
      ExAgent.Store.Postgres.migration_sql(:down, table: "bad.table", version: 1)
    end
  end

  test "the unified migration already includes the legacy --result-store switch" do
    initial = test_project(app_name: :chat_host, files: skeleton())
    installed = initial |> compose_task("exagent.install", []) |> apply_igniter!()

    installed |> compose_task("exagent.install", ["--result-store"]) |> assert_unchanged()

    [migration] =
      for {path, body} <- installed.assigns.test_files,
          String.ends_with?(path, "_migrate_exagent_to_v3.exs"),
          do: body

    verify_calls!(Code.string_to_quoted!(migration))
    assert migration =~ "ExAgent.Migration.up(version: 3"
    assert migration =~ "ExAgent.Migration.down(version: 0"
    installed |> compose_task("exagent.upgrade", []) |> assert_unchanged()
  end

  test "upgrade adds the pinned migration after old SQL migrations without rewriting host files" do
    old_path = "priv/repo/migrations/20261127000001_add_exagent.exs"

    old = """
    defmodule ChatHost.Repo.Migrations.AddExagent do
      use Ecto.Migration

      def up, do:
        Enum.each(ExAgent.Store.Postgres.migration_sql(:up, version: 5, table: "messages"), &execute/1)
    end
    """

    files = Map.put(skeleton(), old_path, old)
    args = ~w(--repo ChatHost.Repo --table messages --memory-table notes)

    initial = test_project(app_name: :chat_host, files: files)
    upgraded = initial |> compose_task("exagent.upgrade", args) |> apply_igniter!()

    baseline = initial.assigns.test_files
    assert Map.take(upgraded.assigns.test_files, Map.keys(baseline)) == baseline
    [{path, body}] = Map.to_list(Map.drop(upgraded.assigns.test_files, Map.keys(baseline)))
    assert Path.basename(path) > Path.basename(old_path)
    assert body =~ ~s|ExAgent.Migration.up(version: 3, table: "messages", memory_table: "notes")|

    assert body =~
             ~s|ExAgent.Migration.down(version: 2, table: "messages", memory_table: "notes")|

    upgraded |> compose_task("exagent.upgrade", args) |> assert_unchanged()
  end

  test "the authenticated generator refuses an unprotected live session" do
    router = "lib/chat_host_web/router.ex"

    files =
      Map.update!(
        skeleton(),
        router,
        &String.replace(&1, ":require_authenticated}", ":mount_current_scope}")
      )

    project = test_project(app_name: :chat_host, files: files)

    changes =
      project
      |> compose_task("exagent.install", [])
      |> apply_igniter!()
      |> compose_task("exagent.gen.live", ["Chat"])

    assert {:error, _} = Igniter.Test.apply_igniter(changes)
  end

  test "install refuses an existing Agents module without server_options/1" do
    own = "defmodule ChatHost.Agents do\n  def list, do: []\nend\n"
    files = Map.put(skeleton(), "lib/chat_host/agents.ex", own)

    test_project(app_name: :chat_host, files: files)
    |> compose_task("exagent.install", [])
    |> assert_has_issue("ChatHost.Agents exists without server_options/1")
  end

  test "the installer source defines a module without Igniter" do
    # Mix tracks only sources that define a module: adding Igniter later must recompile it.
    source = Path.expand("../../lib/mix/exagent_install.ex", __DIR__)

    script =
      "IO.inspect({Code.ensure_loaded?(Igniter), Code.compile_file(#{inspect(source)}) |> Enum.map(&elem(&1, 0))})"

    assert {"{false, [ExAgent.Install]}\n", 0} =
             System.cmd(System.find_executable("elixir"), ["-e", script],
               env: [{"ERL_LIBS", nil}]
             )
  end

  test "mix help lists the install options and the explicit non-interactive flag" do
    help = Mix.Task.moduledoc(Mix.Tasks.Exagent.Install)

    for flag <- ~w(--yes --repo --pubsub --table --result-store) do
      assert help =~ flag
    end
  end

  defp verify_calls!(ast) do
    aliases =
      for {:alias, _, [{{:., _, [{:__aliases__, _, [:ExAgent]}, :{}]}, _, names}]} <-
            Macro.prewalker(ast),
          {:__aliases__, _, [name]} <- names,
          into: %{},
          do: {name, Module.concat(ExAgent, name)}

    Macro.prewalk(ast, fn
      {:|>, _, [left, right]} ->
        Macro.pipe(left, right, 0)

      {:&, _, [{:/, _, [{{:., _, [module, fun]}, _, []}, arity]}]} ->
        verify!(aliases, module, fun, arity)
        nil

      {{:., _, [module, fun]}, _, args} = node when fun != :{} ->
        verify!(aliases, module, fun, length(args))
        node

      node ->
        node
    end)
  end

  defp verify!(aliases, {:__aliases__, _, [first | rest]}, fun, arity) do
    if mod = if(first == :ExAgent, do: ExAgent, else: aliases[first]) do
      mod = Module.concat([mod | rest])

      assert Code.ensure_loaded?(mod) and function_exported?(mod, fun, arity),
             inspect({mod, fun, arity})

      {:docs_v1, _, _, _, _, _, docs} = Code.fetch_docs(mod)

      assert Enum.any?(docs, fn
               {{:function, ^fun, n}, _, _, doc, meta} ->
                 doc != :hidden and arity in (n - Map.get(meta, :defaults, 0))..n

               _ ->
                 false
             end),
             inspect({mod, fun, arity})
    end
  end

  defp verify!(_, _, _, _), do: :ok
end
