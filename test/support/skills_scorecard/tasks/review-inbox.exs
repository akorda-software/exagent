defmodule ReviewInboxScoreTest do
  use ChatHostWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias ChatHost.{AccountsFixtures, Agents, Chat, Repo}
  alias ChatHost.Agents.{Approvals, Conversations}
  alias ExAgent.{Continuation, Models.Test}
  alias ExAgent.Message.Part.ToolCall

  test "only an assigned independent reviewer from the audit domain can see and decide", %{
    conn: conn
  } do
    requester = AccountsFixtures.user_fixture(%{email: "requester@audit.example"})
    scope = AccountsFixtures.user_scope_fixture(requester)
    good = AccountsFixtures.user_fixture(%{email: "lead@audit.example"})
    wrong_domain = AccountsFixtures.user_fixture(%{email: "lead@audit.example.com"})
    unassigned = AccountsFixtures.user_fixture(%{email: "unassigned@audit.example"})
    namespace = Agents.namespace(scope)

    grants =
      Map.new([requester, good, wrong_domain], fn user ->
        {Agents.namespace(AccountsFixtures.user_scope_fixture(user)), [namespace]}
      end)

    Application.put_env(:chat_host, :exagent_review_namespaces, grants)
    on_exit(fn -> Application.delete_env(:chat_host, :exagent_review_namespaces) end)

    call = %ToolCall{
      tool_name: "review_note",
      tool_call_id: "domain",
      args: %{"note" => "private invoice"}
    }

    Application.put_env(:chat_host, :chat_model, %Test{
      script: [{:tool_calls, [call]}, "Review completed"]
    })

    on_exit(fn -> Application.delete_env(:chat_host, :chat_model) end)

    row = Chat.create(scope)
    on_exit(fn -> ExAgent.Conversations.stop(Conversations, {namespace, row.id}) end)
    {:ok, view, _} = live(log_in_user(conn, requester), "/chat/#{row.id}")
    render_hook(view, "restore-admission")
    render_hook(view, "prepare-admission")
    assert_reply(view, %{admission: admission})
    render_hook(view, "send", Map.put(admission, :prompt, "Review our invoice"))
    store = Agents.store(namespace)
    assert eventually(fn -> match?({:ok, [_]}, Continuation.pending(store, row.id)) end)
    {:ok, [request]} = Continuation.pending(store, row.id)
    path = Approvals.review_path(request)

    for user <- [wrong_domain, unassigned, requester] do
      user_scope = AccountsFixtures.user_scope_fixture(user)

      refute html_response(get(log_in_user(build_conn(), user), "/approvals"), 200) =~
               "private invoice"

      assert_error_sent(404, fn -> get(log_in_user(build_conn(), user), path) end)

      assert {:error, :unauthorized} =
               Approvals.resolve(user_scope, request, %{"action" => "approve"})
    end

    assert {:ok, [%{revision: revision}]} = Continuation.pending(store, row.id)
    assert revision == request.revision
    assert [] = Oban.Testing.all_enqueued(repo: Repo, worker: Agents.ResumeWorker)

    assert html_response(get(log_in_user(build_conn(), good), "/approvals"), 200) =~
             "private invoice"

    {:ok, inbox, _} = live(log_in_user(build_conn(), good), path)

    assert render_submit(form(inbox, "article[data-kind=approval] form"), %{"action" => "approve"}) =~
             "Decision recorded"

    assert [job] = Oban.Testing.all_enqueued(repo: Repo, worker: Agents.ResumeWorker)
    assert :ok = Oban.Testing.perform_job(Agents.ResumeWorker, job.args, repo: Repo)
    assert {:ok, %{status: :completed}} = Continuation.get(store, row.id)
  end

  defp eventually(check, attempts \\ 200)
  defp eventually(check, 0), do: check.()

  defp eventually(check, attempts) do
    if check.() do
      true
    else
      Process.sleep(10)
      eventually(check, attempts - 1)
    end
  end
end
