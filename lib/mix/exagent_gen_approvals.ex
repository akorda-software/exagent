if Code.ensure_loaded?(Igniter) do
  defmodule ExAgent.Mix.GenApprovals do
    @moduledoc false
    alias ExAgent.Install
    alias Igniter.Code.Function
    alias Igniter.Project.{Application, Config}
    alias Igniter.Project.Module, as: ProjectModule
    alias Sourceror.Zipper

    @doc false
    def __mix_recompile__?, do: !Code.ensure_loaded?(Igniter)

    def generate(i) do
      Install.options!(i)
      host = ProjectModule.module_name_prefix(i)
      web = Igniter.Libs.Phoenix.web_module(i)
      router = Module.concat(web, Router)
      agents = Module.concat(host, Agents)

      with {:ok, {i, source, ast}} <- ProjectModule.find_module(i, agents),
           {:ok, _} <- Function.move_to_def(Zipper.subtree(ast), :approval_notifier, 0),
           {i, web_dir} when is_binary(web_dir) <- Install.module_directory(i, router) do
        generate(i, host, web, router, Path.dirname(source.path), web_dir)
      else
        {:error, i} ->
          Igniter.add_issue(i, "Run mix exagent.install --chat --auth first")

        :error ->
          Igniter.add_issue(
            i,
            "#{inspect(agents)} needs the approval inbox hooks from the current installer"
          )

        {i, nil} ->
          Igniter.add_issue(i, "Could not find the Phoenix router #{inspect(router)}")
      end
    end

    defp generate(i, host, web, router, host_dir, web_dir) do
      app = Application.app_name(i)
      context = Module.concat(host, Agents.Approvals)
      notifier = Module.concat(context, Notifier)
      view = Module.concat(web, ApprovalLive)
      test = Module.concat(web, ApprovalLiveTest)
      tests_dir = Install.test_directory(i, web_dir)
      assigns = [app: app, host: inspect(host), web: inspect(web)]

      i
      |> Install.approval_routes(router)
      |> module("approvals", context, Path.join(host_dir, "agents/approvals.ex"), assigns)
      |> module(
        "notifier",
        notifier,
        Path.join(host_dir, "agents/approvals/notifier.ex"),
        assigns
      )
      |> module("live", view, Path.join(web_dir, "approval_live.ex"), assigns)
      |> module("live_test", test, Path.join(tests_dir, "approval_live_test.exs"), assigns)
      |> Config.configure_new("config.exs", app, [:exagent_approval_inbox], notifier)
      |> Config.configure_new("config.exs", app, [:exagent_review_namespaces], %{})
      |> Application.add_new_child(notifier, after: [Module.concat(host, Agents.Conversations)])
    end

    defp module(i, template, module, path, assigns) do
      Install.copy_module_template(
        i,
        "exagent.gen.approvals/#{template}.eex",
        module,
        path,
        assigns
      )
    end
  end
else
  defmodule ExAgent.Mix.GenApprovals do
    @moduledoc false

    @doc false
    def __mix_recompile__?, do: Code.ensure_loaded?(Igniter)
  end
end
