if Code.ensure_loaded?(Igniter) do
  defmodule ExAgent.Mix.GenAgent do
    @moduledoc false
    alias ExAgent.{Eval.Fixtures, Install}
    alias ExAgent.Mix.CatalogLock
    alias Igniter.Project.{Application, Config}
    alias Igniter.Project.Module, as: ProjectModule

    @name ~r/\A[A-Z][A-Za-z0-9_]*(?:\.[A-Z][A-Za-z0-9_]*)*\z/
    @lock "priv/exagent/catalog.lock"

    @doc false
    def __mix_recompile__?, do: !Code.ensure_loaded?(Igniter)

    def generate(i) do
      name = i.args.positional[:name]
      opts = Install.options!(i)

      cond do
        !is_binary(name) or byte_size(name) > 120 or !Regex.match?(@name, name) ->
          Igniter.add_issue(
            i,
            "Use an Elixir module name relative to the host, e.g. Billing.Refunds"
          )

        Keyword.get(opts, :durable, true) ->
          Install.install_agent_jobs(i, opts, &generate(&1, name, &2))

        opts[:repo] ->
          Igniter.add_issue(i, "--repo requires durable generation")

        true ->
          generate(i, name, nil)
      end
    end

    defp generate(i, name, repo) do
      app = Application.app_name(i)
      host = ProjectModule.module_name_prefix(i)
      agent = Module.concat([host, Agents, name])
      tools = Module.concat(agent, Tools)
      worker = Module.concat(agent, Worker)
      path = Macro.underscore(name)
      case_name = "background:" <> path

      {i, dir} = Install.module_directory(i, Application.app_module(i))
      dir = dir || Path.rootname(ProjectModule.proper_location(i, host))
      lib = Path.join(dir, "agents")
      tests = Path.join(Install.test_directory(i, dir), "agents")

      assigns = [
        app: app,
        agent: inspect(agent),
        tools: inspect(tools),
        worker: inspect(worker),
        repo: inspect(repo),
        case_name: case_name
      ]

      i =
        i
        |> module_template("agent", agent, Path.join(lib, path <> ".ex"), assigns)
        |> module_template("tools", tools, Path.join(lib, path <> "/tools.ex"), assigns)
        |> module_template(
          "agent_test",
          Module.concat([inspect(agent) <> "Test"]),
          Path.join(tests, path <> "_test.exs"),
          assigns
        )
        |> template("eval", "evals/background/#{path}_eval.exs", assigns)
        |> template("cassette", Fixtures.path("evals/fixtures", case_name), assigns)

      if repo do
        i
        |> module_template("worker", worker, Path.join(lib, path <> "/worker.ex"), assigns)
        |> module_template(
          "worker_test",
          Module.concat(agent, WorkerTest),
          Path.join(tests, path <> "/worker_test.exs"),
          assigns
        )
        |> register_catalog(app, worker, path, case_name)
      else
        i
      end
    end

    defp register_catalog(i, app, worker, path, id) do
      key = [:exagent_background_catalogs, String.to_atom(path)]

      i =
        i
        |> Config.configure_new("config.exs", app, key, {worker, :catalog_lock, []})
        |> Igniter.include_existing_file(@lock, required?: false)

      with {:ok, source} <- Rewrite.source(i.rewrite, @lock),
           true <- CatalogLock.protects_definition?(Rewrite.Source.get(source, :content), id) do
        i
      else
        _ -> Igniter.add_task(i, "exagent.catalog.lock")
      end
    end

    defp module_template(i, name, module, path, assigns) do
      case ProjectModule.find_module(i, module) do
        {:ok, {i, _, _}} -> i
        {:error, i} -> template(i, name, path, assigns, on_exists: :error)
      end
    end

    defp template(i, name, path, assigns, opts \\ [on_exists: :skip]) do
      Install.copy_template(i, "exagent.gen.agent/#{name}.eex", path, assigns, opts)
    end
  end
else
  defmodule ExAgent.Mix.GenAgent do
    @moduledoc false

    @doc false
    def __mix_recompile__?, do: Code.ensure_loaded?(Igniter)
  end
end
