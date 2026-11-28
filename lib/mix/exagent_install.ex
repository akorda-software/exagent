if Code.ensure_loaded?(Igniter) do
  defmodule ExAgent.Install do
    @moduledoc false
    alias Igniter.Code.{Common, Function}
    alias Igniter.Code.Keyword, as: CodeKeyword
    alias Igniter.Libs.Ecto
    alias Igniter.Project.{Application, Config, Deps, IgniterConfig}
    alias Igniter.Project.Module, as: ProjectModule
    alias Sourceror.Zipper

    # The Igniter archive may remove its temporary dependency after installing.
    @doc false
    def __mix_recompile__?, do: !Code.ensure_loaded?(Igniter)

    def check_task_result(result) when result in [:issues, :changes_aborted],
      do: exit({:shutdown, 1})

    def check_task_result(result), do: result

    @doc false
    def options!(i) do
      # Igniter has already parsed its own global flags and grouped task arguments.
      # Each ExAgent switch retains its occurrences until this boundary.
      opts = i.args.options
      ExAgent.Options.validate!(opts, i.task, Keyword.keys(opts))
    end

    def install(i) do
      opts = options!(i)

      cond do
        opts[:chat] ->
          with_repo(i, opts, &install_chat(&1, &2, opts))

        Keyword.take(opts, [:model, :scope, :auth]) != [] ->
          Igniter.add_issue(i, "Use --chat with --model, --scope or --auth/--no-auth")

        true ->
          with_repo(i, opts, &install(&1, &2, opts))
      end
    end

    defp install_chat(i, repo, opts) do
      {i, postgres?} = postgres_repo?(i, repo)
      scope = chat_scope(ProjectModule.module_name_prefix(i), opts)
      {scope_exists?, i} = ProjectModule.module_exists(i, scope)
      auth = Keyword.get(opts, :auth, scope_exists?)

      cond do
        !postgres? ->
          Igniter.add_issue(i, "--chat requires a PostgreSQL Repo")

        auth and !scope_exists? ->
          Igniter.add_issue(i, "Generate authentication first or explicitly pass --no-auth")

        true ->
          i =
            if !scope_exists? and !Keyword.has_key?(opts, :auth) do
              Igniter.add_notice(i, "No host scope found. Generating local /chat routes.")
            else
              i
            end

          argv = [
            "Chat",
            "--model",
            opts[:model] || "test",
            if(auth, do: "--auth", else: "--no-auth")
          ]

          argv = if opts[:scope], do: argv ++ ["--scope", opts[:scope]], else: argv

          i
          |> install_oban(repo)
          |> install(repo, opts)
          |> Igniter.compose_task("exagent.gen.live", argv)
      end
    end

    defp postgres_repo?(i, nil), do: {i, false}

    defp postgres_repo?(i, repo) do
      case ProjectModule.find_module(i, repo) do
        {:ok, {i, _source, zipper}} ->
          use_repo =
            Function.move_to_function_call(Zipper.subtree(zipper), :use, [1, 2], fn call ->
              Function.argument_equals?(call, 0, AshPostgres.Repo) ||
                (Function.argument_equals?(call, 0, Elixir.Ecto.Repo) &&
                   postgres_adapter?(call))
            end)

          {i, match?({:ok, _}, use_repo)}

        {:error, i} ->
          {i, false}
      end
    end

    defp postgres_adapter?(call) do
      with {:ok, opts} <- Function.move_to_nth_argument(call, 1),
           {:ok, adapter} <- CodeKeyword.get_key(opts, :adapter) do
        Common.nodes_equal?(adapter, Elixir.Ecto.Adapters.Postgres)
      else
        _ -> false
      end
    end

    defp install_oban(i, repo) do
      configured? = Config.configures_key?(i, "config.exs", Application.app_name(i), Oban)

      # An existing Oban configuration also works in hosts that declare deps inline.
      if configured? and Code.ensure_loaded?(Oban) do
        i
      else
        i = Deps.add_dep(i, {:oban, "~> 2.24"}, on_exists: :skip)
        if configured?, do: i, else: compose_oban(i, repo)
      end
    end

    @doc false
    def install_agent_jobs(i, opts, generate) do
      with_repo(i, opts, fn i, repo ->
        {i, postgres?} = postgres_repo?(i, repo)
        app = Application.app_name(i)
        oban_repo = Elixir.Application.get_env(app, Oban, [])[:repo]

        cond do
          !postgres? ->
            Igniter.add_issue(i, "Durable agents require a PostgreSQL Repo")

          oban_repo && oban_repo != repo ->
            Igniter.add_issue(i, "Select the PostgreSQL Repo used by Oban: #{inspect(oban_repo)}")

          true ->
            i
            |> install_oban(repo)
            |> schema_migration(repo, [])
            |> add_retention_maintenance(repo)
            |> agent_receipts_migration(repo)
            |> Config.configure_new("config.exs", app, [Oban, :queues, :exagent], 4)
            |> configure_lifeline(app)
            |> Config.configure_new("test.exs", app, [Oban, :testing], :manual)
            |> ensure_durable_jobs()
            |> generate.(repo)
        end
      end)
    end

    defp configure_lifeline(i, app) do
      if Config.configures_key?(i, "config.exs", app, [Oban, :plugins]) do
        i
      else
        Config.configure_new(i, "config.exs", app, [Oban, :lifeline], rescue_after: {2, :hours})
      end
    end

    defp ensure_durable_jobs(i) do
      if Code.ensure_loaded?(ExAgent.Jobs.Durable),
        do: i,
        else: Igniter.add_task(i, "deps.compile", ["exagent", "--force"])
    end

    defp agent_receipts_migration(i, repo) do
      {i, migrations} = repo_migrations(i, repo)

      Ecto.gen_migration(i, repo, "create_exagent_background_receipts",
        on_exists: :skip,
        timestamp: migration_timestamp(migrations),
        body: """
        def change do
          create table(:exagent_background_receipts, primary_key: false) do
            add :effect_key, :text, primary_key: true
            add :reference, :text, null: false
          end
        end
        """
      )
    end

    defp compose_oban(i, repo) do
      {flags, _, _} =
        OptionParser.parse(i.args.argv_flags,
          switches: [
            dry_run: :boolean,
            check: :boolean,
            yes: :boolean,
            yes_to_deps: :boolean,
            verbose: :boolean
          ]
        )

      argv = ["--repo", inspect(repo)]
      task = Mix.Task.get("oban.install")

      cond do
        task && function_exported?(task, :igniter, 1) ->
          Igniter.compose_task(i, task, argv)

        flags[:dry_run] || flags[:check] ->
          Igniter.add_notice(i, "The Oban installer will run when applying these changes.")

        true ->
          i
          |> Igniter.apply_and_fetch_dependencies(
            Keyword.merge(flags, error_on_abort?: true, force?: true)
          )
          |> Igniter.compose_task("oban.install", argv, fn i ->
            Igniter.add_issue(i, "Could not load the Oban Igniter installer.")
          end)
      end
    end

    def upgrade(i) do
      opts = options!(i)

      with_repo(i, opts, fn
        i, nil ->
          Igniter.add_issue(i, "Select a PostgreSQL Repo with --repo")

        i, repo ->
          i
          |> schema_migration(repo, opts)
          |> Igniter.add_notice(
            "After mix ecto.migrate, run ExAgent.Store.Postgres.rebuild_run_headers/1 " <>
              "on each enrolled Store table with 2.x C7 journals. Verify with " <>
              "ExAgent.Store.Postgres.verify_run_headers/1 before starting writers and Recovery."
          )
      end)
    end

    defp with_repo(i, opts, apply) do
      {i, repos} = Ecto.list_repos(i)

      cond do
        repo_name = opts[:repo] ->
          case Enum.find(repos, &(inspect(&1) == String.replace_prefix(repo_name, "Elixir.", ""))) do
            nil -> Igniter.add_issue(i, "Unknown Ecto Repo: #{repo_name}")
            repo -> apply.(i, repo)
          end

        length(repos) > 1 ->
          Igniter.add_issue(i, "Select a PostgreSQL Repo with --repo")

        true ->
          apply.(i, List.first(repos))
      end
    end

    # The Conversations child calls Agents.server_options/1; never wire a foreign module.
    defp install(i, repo, opts) do
      host = ProjectModule.module_name_prefix(i)

      case find_agents(i, host) do
        {:ok, {i, _source, zipper}} ->
          if Function.move_to_def(Zipper.subtree(zipper), :server_options, 1) == :error,
            do: Igniter.add_issue(i, "#{inspect(host)}.Agents exists without server_options/1"),
            else: configure(i, host, repo, opts, false)

        {:error, i} ->
          configure(i, host, repo, opts, true)
      end
    end

    defp find_agents(i, host), do: ProjectModule.find_module(i, Module.concat(host, Agents))

    defp configure(i, host, repo, opts, create_agents?) do
      app = Application.app_name(i)
      agents = Module.concat(host, Agents)
      table = opts[:table] || "exagent_snapshots"
      store = if repo, do: {ExAgent.Store.Postgres, {repo, table: table}}, else: :ets
      conversations = Module.concat(agents, Conversations)
      ExAgent.Migration.layout!(table, "exagent_memory")

      i =
        cond do
          repo ->
            i
            |> schema_migration(repo, opts)
            |> add_retention_maintenance(repo, table)

          opts[:result_store] ->
            Igniter.add_issue(i, "--result-store requires a PostgreSQL Repo")

          true ->
            Igniter.add_warning(
              i,
              "Store is ephemeral (ETS) until a PostgreSQL Repo is configured."
            )
        end

      i =
        if create_agents? do
          endpoint = Igniter.Libs.Phoenix.web_module_name(i, "Endpoint")

          bus =
            if opts[:pubsub],
              do: inspect(Module.concat([opts[:pubsub]])),
              else:
                "Application.fetch_env!(#{inspect(app)}, #{inspect(endpoint)})[:pubsub_server]"

          assigns = [
            host: inspect(host),
            app: app,
            repo: inspect(repo),
            store: inspect(store),
            bus: bus
          ]

          {i, dir} = module_directory(i, Application.app_module(i))

          path =
            if dir,
              do: Path.join(dir, "agents.ex"),
              else: ProjectModule.proper_location(i, agents)

          i
          |> copy_template("exagent.gen.live/agents.eex", path, assigns, on_exists: :error)
          |> Config.configure_new("config.exs", app, [:exagent_doctor, :store], store)
          |> Config.configure_new(
            "config.exs",
            app,
            [:exagent_doctor, :conversations],
            conversations
          )
        else
          i
        end

      child =
        {ExAgent.Conversations, name: conversations, server: {agents, :server_options, []}}

      # Before Oban: resume jobs may run at boot and until Oban drains on shutdown.
      i = Application.add_new_child(i, child, after: [repo])

      if Deps.has_dep?(i, :oban),
        do: Config.configure_new(i, "config.exs", app, [Oban, :queues, :exagent], 4),
        else:
          Igniter.add_warning(
            i,
            "Install the resume queue with mix igniter.install oban and rerun exagent.install."
          )
    end

    defp add_retention_maintenance(i, repo, table \\ "exagent_snapshots") do
      Application.add_new_child(
        i,
        {ExAgent.Store.Postgres.Maintenance, repo: repo, table: table},
        after: [repo]
      )
    end

    defp schema_migration(i, repo, opts) do
      ExAgent.Migration.layout!(
        opts[:table] || "exagent_snapshots",
        opts[:memory_table] || "exagent_memory"
      )

      {i, migrations} = repo_migrations(i, repo)
      version = ExAgent.Migration.current_version()
      previous = previous_schema_version(migrations)

      cond do
        previous < version ->
          layout = Keyword.take(opts, [:table, :memory_table])
          up = [version: version] ++ layout
          down = [version: previous] ++ layout

          Ecto.gen_migration(i, repo, "migrate_exagent_to_v#{version}",
            on_exists: :skip,
            timestamp: migration_timestamp(migrations),
            body: """
            def up, do: ExAgent.Migration.up(#{inspect(up)})
            def down, do: ExAgent.Migration.down(#{inspect(down)})
            """
          )

        previous > version ->
          Igniter.add_issue(
            i,
            "Found a host migration pinned to unified ExAgent version #{previous}. " <>
              "This release supports up to version #{version}."
          )

        true ->
          i
      end
    end

    defp previous_schema_version(migrations) do
      # Ecto replays the host's files in order, and every ExAgent up only advances the schema.
      for {_, source} <- migrations,
          zipper = source |> Rewrite.Source.get(:quoted) |> Zipper.zip(),
          {:ok, body} <- [Function.move_to_def(zipper, :up, 0)],
          reduce: 0 do
        previous ->
          {_, version} =
            Zipper.traverse(body, previous, fn call, version ->
              {call, max(version, pinned_version(call))}
            end)

          version
      end
    end

    defp pinned_version(call) do
      with true <- Function.function_call?(call, {ExAgent.Migration, :up}, 1),
           {:ok, options} <- Function.move_to_nth_argument(call, 0),
           {:ok, pin} <- CodeKeyword.get_key(options, :version),
           {:ok, version} when is_integer(version) <- Common.expand_literal(pin) do
        version
      else
        _ -> 0
      end
    end

    def generate(i) do
      opts = options!(i)
      host = ProjectModule.module_name_prefix(i)

      with "Chat" <- i.args.positional[:Chat],
           {:ok, {i, source, agents}} <- find_agents(i, host) do
        generate_installed(i, host, Path.dirname(source.path), agents, opts)
      else
        {:error, i} -> Igniter.add_issue(i, "Run mix exagent.install first")
        _ -> Igniter.add_issue(i, "Expected mix exagent.gen.live Chat")
      end
    end

    defp generate_installed(i, host, host_dir, agents, opts) do
      auth = Keyword.get(opts, :auth, true)
      scope = chat_scope(host, opts)
      {i, repos} = Ecto.list_repos(i)
      {scope_exists?, i} = ProjectModule.module_exists(i, scope)

      cond do
        repos == [] ->
          Igniter.add_issue(i, "Chat requires a PostgreSQL Repo")

        !Deps.has_dep?(i, :oban) ->
          Igniter.add_issue(i, "Run mix igniter.install oban first")

        auth and !scope_exists? ->
          Igniter.add_issue(i, "Generate authentication first or explicitly pass --no-auth")

        repo = installed_repo(agents, repos) ->
          generate(i, host, host_dir, repo, auth, scope, opts)

        true ->
          Igniter.add_issue(i, "Configure the installed Agents.repo/0 with a PostgreSQL Repo")
      end
    end

    defp chat_scope(host, opts),
      do: Module.concat([opts[:scope] || "#{inspect(host)}.Accounts.Scope"])

    defp installed_repo(agents, repos) do
      case Function.move_to_def(Zipper.subtree(agents), :repo, 0) do
        {:ok, body} -> Enum.find(repos, &Common.nodes_equal?(body, &1))
        :error -> nil
      end
    end

    defp generate(i, host, host_dir, repo, auth, scope, opts) do
      app = Application.app_name(i)
      web = Igniter.Libs.Phoenix.web_module(i)
      router = Module.concat(web, Router)

      assigns = [
        app: app,
        host: inspect(host),
        web: inspect(web),
        repo: inspect(repo),
        auth: auth,
        scope: inspect(scope),
        model: inspect(opts[:model] || "anthropic:claude-sonnet-5-5")
      ]

      case module_directory(i, router) do
        {i, nil} ->
          Igniter.add_issue(i, "Could not find the Phoenix router #{inspect(router)}")

        {i, web_dir} ->
          i
          |> chat_templates(host, web, host_dir, web_dir, assigns)
          |> chat_migration(repo)
          |> Config.configure_new(
            "config.exs",
            app,
            [:exagent_chat],
            Module.concat(host, Agents.Chat)
          )
          |> Config.configure_new(
            "config.exs",
            app,
            [:exagent_catalog_lock],
            {Module.concat(host, Agents.Chat), :catalog_lock, []}
          )
          |> routes(router, auth)
          |> finish_chat(host, repo, auth)
      end
    end

    defp finish_chat(%{parent: "exagent.install"} = i, host, repo, auth) do
      i = add_recovery(i, host, repo, auth)

      if Igniter.exists?(i, "priv/exagent/catalog.lock"),
        do: i,
        else: Igniter.add_task(i, "exagent.catalog.lock")
    end

    defp finish_chat(i, _host, _repo, _auth) do
      if Igniter.exists?(i, "priv/exagent/catalog.lock") do
        i
      else
        Igniter.add_notice(
          i,
          "Run mix exagent.catalog.lock and commit priv/exagent/catalog.lock."
        )
      end
    end

    defp add_recovery(i, host, repo, auth) do
      app = Application.app_name(i)
      agents = Module.concat(host, Agents)
      worker = Module.concat(agents, ResumeWorker)
      conversations = Module.concat(agents, Conversations)
      namespaces = recovery_namespaces(host, repo, auth)

      opts =
        quote do
          [
            store: unquote(agents).store(nil),
            namespaces: unquote(namespaces),
            actor: :system,
            authorize: &unquote(agents).authorize/3,
            on_ready: &unquote(worker).wake_recovered/1,
            interval_ms: Application.get_env(unquote(app), :exagent_recovery_interval_ms, 5_000)
          ]
        end

      i
      |> Config.configure_new("test.exs", app, [:exagent_recovery_interval_ms], 300_000)
      |> Application.add_new_child({ExAgent.Continuation.Recovery, {:code, opts}},
        after: [repo, conversations, Oban, Phoenix.PubSub]
      )
    end

    defp recovery_namespaces(_host, _repo, false), do: ["local"]

    defp recovery_namespaces(host, repo, true) do
      conversation = Module.concat(host, Chat.Conversation)

      quote do
        fn ->
          import Ecto.Query, only: [from: 2]
          unquote(repo).all(from(c in unquote(conversation), distinct: true, select: c.owner_id))
        end
      end
    end

    @doc false
    def module_directory(i, nil), do: {i, nil}

    def module_directory(i, module) do
      case ProjectModule.find_module(i, module) do
        {:ok, {i, source, _}} -> {i, Path.dirname(source.path)}
        {:error, i} -> {i, nil}
      end
    end

    defp chat_templates(i, host, web, host_dir, web_dir, assigns) do
      host_tests = test_directory(i, host_dir)
      web_tests = test_directory(i, web_dir)

      modules = [
        {"chat", Module.concat(host, Chat), host_dir, "chat.ex"},
        {"conversation", Module.concat(host, Chat.Conversation), host_dir,
         "chat/conversation.ex"},
        {"agent", Module.concat(host, Agents.Chat), host_dir, "agents/chat.ex"},
        {"worker", Module.concat(host, Agents.ResumeWorker), host_dir, "agents/resume_worker.ex"},
        {"index", Module.concat(web, ChatLive.Index), web_dir, "chat_live/index.ex"},
        {"show", Module.concat(web, ChatLive.Show), web_dir, "chat_live/show.ex"},
        {"chat_test", Module.concat(web, ChatLiveTest), web_tests, "chat_live_test.exs"},
        {"worker_test", Module.concat(host, Agents.ResumeWorkerTest), host_tests,
         "agents/resume_worker_test.exs"}
      ]

      Enum.reduce(modules, i, fn {name, module, dir, file}, acc ->
        copy_module_template(
          acc,
          "exagent.gen.live/#{name}.eex",
          module,
          Path.join(dir, file),
          assigns,
          on_exists: :skip
        )
      end)
    end

    @doc false
    def test_directory(i, dir) do
      source_root =
        i
        |> IgniterConfig.get(:source_folders)
        |> Enum.filter(&(dir == &1 or String.starts_with?(dir, &1 <> "/")))
        |> Enum.max_by(&byte_size/1, fn -> nil end)

      case source_root do
        ^dir -> "test"
        nil -> Path.join("test", dir)
        root -> Path.join("test", Path.relative_to(dir, root))
      end
    end

    defp chat_migration(i, repo) do
      {i, migrations} = repo_migrations(i, repo)

      Ecto.gen_migration(i, repo, "create_exagent_chat_conversations",
        on_exists: :skip,
        timestamp: migration_timestamp(migrations),
        body: """
        def change do
          create table(:exagent_chat_conversations, primary_key: false) do
            add :id, :uuid, primary_key: true
            add :owner_id, :text, null: false
            add :title, :text, null: false
            timestamps()
          end
          create index(:exagent_chat_conversations, [:owner_id])
        end
        """
      )
    end

    defp repo_migrations(i, repo) do
      path = "priv/#{repo |> Module.split() |> List.last() |> Macro.underscore()}/migrations"
      i = Igniter.include_glob(i, path <> "/**/*.{ex,exs}")

      migrations =
        for {file, source} <- i.rewrite.sources,
            String.starts_with?(file, path <> "/"),
            Path.extname(file) in [".ex", ".exs"],
            {timestamp, "_" <> _} <- [Integer.parse(Path.basename(file))],
            do: {timestamp, source}

      {i, migrations}
    end

    defp migration_timestamp(migrations) do
      latest = Enum.reduce(migrations, 0, fn {timestamp, _}, latest -> max(latest, timestamp) end)

      max(
        latest + 1,
        Calendar.strftime(DateTime.utc_now(), "%Y%m%d%H%M%S") |> String.to_integer()
      )
    end

    defp routes(i, router, auth) do
      case ProjectModule.find_and_update_module(i, router, &add_routes(&1, auth)) do
        {:ok, i} ->
          i

        {:error, i} ->
          Igniter.add_issue(i, "Could not find the Phoenix router #{inspect(router)}")
      end
    end

    defp add_routes(root, auth) do
      with {:ok, block} <-
             Common.move_to(Zipper.subtree(root), &route_block?(&1.node, auth)),
           {:ok, body} <- Common.move_to_do_block(block) do
        cond do
          chat_route?(body) ->
            {:ok, root}

          chat_route?(root) ->
            {:error, "/chat already belongs to another route block"}

          true ->
            {:ok,
             Common.add_code(
               body,
               ~s(live "/chat", ChatLive.Index, :index\nlive "/chat/:id", ChatLive.Show, :show)
             )}
        end
      else
        _ ->
          {:error,
           "No matching #{if auth, do: "authenticated live_session", else: "browser scope"} in router"}
      end
    end

    defp chat_route?(zipper), do: Macro.to_string(zipper.node) =~ ~r/live\(?\s*"\/chat"/

    @doc false
    def approval_routes(i, router) do
      case ProjectModule.find_and_update_module(i, router, &add_approval_routes/1) do
        {:ok, i} ->
          i

        {:error, i} ->
          Igniter.add_issue(i, "Could not find the Phoenix router #{inspect(router)}")
      end
    end

    @approval_routes [
      {"/approvals", "ApprovalLive", :index},
      {"/approvals/:token", "ApprovalLive", :show}
    ]
    @approval_paths Enum.map(@approval_routes, &elem(&1, 0))

    defp add_approval_routes(root) do
      with {:ok, block} <-
             Common.move_to(Zipper.subtree(root), fn zipper ->
               route_block?(zipper.node, true) and chat_route?(zipper)
             end),
           {:ok, body} <- Common.move_to_do_block(block) do
        inside = approval_routes_in(body)

        cond do
          Enum.sort(inside) == Enum.sort(@approval_routes) and
              approval_routes_in(root) == inside ->
            {:ok, root}

          approval_routes_in(root) != [] ->
            {:error, "/approvals already belongs to another LiveView or route block"}

          true ->
            code = """
            live "/approvals", ApprovalLive, :index
            live "/approvals/:token", ApprovalLive, :show
            """

            {:ok, Common.add_code(body, code)}
        end
      else
        _ ->
          {:error,
           "Run mix exagent.gen.live Chat with authenticated routes before generating approvals"}
      end
    end

    defp approval_routes_in(zipper) do
      ast = zipper.node |> Macro.to_string() |> Code.string_to_quoted!()

      for {verb, _, [path, module, action | _]} <- Macro.prewalker(ast),
          verb in [:live, :get] and path in @approval_paths do
        {path, Macro.to_string(module), if(verb == :live, do: action)}
      end
    end

    defp route_block?({:live_session, _, _} = node, true) do
      case Code.string_to_quoted!(Macro.to_string(node)) do
        {:live_session, _, [_name, opts, _body]} when is_list(opts) ->
          Enum.any?(
            List.wrap(opts[:on_mount]),
            &match?({{:__aliases__, _, _}, :require_authenticated}, &1)
          )

        _ ->
          false
      end
    end

    defp route_block?({:scope, _, _} = node, false) do
      case Code.string_to_quoted!(Macro.to_string(node)) do
        {:scope, _, ["/", _web, [do: body]]} ->
          statements =
            case body do
              {:__block__, _, items} -> items
              item -> [item]
            end

          Enum.any?(statements, &match?({:pipe_through, _, [:browser]}, &1))

        _ ->
          false
      end
    end

    defp route_block?(_, _), do: false

    @doc false
    def copy_module_template(i, name, module, path, assigns, opts \\ [on_exists: :error]) do
      case ProjectModule.find_module(i, module) do
        {:ok, {i, _, _}} -> i
        {:error, i} -> copy_template(i, name, path, assigns, opts)
      end
    end

    @doc false
    def copy_template(i, name, path, assigns, opts \\ [on_exists: :skip]) do
      # Igniter relocates new modules during the write. Keep the host's paths
      # for these templates without changing its .igniter.exs.
      fixed_paths = [path | IgniterConfig.get(i, :dont_move_files)]
      config = Keyword.put(i.assigns[:igniter_exs] || [], :dont_move_files, fixed_paths)

      template = :exagent |> :code.priv_dir() |> Path.join("templates/#{name}")

      i
      |> Igniter.assign(:igniter_exs, config)
      |> Igniter.copy_template(template, path, assigns, opts)
    end
  end
else
  # Defining a module keeps this source in the compile manifest, so adding Igniter
  # later recompiles it together with the task modules.
  defmodule ExAgent.Install do
    @moduledoc false
    @doc false
    def __mix_recompile__?, do: Code.ensure_loaded?(Igniter)
  end
end
