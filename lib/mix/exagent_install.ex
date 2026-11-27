if Code.ensure_loaded?(Igniter) do
  defmodule ExAgent.Install do
    @moduledoc false
    alias Igniter.Code.{Common, Function}
    alias Igniter.Code.Keyword, as: CodeKeyword
    alias Igniter.Libs.Ecto
    alias Igniter.Project.{Application, Config, Deps, IgniterConfig}
    alias Igniter.Project.Module, as: ProjectModule
    alias Sourceror.Zipper

    def check_task_result(result) when result in [:issues, :changes_aborted],
      do: exit({:shutdown, 1})

    def check_task_result(result), do: result

    defp options!(i) do
      # Igniter has already parsed its own global flags and grouped task arguments.
      # Each ExAgent switch retains its occurrences until this boundary.
      opts = i.args.options
      ExAgent.Options.validate!(opts, i.task, Keyword.keys(opts))
    end

    def install(i) do
      opts = options!(i)
      with_repo(i, opts, &install(&1, &2, opts))
    end

    def upgrade(i) do
      opts = options!(i)

      with_repo(i, opts, fn
        i, nil -> Igniter.add_issue(i, "Select a PostgreSQL Repo with --repo")
        i, repo -> schema_migration(i, repo, opts)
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
            schema_migration(i, repo, opts)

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
          endpoint = Igniter.Libs.Phoenix.web_module_name(i, Endpoint)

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
          |> template("agents", path, assigns, on_exists: :error)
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
      scope = Module.concat([opts[:scope] || "#{inspect(host)}.Accounts.Scope"])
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
          |> catalog_lock_notice()
          |> routes(router, auth)
      end
    end

    defp catalog_lock_notice(i) do
      if Igniter.exists?(i, "priv/exagent/catalog.lock"),
        do: i,
        else:
          Igniter.add_notice(
            i,
            "Run mix exagent.catalog.lock and commit priv/exagent/catalog.lock."
          )
    end

    defp module_directory(i, nil), do: {i, nil}

    defp module_directory(i, module) do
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
        case ProjectModule.find_module(acc, module) do
          {:ok, {acc, _, _}} -> acc
          {:error, acc} -> template(acc, name, Path.join(dir, file), assigns)
        end
      end)
    end

    defp test_directory(i, dir) do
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
        if Macro.to_string(body.node) =~ ~r/live\(?\s*"\/chat"/ do
          {:ok, root}
        else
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

    defp template(i, name, path, assigns, opts \\ [on_exists: :skip]) do
      # Igniter relocates new modules during the write. Keep the host's paths
      # for these templates without changing its .igniter.exs.
      fixed_paths = [path | IgniterConfig.get(i, :dont_move_files)]
      config = Keyword.put(i.assigns[:igniter_exs] || [], :dont_move_files, fixed_paths)

      template =
        :exagent |> :code.priv_dir() |> Path.join("templates/exagent.gen.live/#{name}.eex")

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
  end
end
