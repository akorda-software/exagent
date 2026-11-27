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
           :ok <- chat_hooks(Zipper.subtree(ast)),
           {i, web_dir} when is_binary(web_dir) <- Install.module_directory(i, router) do
        generate(i, host, web, router, Path.dirname(source.path), web_dir)
      else
        {:error, i} ->
          Igniter.add_issue(i, "Run mix exagent.install --chat --auth first")

        :error ->
          Igniter.add_issue(
            i,
            "#{inspect(agents)} needs the approval inbox hooks from the current installer. " <>
              "Merge approval_notifier/0, pubsub/0 and the decision guard in authorize/3 before generating."
          )

        {i, nil} ->
          Igniter.add_issue(i, "Could not find the Phoenix router #{inspect(router)}")
      end
    end

    defp chat_hooks(ast) do
      with {:ok, _} <- Function.move_to_def(ast, :approval_notifier, 0),
           {:ok, pubsub} <- Function.move_to_def(ast, :pubsub, 0),
           {:ok, _} <-
             Function.move_to_function_call(Zipper.subtree(pubsub), :approval_notifier, 0),
           {:ok, authorize} <- Function.move_to_def(ast, :authorize, 3, target: :at),
           true <- review_guard?(authorize) do
        :ok
      else
        _ -> :error
      end
    end

    # Check the starter's gate, including all decision operations. An unrelated
    # reference to the notifier inside authorize/3 does not secure the chat.
    defp review_guard?(authorize) do
      ast = authorize |> Zipper.node() |> Sourceror.to_string() |> Code.string_to_quoted!()

      with {:def, _,
            [
              {:authorize, _, [{_, _, nil} = scope, {_, _, nil} = operation, {_, _, nil}]},
              [do: {:if, _, [condition, [do: {:error, :unauthorized}, else: _]]}]
            ]} <- ast do
        expected =
          quote do
            approval_notifier() && unquote(scope) != :system &&
              unquote(operation) in [:approve, :edit, :deny, :supply_result]
          end

        Macro.to_string(condition) == Macro.to_string(expected)
      else
        _ -> false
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
