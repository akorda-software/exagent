defmodule ExAgent.InstallTest do
  use ExUnit.Case, async: true
  import Igniter.Test

  alias ExAgent.Test.APIContract

  @fixtures Path.expand("../fixtures", __DIR__)
  @skeleton Path.join(@fixtures, "phx_skeleton")
  @manifest Path.expand("../../priv/api-stability.exs", __DIR__)
  @templates Path.expand("../../priv/templates", __DIR__)
  @template_candidates []
  # The candidate actor generator (W7) emits candidate coordination APIs by
  # design. Every other generator stays on the stable manifest.
  @candidate_generator_modules %{
    "exagent.gen.actor" => [
      ExAgent.Coordination.Actor,
      ExAgent.Coordination.Actors,
      ExAgent.Coordination.Testing
    ]
  }

  defmodule ResumeHost do
    defmodule Agents do
      def run_options(_namespace, :resume), do: []
    end

    defmodule Chat.Conversation do
      defstruct [:id, :owner_id]
    end

    defmodule Repo do
      def get(ResumeHost.Chat.Conversation, id) do
        %ResumeHost.Chat.Conversation{id: id, owner_id: "resume-worker"}
      end
    end
  end

  defmodule LostPauseAck do
    defdelegate capabilities(table), to: ExAgent.Store.ETS
    defdelegate load_agent_snapshot(table, id), to: ExAgent.Store.ETS
    defdelegate load_record(table, key), to: ExAgent.Store.ETS
    defdelegate scan_records(table, namespace, query), to: ExAgent.Store.ETS

    def transition(table, key, revision, %{"operation" => "pause"} = command) do
      with {:ok, _} <- ExAgent.Store.ETS.transition(table, key, revision, command),
           do: {:error, :ack_lost}
    end

    def transition(table, key, revision, command),
      do: ExAgent.Store.ETS.transition(table, key, revision, command)
  end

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
      chat_test = Map.fetch!(files, "test/chat_host_web/chat_live_test.exs.source")
      assert length(String.split(String.trim_trailing(chat_test, "\n"), "\n")) <= 350

      agent = Map.fetch!(files, "lib/chat_host/agents/chat.ex.source")
      assert agent =~ ~s|@policy %{"id" => "chat-policy", "version" => "1"}|
      refute agent =~ "review_note_v1"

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

  test "3.0 host generators reference only manifested modules and stable calls" do
    contract = template_contract()

    templates = Path.wildcard(Path.join(@templates, "**/*.eex"))
    assert templates != []

    for path <- templates do
      source = File.read!(path)

      # Check literals in EEx expressions and data templates as well as
      # grouped Elixir aliases in either branch of an EEx conditional.
      literals =
        for [name] <- Regex.scan(~r/\bExAgent(?:\.[A-Z]\w*)+/, source),
            do: Module.concat([name])

      references =
        if Path.basename(path) == "cassette.eex" do
          []
        else
          code =
            Regex.replace(~r/<%(=?)(.*?)%>/s, source, fn _, output, expression ->
              if output == "=" and not String.ends_with?(String.trim(expression), " do"),
                do: "TemplateValue",
                else: ""
            end)

          Enum.map(APIContract.references(Code.string_to_quoted!(code, file: path)), &elem(&1, 0))
        end

      relative = Path.relative_to(path, @templates)
      allowed = Map.get(@candidate_generator_modules, hd(Path.split(relative)), [])

      verify_modules!(
        Enum.reject(literals ++ references, &(&1 in allowed)),
        relative,
        contract.modules
      )
    end

    sources = Path.wildcard(Path.join(@fixtures, "**/golden/**/*.{ex,exs}.source"))

    assert sources != []

    emitted_candidates =
      for path <- sources,
          call <- verify_calls!(File.read!(path), Path.relative_to(path, @fixtures), contract),
          not MapSet.member?(contract.calls, call),
          into: MapSet.new(),
          do: call

    assert emitted_candidates == MapSet.new(@template_candidates)
  end

  test "a generated resume job stops waiting when a committed pause has no acknowledgement" do
    alias ExAgent.{Continuation, Conversations, Permissions, Server, Store}
    alias ExAgent.Continuation.Record
    alias ExAgent.Message.Part.ToolCall

    path = Path.join(@templates, "exagent.gen.live/worker.eex")

    source =
      EEx.eval_file(path,
        assigns: [host: inspect(ResumeHost), repo: inspect(ResumeHost.Repo), app: :exagent]
      )

    [{worker, _}] = Code.compile_string(source, path)

    start_supervised!({Store.ETS, name: LostPauseAck})
    namespace = "resume-worker"
    id = Ecto.UUID.generate()
    key = {namespace, id}
    adapter = {LostPauseAck, LostPauseAck}
    store = Store.scoped(adapter, namespace)
    observer = self()

    model = %ExAgent.Models.Test{
      script: [
        {:tool_calls, [%ToolCall{tool_name: "write", tool_call_id: "call", args: %{}}]},
        "done"
      ]
    }

    tool =
      ExAgent.Tool.new(
        name: "write",
        parameters_json_schema: %{"type" => "object"},
        call: fn _, _ ->
          send(observer, :effect)
          {:ok, "written"}
        end
      )

    agent = ExAgent.new(model: model, tools: [tool])

    config = %{
      durability: :ephemeral,
      expires_at: nil,
      lease_ms: 60_000,
      definition: %{"id" => "resume-worker", "version" => "1"},
      policy: %{"id" => "policy", "version" => "1"},
      model_ref: %{"id" => "test", "version" => "1"},
      model_codec: %{
        dump: fn m -> {:ok, %{"index" => m.index}} end,
        load: fn m, %{"index" => index} -> {:ok, %{m | index: index}} end
      }
    }

    manager = ResumeHost.Agents.Conversations

    start_supervised!(
      {Conversations,
       name: manager,
       partitions: 1,
       server: fn ^key -> [agent: agent, store: adapter, continuation: config] end}
    )

    assert {:error,
            %ExAgent.RunError{
              reason: {:continuation_checkpoint_failed, :ack_lost},
              partial: %{
                continuation_checkpoint: %{"command" => %{"payload" => %{"fence" => fence}}}
              }
            }} =
             Conversations.call(
               manager,
               key,
               &Server.chat(&1, "go", permissions: Permissions.new!(default: :ask)),
               create: true
             )

    assert {:ok, %{status: :pending, record: paused}} =
             Continuation.get(store, id, diagnostics: true)

    event = [:exagent, :chat, :checkpoint_wait_expired]
    handler = {__MODULE__, make_ref()}
    :ok = :telemetry.attach(handler, event, &__MODULE__.observe_event/4, observer)
    on_exit(fn -> :telemetry.detach(handler) end)

    inserted = ~U[2026-11-28 00:00:00Z]
    args = resume_args(id, Record.runtime_reference(paused, id))
    job = %Oban.Job{id: 42, args: args, inserted_at: inserted}

    assert {:snooze, 5} = worker.perform(%{job | attempted_at: DateTime.add(inserted, 1)})
    assert {:snooze, 1} = worker.perform(%{job | attempted_at: DateTime.add(inserted, 899)})
    refute_received {^event, _, _}

    assert {:cancel, :checkpoint_pending} =
             worker.perform(%{job | attempted_at: DateTime.add(inserted, 900)})

    assert_received {^event, %{count: 1}, %{job_id: 42}}

    assert {:ok, %{status: :pending, record: ^paused}} =
             Continuation.get(store, id, diagnostics: true)

    refute_received :effect

    # A committed pause releases the old fence. Approving it makes the new
    # revision adoptable by the same owner, even for an older delivery.
    assert paused["execution"]["fence"] == fence + 1
    assert {:ok, [approval]} = Continuation.pending(store, id)

    assert {:ok, %{continuation: ready}} =
             Continuation.decide(store, approval, :approve,
               actor: :host,
               authorize: fn :host, :approve, _ -> {:ok, "reviewer"} end,
               tool: tool
             )

    assert :ok =
             worker.perform(%{
               job
               | args: resume_args(id, ready),
                 attempted_at: DateTime.add(inserted, 900)
             })

    assert_received :effect
    refute_received :effect
    refute_received {^event, _, _}
  end

  defp resume_args(id, reference),
    do: Jason.decode!(Jason.encode!(%{conversation: id, continuation: reference}))

  def observe_event(event, measurements, meta, observer),
    do: send(observer, {event, measurements, meta})

  test "approval generation preserves host edits and matches its golden files" do
    initial =
      test_project(app_name: :chat_host, files: skeleton())
      |> compose_task("exagent.install", [])
      |> apply_igniter!()
      |> compose_task("exagent.gen.live", ["Chat"])
      |> apply_igniter!()

    generated = initial |> compose_task("exagent.gen.approvals", []) |> apply_igniter!()
    root = Path.join(@fixtures, "gen_approvals/golden")

    files =
      for {path, body} <- generated.assigns.test_files,
          initial.assigns.test_files[path] != body,
          into: %{},
          do: {path <> ".source", body}

    if System.get_env("EXAGENT_UPDATE_GOLDEN") == "1" do
      for {path, body} <- files do
        destination = Path.join(root, path)
        File.mkdir_p!(Path.dirname(destination))
        File.write!(destination, body)
      end
    end

    expected =
      for path <- Path.wildcard(root <> "/**/*.source"),
          into: %{},
          do: {Path.relative_to(path, root), File.read!(path)}

    assert files == expected

    editor = "lib/chat_host/agents/approvals.ex"
    relocated = "lib/chat_host/operations/reviews.ex"
    {code, host_files} = Map.pop!(generated.assigns.test_files, editor)
    host_files = Map.put(host_files, relocated, code <> "\n# Host review policy.\n")

    put_in(generated.assigns.test_files, host_files)
    |> compose_task("exagent.gen.approvals", [])
    |> assert_unchanged()
  end

  test "approval generation requires the authenticated chat session and its own routes" do
    project = test_project(app_name: :chat_host, files: skeleton())

    project
    |> compose_task("exagent.gen.approvals", [])
    |> assert_has_issue("Run mix exagent.install --chat --auth first")

    assert_raise ArgumentError, ~r/no positional arguments/, fn ->
      compose_task(project, "exagent.gen.approvals", ["Inbox"])
    end

    installed = project |> compose_task("exagent.install", []) |> apply_igniter!()

    local = installed |> compose_task("exagent.gen.live", ~w(Chat --no-auth)) |> apply_igniter!()

    assert {:error, _} =
             local |> compose_task("exagent.gen.approvals", []) |> Igniter.Test.apply_igniter()

    router = "lib/chat_host_web/router.ex"

    files =
      Map.update!(skeleton(), router, &String.replace(&1, ~s(get "/"), ~s(get "/approvals")))

    assert files[router] =~ ~s(get "/approvals")

    collision =
      test_project(app_name: :chat_host, files: files)
      |> compose_task("exagent.install", [])
      |> apply_igniter!()
      |> compose_task("exagent.gen.live", ["Chat"])
      |> apply_igniter!()

    assert {:error, _} =
             collision
             |> compose_task("exagent.gen.approvals", [])
             |> Igniter.Test.apply_igniter()
  end

  test "approval generation diagnoses partially merged chat decision hooks" do
    generated =
      test_project(app_name: :chat_host, files: skeleton())
      |> compose_task("exagent.install", [])
      |> apply_igniter!()
      |> compose_task("exagent.gen.live", ["Chat"])
      |> apply_igniter!()

    path = "lib/chat_host/agents.ex"
    source = generated.assigns.test_files[path]

    for {present, partial} <- [
          {"operation in [:approve, :edit, :deny, :supply_result]",
           "operation in [:supply_result]"},
          {"if notifier = approval_notifier(), do: {notifier, bus}, else: bus", "bus"}
        ] do
      changed = String.replace(source, present, partial)
      assert changed != source

      generated
      |> Igniter.update_file(path, &Rewrite.Source.update(&1, :content, changed))
      |> compose_task("exagent.gen.approvals", [])
      |> assert_has_issue(
        &String.starts_with?(
          &1,
          "ChatHost.Agents needs the approval inbox hooks from the current installer"
        )
      )
    end
  end

  test "background generation emits a replay suite, registers its worker and preserves edits" do
    initial =
      test_project(
        app_name: :chat_host,
        files: Map.drop(skeleton(), ["lib/chat_host_web/router.ex"])
      )

    args = ~w(Billing.Refunds --durable)
    changes = compose_task(initial, "exagent.gen.agent", args)

    assert {:ok, generated, %{tasks: [{"exagent.catalog.lock", []}]}} =
             Igniter.Test.apply_igniter(changes)

    config = generated.assigns.test_files["config/config.exs"]
    assert config =~ "exagent_background_catalogs"
    assert config =~ "{ChatHost.Agents.Billing.Refunds.Worker, :catalog_lock, []}"
    assert config =~ "lifeline: [rescue_after: {2, :hours}]"
    assert config =~ "exagent: 4"

    files =
      for {name, body} <- generated.assigns.test_files,
          initial.assigns.test_files[name] != body,
          into: %{} do
        path = Regex.replace(~r{(migrations/)\d+_}, name, "\\1")
        {path <> ".source", body}
      end

    root = Path.join(@fixtures, "gen_agent/golden")

    if System.get_env("EXAGENT_UPDATE_GOLDEN") == "1" do
      for {name, body} <- files do
        dest = Path.join(root, name)
        File.mkdir_p!(Path.dirname(dest))
        File.write!(dest, body)
      end
    end

    expected =
      for path <- Path.wildcard(root <> "/**/*.source"), into: %{} do
        {Path.relative_to(path, root), File.read!(path)}
      end

    assert files == expected

    # A failed first lock write is retried even when all source files exist.
    assert compose_task(generated, "exagent.gen.agent", args).tasks == [
             {"exagent.catalog.lock", []}
           ]

    ref = %{"id" => "background:billing/refunds", "version" => "1"}

    lock =
      Jason.encode!(%{
        schema_version: 1,
        active: ref,
        entries: [%{reference: ref, fingerprint: String.duplicate("a", 64)}]
      })

    locked =
      generated
      |> Igniter.create_new_file("priv/exagent/catalog.lock", lock)
      |> apply_igniter!()

    path = "lib/chat_host/agents/billing/refunds.ex"

    edited =
      update_in(
        locked.assigns.test_files[path],
        &String.replace(&1, "Report its outcome.", "Return the receipt.")
      )

    edited |> compose_task("exagent.gen.agent", args) |> assert_unchanged()
  end

  test "background generation validates its name and allows a variant without a Repo" do
    project = test_project(app_name: :chat_host)

    project
    |> compose_task("exagent.gen.agent", ["../Unsafe"])
    |> assert_has_issue("Use an Elixir module name relative to the host, e.g. Billing.Refunds")

    project
    |> compose_task("exagent.gen.agent", ["Receipts"])
    |> assert_has_issue("Durable agents require a PostgreSQL Repo")

    project
    |> compose_task("exagent.gen.agent", ~w(Receipts --no-durable --repo ChatHost.Repo))
    |> assert_has_issue("--repo requires durable generation")

    assert_raise ArgumentError, ~r/duplicate.*durable/, fn ->
      compose_task(project, "exagent.gen.agent", ~w(Receipts --durable --no-durable))
    end

    args = ~w(--yes Receipts --no-durable)
    generated = project |> compose_task("exagent.gen.agent", args) |> apply_igniter!()
    files = generated.assigns.test_files
    assert files["lib/chat_host/agents/receipts.ex"] =~ "defmodule ChatHost.Agents.Receipts"
    refute Map.has_key?(files, "lib/chat_host/agents/receipts/worker.ex")
    assert generated.tasks == []
    generated |> compose_task("exagent.gen.agent", args) |> assert_unchanged()
  end

  test "chat install composes Oban, the local chat and a single catalogue lock" do
    files =
      skeleton()
      |> Map.delete("lib/chat_host/accounts/scope.ex")
      |> Map.update!("mix.exs", &String.replace(&1, ~s(      {:oban, "2.24.2"},\n), ""))
      |> Map.update!(
        "config/config.exs",
        &Regex.replace(~r/config :chat_host, Oban,\n(?:  .+\n)+\n/, &1, "")
      )
      |> Map.update!(
        "lib/chat_host/application.ex",
        &String.replace(&1, "      {Oban, Application.fetch_env!(:chat_host, Oban)},\n", "")
      )

    args = ~w(--chat)
    project = test_project(app_name: :chat_host, files: files)
    changes = compose_task(project, "exagent.install", args)

    assert {:ok, installed, %{tasks: [{"exagent.catalog.lock", []}], notices: notices}} =
             Igniter.Test.apply_igniter(changes)

    assert Enum.any?(notices, &String.contains?(&1, "Generating local /chat routes"))
    files = installed.assigns.test_files
    app = files["lib/chat_host/application.ex"]

    assert app =~
             ~r/ChatHost.Repo,.*ExAgent.Conversations.*\{Oban,.*ExAgent.Continuation.Recovery/s

    assert app =~ ~s(namespaces: ["local"])
    assert app =~ "on_ready: &ChatHost.Agents.ResumeWorker.wake_recovered/1"
    assert app =~ ~r/ChatHost.Repo,.*ExAgent.Store.Postgres.Maintenance/s
    verify_calls!(app, "chat install supervision", template_contract())
    assert files["mix.exs"] =~ ~s({:oban, "~> 2.24"})
    assert files["config/config.exs"] =~ "exagent: 4"
    assert files["lib/chat_host_web/router.ex"] =~ ~s|live("/chat", ChatLive.Index, :index)|
    assert files["lib/chat_host/agents/chat.ex"] =~ ~s(@default_model "test")

    migrations = Enum.filter(Map.keys(files), &String.starts_with?(&1, "priv/repo/migrations/"))
    assert length(migrations) == 3

    assert migrations
           |> Enum.map(&String.slice(Path.basename(&1), 0, 14))
           |> Enum.uniq()
           |> length() == 3

    locked =
      installed
      |> Igniter.create_new_file("priv/exagent/catalog.lock", "{}")
      |> apply_igniter!()

    repeated = compose_task(locked, "exagent.install", args)
    assert repeated.tasks == []
    assert_unchanged(repeated)
  end

  test "chat install retains the host scope and existing Oban configuration" do
    project = test_project(app_name: :chat_host, files: skeleton())

    changes =
      compose_task(
        project,
        "exagent.install",
        ~w(--chat --auth --model openai:gpt-4o --table chat_snapshots)
      )

    assert {:ok, installed, %{tasks: [{"exagent.catalog.lock", []}]}} =
             Igniter.Test.apply_igniter(changes)

    files = installed.assigns.test_files
    assert files["lib/chat_host/agents/chat.ex"] =~ "%ChatHost.Accounts.Scope{"
    assert files["lib/chat_host/agents/chat.ex"] =~ ~s(@default_model "openai:gpt-4o")
    assert files["lib/chat_host/application.ex"] =~ "distinct: true, select: c.owner_id"

    assert files["lib/chat_host/application.ex"] =~
             ~s(ExAgent.Store.Postgres.Maintenance, [repo: ChatHost.Repo, table: "chat_snapshots"])

    assert files["config/config.exs"] =~ "lifeline: [rescue_after: {2, :hours}]"
    assert files["mix.exs"] == project.assigns.test_files["mix.exs"]

    verify_calls!(
      files["lib/chat_host/application.ex"],
      "authenticated chat supervision",
      template_contract()
    )
  end

  test "chat install rejects a missing scope or a non-PostgreSQL Repo" do
    files = Map.delete(skeleton(), "lib/chat_host/accounts/scope.ex")
    project = test_project(app_name: :chat_host, files: files)

    project
    |> compose_task("exagent.install", ~w(--chat --auth))
    |> assert_has_issue("Generate authentication first or explicitly pass --no-auth")

    repo = "lib/chat_host/repo.ex"
    files = Map.update!(files, repo, &String.replace(&1, "Adapters.Postgres", "Adapters.SQLite3"))

    test_project(app_name: :chat_host, files: files)
    |> compose_task("exagent.install", ~w(--chat))
    |> assert_has_issue("--chat requires a PostgreSQL Repo")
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

  test "the current migration layout reserves the scheduled follow-up table" do
    assert_raise ArgumentError, "ExAgent migration table names collide", fn ->
      ExAgent.Migration.layout!("exagent_follow_ups", "notes")
    end

    assert_raise ArgumentError, "ExAgent migration table names collide", fn ->
      ExAgent.Migration.layout!("messages", "exagent_follow_ups")
    end
  end

  test "the unified migration already includes the legacy --result-store switch" do
    initial = test_project(app_name: :chat_host, files: skeleton())
    installed = initial |> compose_task("exagent.install", []) |> apply_igniter!()

    installed |> compose_task("exagent.install", ["--result-store"]) |> assert_unchanged()

    [migration] =
      for {path, body} <- installed.assigns.test_files,
          String.ends_with?(path, "_migrate_exagent_to_v2.exs"),
          do: body

    verify_calls!(migration, "install migration", template_contract())
    assert migration =~ "ExAgent.Migration.up(version: 2"
    assert migration =~ "ExAgent.Migration.down(version: 0"
    installed |> compose_task("exagent.upgrade", []) |> assert_unchanged()
  end

  test "upgrade adds the pinned migration after old SQL migrations without rewriting host files" do
    old_path = "priv/repo/migrations/20261127000001_add_exagent.exs"

    old = """
    defmodule ChatHost.Repo.Migrations.AddExagent do
      use Ecto.Migration

      def up do
        :ok = ExAgent.Store.Postgres.migrate(repo(), "messages")
        :ok = ExAgent.Memory.Postgres.migrate(repo(), "notes")
      end
    end
    """

    files = Map.put(skeleton(), old_path, old)
    args = ~w(--repo ChatHost.Repo --table messages --memory-table notes)

    initial = test_project(app_name: :chat_host, files: files)

    upgraded =
      initial
      |> compose_task("exagent.upgrade", args)
      |> assert_has_notice(fn notice ->
        notice =~ "After mix ecto.migrate" and
          notice =~ "ExAgent.Store.Postgres.rebuild_run_headers/1" and
          notice =~ "each enrolled Store table with 2.x C7 journals" and
          notice =~ "ExAgent.Store.Postgres.verify_run_headers/1"
      end)
      |> apply_igniter!()

    baseline = initial.assigns.test_files
    assert Map.take(upgraded.assigns.test_files, Map.keys(baseline)) == baseline
    [{path, body}] = Map.to_list(Map.drop(upgraded.assigns.test_files, Map.keys(baseline)))
    assert Path.basename(path) > Path.basename(old_path)
    assert body =~ ~s|ExAgent.Migration.up(version: 2, table: "messages", memory_table: "notes")|

    assert body =~
             ~s|ExAgent.Migration.down(version: 0, table: "messages", memory_table: "notes")|

    upgraded |> compose_task("exagent.upgrade", args) |> assert_unchanged()
  end

  test "an enrolled v1 host gets a v2 migration that rolls back to v1" do
    path = "priv/repo/migrations/20261127000001_previous_schema.exs"

    previous = """
    defmodule ChatHost.Repo.Migrations.PreviousSchema do
      use Ecto.Migration
      def up, do: ExAgent.Migration.up(version: 1)
      def down, do: ExAgent.Migration.down(version: 0)
    end
    """

    initial = test_project(app_name: :chat_host, files: Map.put(skeleton(), path, previous))
    upgraded = initial |> compose_task("exagent.upgrade", []) |> apply_igniter!()
    assert upgraded.assigns.test_files[path] == previous

    assert [{_, body}] =
             Enum.filter(upgraded.assigns.test_files, fn {f, _} ->
               String.ends_with?(f, "_migrate_exagent_to_v2.exs")
             end)

    assert body =~ "ExAgent.Migration.up(version: 2)"
    assert body =~ "ExAgent.Migration.down(version: 1)"
  end

  for previous <- [3, 4] do
    @previous previous
    test "upgrade detects an unsupported version #{previous} pinned by a host migration" do
      existing = """
      defmodule ChatHost.Repo.Migrations.PreviousSchema do
        use Ecto.Migration
        alias ExAgent.Migration, as: AgentSchema

        def up, do: AgentSchema.up(version: #{@previous})
        def down, do: AgentSchema.down(version: 0)
      end
      """

      files =
        Map.put(skeleton(), "priv/repo/migrations/20261127000001_previous_schema.exs", existing)

      test_project(app_name: :chat_host, files: files)
      |> compose_task("exagent.upgrade", [])
      |> assert_has_issue(
        "Found a host migration pinned to unified ExAgent version #{@previous}. " <>
          "This release supports up to version 2."
      )
    end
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

  defp template_contract do
    {manifest, _} = Code.eval_file(@manifest)

    %{
      modules: MapSet.new(manifest[:modules], &elem(&1, 0)),
      calls: APIContract.stable_calls(manifest[:modules])
    }
  end

  defp verify_modules!(modules, path, stable_modules) do
    unknown = modules |> MapSet.new() |> MapSet.difference(stable_modules) |> Enum.sort()

    assert unknown == [],
           "#{path} references ExAgent modules outside the manifest: #{inspect(unknown)}"
  end

  defp verify_calls!(source, path, contract) do
    references = source |> Code.string_to_quoted!() |> APIContract.references()
    verify_modules!(Enum.map(references, &elem(&1, 0)), path, contract.modules)

    calls =
      for {module, name, arity, _opts} <- references,
          name != nil,
          into: MapSet.new(),
          do: {module, name, arity}

    unsupported =
      calls
      |> Enum.reject(&(MapSet.member?(contract.calls, &1) or &1 in @template_candidates))
      |> Enum.sort()

    assert unsupported == [],
           "#{path} emits ExAgent calls outside the 3.0 template contract: #{inspect(unsupported)}"

    for {mod, fun, arity} <- calls do
      assert Code.ensure_loaded?(mod) and
               (function_exported?(mod, fun, arity) or macro_exported?(mod, fun, arity)),
             inspect({mod, fun, arity})

      {:docs_v1, _, _, _, _, _, docs} = Code.fetch_docs(mod)

      assert Enum.any?(docs, fn
               {{kind, ^fun, n}, _, _, doc, meta} ->
                 kind in [:function, :macro] and doc != :hidden and
                   arity in (n - Map.get(meta, :defaults, 0))..n

               _ ->
                 false
             end),
             inspect({mod, fun, arity})
    end

    calls
  end
end
