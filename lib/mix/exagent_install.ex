if Code.ensure_loaded?(Igniter) do
  defmodule ExAgent.Install do
    @moduledoc false
    alias Igniter.Libs.Ecto
    alias Igniter.Project.{Application, Config, Deps}
    alias Igniter.Project.Module, as: ProjectModule
    alias Igniter.Code.Common

    defp options!(i) do
      # Igniter has already parsed its own global flags and grouped task arguments.
      # Each ExAgent switch retains its occurrences until this boundary.
      opts = i.args.options
      ExAgent.Options.validate!(opts, i.task, Keyword.keys(opts))
    end

    def install(i) do
      opts = options!(i)
      {i, repos} = Ecto.list_repos(i)

      cond do
        repo_name = opts[:repo] ->
          case Enum.find(repos, &(inspect(&1) == String.replace_prefix(repo_name, "Elixir.", ""))) do
            nil -> Igniter.add_issue(i, "Unknown Ecto Repo: #{repo_name}")
            repo -> install(i, repo, opts)
          end

        length(repos) > 1 ->
          Igniter.add_issue(i, "Select a PostgreSQL Repo with --repo")

        true ->
          install(i, List.first(repos), opts)
      end
    end

    # The Conversations child calls Agents.server_options/1; never wire a foreign module.
    defp install(i, repo, opts) do
      agents = Module.concat(ProjectModule.module_name_prefix(i), Agents)

      case ProjectModule.find_module(i, agents) do
        {:ok, {i, _source, zipper}} ->
          if Igniter.Code.Function.move_to_def(zipper, :server_options, 1) == :error,
            do: Igniter.add_issue(i, "#{inspect(agents)} exists without server_options/1"),
            else: configure(i, repo, opts)

        {:error, i} ->
          configure(i, repo, opts)
      end
    end

    defp configure(i, repo, opts) do
      app = Application.app_name(i)
      host = ProjectModule.module_name_prefix(i)
      agents = Module.concat(host, Agents)
      endpoint = Igniter.Libs.Phoenix.web_module_name(i, Endpoint)

      bus =
        if opts[:pubsub],
          do: inspect(Module.concat([opts[:pubsub]])),
          else: "Application.fetch_env!(#{inspect(app)}, #{inspect(endpoint)})[:pubsub_server]"

      table = opts[:table] || "exagent_snapshots"
      ExAgent.Store.Postgres.migration_sql(:up, version: 1, table: table)

      i =
        if repo do
          i =
            Ecto.gen_migration(i, repo, "add_exagent",
              on_exists: :skip,
              timestamp: migration_timestamp(i, repo),
              body: """
              def up, do: Enum.each(ExAgent.Store.Postgres.migration_sql(:up, version: 1, table: #{inspect(table)}), &execute/1)
              def down, do: Enum.each(ExAgent.Store.Postgres.migration_sql(:down, version: 1, table: #{inspect(table)}), &execute/1)
              """
            )

          Ecto.gen_migration(i, repo, "add_exagent_snapshot_headers",
            on_exists: :skip,
            timestamp: migration_timestamp(i, repo),
            body: """
            def up, do: Enum.each(ExAgent.Store.Postgres.migration_sql(:up, version: 2, table: #{inspect(table)}), &execute/1)
            def down, do: Enum.each(ExAgent.Store.Postgres.migration_sql(:down, version: 2, table: #{inspect(table)}), &execute/1)
            """
          )
        else
          Igniter.add_warning(
            i,
            "Store is ephemeral (ETS) until a PostgreSQL Repo is configured."
          )
        end

      i =
        cond do
          !opts[:result_store] ->
            i

          is_nil(repo) ->
            Igniter.add_issue(i, "--result-store requires a PostgreSQL Repo")

          true ->
            Ecto.gen_migration(i, repo, "add_exagent_tool_results",
              on_exists: :skip,
              timestamp: migration_timestamp(i, repo),
              body: """
              def up, do: Enum.each(ExAgent.Tool.ResultStore.Postgres.migration_sql(:up, version: 1), &execute/1)
              def down, do: Enum.each(ExAgent.Tool.ResultStore.Postgres.migration_sql(:down, version: 1), &execute/1)
              """
            )
        end

      i =
        template(i, "agents", "lib/#{app}/agents.ex",
          host: inspect(host),
          app: app,
          repo: inspect(repo),
          table: inspect(table),
          bus: bus
        )

      child =
        {ExAgent.Conversations,
         name: Module.concat(agents, Conversations), server: {agents, :server_options, []}}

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

    def generate(i) do
      app = Application.app_name(i)
      host = ProjectModule.module_name_prefix(i)
      opts = options!(i)
      auth = Keyword.get(opts, :auth, true)
      scope = Module.concat([opts[:scope] || "#{inspect(host)}.Accounts.Scope"])
      {i, repos} = Ecto.list_repos(i)
      agents = "lib/#{app}/agents.ex"
      {scope_exists?, i} = ProjectModule.module_exists(i, scope)

      cond do
        i.args.positional[:Chat] != "Chat" ->
          Igniter.add_issue(i, "Expected mix exagent.gen.live Chat")

        !Igniter.exists?(i, agents) ->
          Igniter.add_issue(i, "Run mix exagent.install first")

        repos == [] ->
          Igniter.add_issue(i, "Chat requires a PostgreSQL Repo")

        !Deps.has_dep?(i, :oban) ->
          Igniter.add_issue(i, "Run mix igniter.install oban first")

        auth and !scope_exists? ->
          Igniter.add_issue(i, "Generate authentication first or explicitly pass --no-auth")

        true ->
          i = Igniter.include_existing_file(i, agents)

          source =
            Rewrite.source!(i.rewrite, agents)
            |> Rewrite.Source.get(:content)
            |> Code.string_to_quoted!()

          repo =
            Enum.find(repos, fn repo ->
              Enum.any?(Macro.prewalker(source), fn
                {:def, _, [{:repo, _, _}, [do: value]]} -> Macro.to_string(value) == inspect(repo)
                _ -> false
              end)
            end)

          if repo do
            generate(i, app, host, repo, auth, scope, opts)
          else
            Igniter.add_issue(i, "Configure the installed Agents.repo/0 with a PostgreSQL Repo")
          end
      end
    end

    defp generate(i, app, host, repo, auth, scope, opts) do
      web = Igniter.Libs.Phoenix.web_module(i)

      assigns = [
        app: app,
        host: inspect(host),
        web: inspect(web),
        repo: inspect(repo),
        auth: auth,
        scope: inspect(scope),
        model: inspect(opts[:model] || "anthropic:claude-sonnet-5-5")
      ]

      modules = [
        {"chat", Module.concat(host, Chat)},
        {"conversation", Module.concat(host, Chat.Conversation)},
        {"agent", Module.concat(host, Agents.Chat)},
        {"worker", Module.concat(host, Agents.ResumeWorker)},
        {"index", Module.concat(web, ChatLive.Index)},
        {"show", Module.concat(web, ChatLive.Show)},
        {"chat_test", Module.concat(web, ChatLiveTest)},
        {"worker_test", Module.concat(host, Agents.ResumeWorkerTest)}
      ]

      i =
        Enum.reduce(modules, i, fn {name, module}, acc ->
          kind = if String.ends_with?(name, "_test"), do: :test, else: :source_folder
          template(acc, name, ProjectModule.proper_location(acc, module, kind), assigns)
        end)

      i =
        Ecto.gen_migration(i, repo, "create_exagent_chat_conversations",
          on_exists: :skip,
          timestamp: migration_timestamp(i, repo),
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

      i
      |> Config.configure_new(
        "config.exs",
        app,
        [:exagent_chat],
        Module.concat(host, Agents.Chat)
      )
      |> routes(app, auth)
    end

    defp migration_timestamp(i, repo) do
      path = "priv/#{repo |> Module.split() |> List.last() |> Macro.underscore()}/migrations"
      i = Igniter.include_glob(i, path <> "/*.exs")

      latest =
        for file <- Map.keys(i.rewrite.sources),
            Path.dirname(file) == path,
            {version, "_" <> _} <- [Integer.parse(Path.basename(file))],
            reduce: 0 do
          acc -> max(acc, version)
        end

      max(
        latest + 1,
        Calendar.strftime(DateTime.utc_now(), "%Y%m%d%H%M%S") |> String.to_integer()
      )
    end

    defp routes(i, app, auth) do
      Igniter.update_elixir_file(i, "lib/#{app}_web/router.ex", fn root ->
        with {:ok, block} <-
               Common.move_to(root, &route_block?(&1.node, auth)),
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
      end)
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

    defp template(i, name, path, assigns) do
      template =
        :exagent |> :code.priv_dir() |> Path.join("templates/exagent.gen.live/#{name}.eex")

      Igniter.copy_template(i, template, path, assigns, on_exists: :skip)
    end
  end
else
  # Defining a module keeps this source in the compile manifest, so adding Igniter
  # later recompiles it together with the task modules.
  defmodule ExAgent.Install do
    @moduledoc false
  end
end
