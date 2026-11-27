defmodule ExAgent.DashboardInspectorTest do
  use ExUnit.Case, async: false
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias ExAgent.{Continuation, Coordination, Eval, Message, Permissions, Server, Store, Tool}
  alias ExAgent.DashboardTest.InspectorFixture
  alias ExAgent.Message.{Part, Request, Response, Usage}
  alias ExAgent.Models.Test
  alias ExAgent.Server.Snapshot

  @endpoint ExAgent.DashboardTest.Endpoint
  @dom "#exagent-inspector"
  @prompt "private-inspector-prompt"
  @args "private-inspector-args"
  @result "private-inspector-result"
  @answer "private-inspector-answer"
  @provider_id "private-inspector-provider-id"
  @operator "operator-42"
  @action "exagent_inspector_action"

  setup tags do
    ns = "inspect-" <> Base.url_encode64(:crypto.strong_rand_bytes(9), padding: false)

    {store, durability} =
      if tags[:postgres] do
        {{Store.Postgres, {InspectorFixture.Repo, table: InspectorFixture.table()}}, :durable}
      else
        start_supervised!({Store.ETS, name: __MODULE__.Store})
        {{Store.ETS, __MODULE__.Store}, :ephemeral}
      end

    Application.put_env(:exagent_dashboard, :inspector_test_store, store)
    Application.put_env(:exagent_dashboard, :inspector_test_namespaces, [ns])
    Application.put_env(:exagent_dashboard, :inspector_test_pid, self())

    on_exit(fn ->
      for key <- [
            :inspector_test_store,
            :inspector_test_namespaces,
            :inspector_test_pid,
            :inspector_test_capture_target,
            :inspector_test_redaction_failure
          ],
          do: Application.delete_env(:exagent_dashboard, key)
    end)

    %{conn: build_conn(), ns: ns, store: InspectorFixture.scope(ns), durability: durability}
  end

  test("the mounted inspector follows a C7 run in ETS", ctx, do: assert_c7_journey(ctx))

  @tag :postgres
  test("the mounted inspector follows a C7 run in PostgreSQL", ctx, do: assert_c7_journey(ctx))

  @tag :tmp_dir
  test("forks and exports an authorized C7 run in ETS", ctx, do: assert_actions_journey(ctx))

  @tag :postgres
  @tag :tmp_dir
  test("forks and exports an authorized C7 run in PostgreSQL", ctx,
    do: assert_actions_journey(ctx)
  )

  test "a saved timeline can fork before an unconfirmed effect, and excludes every later cut",
       ctx do
    id = "snapshot"
    answer = Message.new_response([%Part.Text{content: @answer}], finish_reason: :stop)

    uncertain = %Part.ToolReturn{
      tool_call_id: @provider_id,
      tool_name: "write_effect",
      content: nil,
      status: :unknown
    }

    history = [
      Message.new_request([%Part.User{content: @prompt}], run_id: "earlier-turn"),
      answer,
      Message.new_request([%Part.User{content: @prompt}], run_id: "uncertain-turn"),
      call("write_effect", %{"value" => @args}),
      Message.new_request([uncertain]),
      answer,
      Message.new_request([%Part.User{content: @prompt}], run_id: "later-turn"),
      answer
    ]

    snapshot = Snapshot.new(agent_id: id, history: history, revision: 1)
    assert :ok = Store.save_agent_snapshot(ctx.store, snapshot)
    {:ok, view, _} = action_view(ctx, nav: "saved")
    html = inspect_row(view, id)
    assert_no_private(html)
    assert html =~ "uncertain-turn"
    assert html =~ "later-turn"
    assert length(:binary.matches(html, "Fork after this turn")) == 1
    refute has_element?(view, action_selector(), "Save as Eval case")
    html = click_action(view, "Fork after this turn")

    assert_receive {:authorize, @operator, :fork, %{run_id: "earlier-turn", destination_id: dest}}
    assert html =~ "Created conversation #{dest}."
    assert {:ok, branch} = Store.load_agent_snapshot(ctx.store, dest)
    assert {:ok, [%Request{run_id: "earlier-turn"}, %Response{}]} = Snapshot.messages(branch)
    assert {:ok, unchanged} = Store.load_agent_snapshot(ctx.store, id)
    assert Snapshot.serialize(unchanged) == Snapshot.serialize(snapshot)
  end

  @tag :tmp_dir
  test "a disabled action, an unauthorized operator and a revoked namespace cannot mutate", ctx do
    id = "forbidden"
    agent = ExAgent.new(model: %Test{script: [@answer]})
    owner = owner(ctx, id, agent, continuation(ctx.durability))
    assert {:ok, _} = Server.chat(owner, @prompt)
    capture_target(agent, ctx.tmp_dir)

    {:ok, outsider, _} = action_view(ctx, operator: "outsider")
    inspect_row(outsider, id)
    token = action_token(outsider, "Save as Eval case")

    {:ok, disabled, _} = live(ctx.conn, "/dashboard/inspector?nav=continuations")
    inspect_row(disabled, id)
    refute has_element?(disabled, action_selector())
    render_click(disabled, @action, %{"token" => token, "actor" => @operator})
    refute_received {:authorize, _, _, _}

    render_click(outsider, @action, %{"token" => token, "actor" => @operator})
    html = await_feedback(outsider)
    assert html =~ "Access denied for this inspector action."
    assert_receive {:authorize, "outsider", :export, %{id: ^id}}
    refute html =~ "private authorization detail"

    {:ok, view, _} = action_view(ctx)
    inspect_row(view, id)
    Application.put_env(:exagent_dashboard, :inspector_test_namespaces, [])
    html = click_action(view, "Fork after this turn")
    assert html =~ "Access denied for this inspector action."
    refute_received {:authorize, _, _, _}

    start_supervised!({Store.ETS, name: __MODULE__.OtherStore})
    Application.put_env(:exagent_dashboard, :inspector_test_namespaces, [ctx.ns])

    Application.put_env(
      :exagent_dashboard,
      :inspector_test_store,
      {Store.ETS, __MODULE__.OtherStore}
    )

    assert click_action(view, "Fork after this turn") =~
             "The selected run, turn or Store changed."

    refute_received {:authorize, _, _, _}

    assert File.ls!(ctx.tmp_dir) == []
    assert {:ok, %{items: []}} = Store.list_agent_headers(ctx.store)
    assert {:ok, %{items: []}} = Store.list_agent_headers(InspectorFixture.scope(ctx.ns))
  end

  @tag :tmp_dir
  test "a click on an old C7 run cannot export the replacement run", ctx do
    id = "stale-action"
    agent = ExAgent.new(model: %Test{script: [@answer, "replacement answer"]})
    owner = owner(ctx, id, agent, continuation(ctx.durability))
    assert {:ok, %{run_id: first}} = Server.chat(owner, @prompt)
    capture_target(agent, ctx.tmp_dir)
    {:ok, view, _} = action_view(ctx)
    inspect_row(view, id)
    token = action_token(view, "Save as Eval case")

    assert {:ok, %{run_id: second}} = Server.chat(owner, "replacement prompt")
    render_click(view, @action, %{"token" => token, "run_id" => second, "id" => id})
    assert await_feedback(view) =~ "The selected run, turn or Store changed."
    assert_receive {:authorize, @operator, :export, %{id: ^id, run_id: ^first}}
    assert File.ls!(ctx.tmp_dir) == []
  end

  @tag :tmp_dir
  test "Eval redaction failure leaves no bundle and keeps the private diagnostic out of HTML",
       ctx do
    id = "failed-redaction"
    agent = ExAgent.new(model: %Test{script: [@answer]})
    owner = owner(ctx, id, agent, continuation(ctx.durability))
    assert {:ok, _} = Server.chat(owner, @prompt)
    capture_target(agent, ctx.tmp_dir)
    Application.put_env(:exagent_dashboard, :inspector_test_redaction_failure, true)
    {:ok, view, _} = action_view(ctx)
    inspect_row(view, id)
    html = click_action(view, "Save as Eval case")
    assert html =~ "Eval redaction failed."
    assert_no_private(html)
    refute html =~ "private redaction exception"
    assert File.ls!(ctx.tmp_dir) == []
  end

  test "the journal omits or redacts the retained prompt, arguments, result and answer", ctx do
    id = "completed-run"
    tool = effect_tool(fn _, _ -> @result end)

    agent =
      ExAgent.new(
        model: %Test{script: [call(tool.name, %{"value" => @args}), @answer]},
        tools: [tool]
      )

    owner = owner(ctx, id, agent, continuation(ctx.durability))

    assert {:ok, %{status: :succeeded}} = Server.chat(owner, @prompt)
    assert :ok = stop_supervised(id)

    assert {:ok, plain_run} = Continuation.get(ctx.store, id)
    refute Map.has_key?(plain_run, :timeline)
    assert {:ok, %{timeline: timeline}} = Continuation.get(ctx.store, id, timeline: true)
    assert timeline.history == []
    assert_no_private(inspect(timeline))

    assert_raise ArgumentError, ~r/:timeline/, fn ->
      Continuation.get(ctx.store, id, timeline: {:redact, fn _, value -> value end})
    end

    {:ok, plain, _} = live(ctx.conn, "/dashboard/inspector?nav=continuations")
    html = inspect_row(plain, id)
    assert_no_private(html)
    refute has_element?(plain, "#exagent-inspector-history")

    {:ok, redacted, _} = live(ctx.conn, "/dashboard/inspector_redacted?nav=continuations")
    html = inspect_row(redacted, id)
    assert_no_private(html)
    assert html =~ "&lt;span&gt;filtered history&lt;/span&gt;"
    assert html =~ "filtered args"
    assert html =~ "Redaction failed"
    refute html =~ "private redaction exception"
    refute has_element?(redacted, "#exagent-inspector-history span")
  end

  test "an undeclared tool name is hidden even when the journal retained the refusal", ctx do
    id = "undeclared-tool"
    marker = "private-requested-tool-name"
    tool = effect_tool(fn _, _ -> flunk("the declared tool was not requested") end)
    model = %Test{script: [call(marker, %{"value" => @args}), @answer]}
    owner = owner(ctx, id, ExAgent.new(model: model, tools: [tool]), continuation(ctx.durability))

    assert {:ok, %{status: :succeeded}} = Server.chat(owner, @prompt)
    {:ok, view, _} = live(ctx.conn, "/dashboard/inspector?nav=continuations")
    html = inspect_row(view, id)
    assert html =~ "unknown_tool"
    refute html =~ marker
    assert_no_private(html)
  end

  test "the live timeline uses recent events and saved conversations remain inspectable after stop",
       ctx do
    id = "live-and-saved"

    rejection =
      Test.stream([], {:error, %ExAgent.RequestError{provider: :test, reason: :context_overflow}})

    agent =
      ExAgent.new(
        model: %Test{script: [@answer, rejection, @answer]},
        context_overflow:
          {ExAgent.Compaction.Summary,
           threshold_tokens: 0, keep_recent: 0, summarize: fn _ -> "Short summary" end}
      )

    owner = owner(ctx, id, agent, nil)

    assert {:ok, _} = Server.chat(owner, String.duplicate("Earlier conversation. ", 80))
    assert {:ok, %{run_id: run_id}} = Server.chat(owner, @prompt, request_id: "display-request")
    pid = owner |> :erlang.pid_to_list() |> List.to_string() |> URI.encode_www_form()
    {:ok, view, _} = live(ctx.conn, "/dashboard/inspector_redacted?entry=#{pid}")

    html = view |> element("button", "Inspect live runs") |> render_click()
    assert html =~ "Live run timeline"
    assert html =~ "Turn started"
    assert html =~ "Model response observed"
    assert html =~ "Context compacted"
    assert html =~ "Estimated tokens saved"
    assert html =~ "Turn finished"
    assert html =~ run_id
    assert html =~ "display-request"
    assert html =~ "filtered history"
    assert_no_private(html)

    assert :ok = stop_supervised(id)
    {:ok, saved, _} = live(ctx.conn, "/dashboard/inspector_redacted?nav=saved")
    html = inspect_row(saved, id)
    assert html =~ "Conversation timeline"
    assert has_element?(saved, "#{@dom} li[data-kind=turn]", "Turn")
    assert has_element?(saved, "#{@dom} li[data-kind=model]", "Model response")
    assert html =~ "filtered history"
    assert_no_private(html)
  end

  test "inspector opt-in and namespace authorization are enforced on click and refresh", ctx do
    id = "authorized-only"
    agent = ExAgent.new(model: %Test{script: [@answer]})
    owner = owner(ctx, id, agent, nil)
    assert {:ok, _} = Server.chat(owner, @prompt)

    {:ok, disabled, _} = live(ctx.conn, "/dashboard/inspector_disabled?nav=saved")
    refute has_element?(disabled, "[phx-click=exagent_inspect]")
    render_click(disabled, "exagent_inspect", %{"id" => id})
    refute has_element?(disabled, @dom)

    {:ok, view, _} = live(ctx.conn, "/dashboard/inspector_redacted?nav=saved")
    assert inspect_row(view, id) =~ "filtered history"

    Application.put_env(:exagent_dashboard, :inspector_test_namespaces, [])
    send(view.pid, :refresh)

    assert has_element?(
             view,
             "#exagent-inspector-error",
             "This namespace is unavailable for inspection."
           )

    refute render(view) =~ "filtered history"
    refute has_element?(view, "#{@dom} li")

    Application.put_env(:exagent_dashboard, :inspector_test_namespaces, [ctx.ns])
    {:ok, stale, _} = live(ctx.conn, "/dashboard/inspector_redacted?nav=saved")
    Application.put_env(:exagent_dashboard, :inspector_test_namespaces, [])
    html = inspect_row(stale, id)
    assert html =~ "This namespace is unavailable for inspection."
    refute html =~ "filtered history"
  end

  test "refresh keeps a selected C7 run pinned to the opened run ID", ctx do
    id = "successive-runs"
    agent = ExAgent.new(model: %Test{script: [@answer, "second-turn-answer"]})
    owner = owner(ctx, id, agent, continuation(ctx.durability))
    assert {:ok, %{run_id: first}} = Server.chat(owner, @prompt)
    {:ok, view, _} = live(ctx.conn, "/dashboard/inspector?nav=continuations")
    assert inspect_row(view, id) =~ first

    assert {:ok, %{run_id: second}} = Server.chat(owner, "second-turn")
    send(view.pid, :refresh)
    refute render(view) =~ first
    refute render(view) =~ second
    assert has_element?(view, "#exagent-inspector-error", "The selected run changed")
    assert inspect_row(view, id) =~ second
  end

  defp assert_c7_journey(ctx) do
    parent = self()
    id = "approved-write"

    tool =
      effect_tool(fn _, _ ->
        send(parent, :performed)
        {:unknown, @result}
      end)

    child = ExAgent.new(model: %Test{script: ["child " <> @answer]})
    delegate = Coordination.delegation_tool(child, name: "delegate", continuation: refs("child"))

    known_attempt = %{
      call(delegate.name, %{"prompt" => @prompt})
      | usage: %Usage{input_tokens: 7, output_tokens: 3}
    }

    model = %Test{script: [known_attempt, call(tool.name, %{"value" => @args}), @answer]}
    agent = ExAgent.new(model: model, tools: [delegate, tool])
    owner = owner(ctx, id, agent, continuation(ctx.durability))
    permissions = Permissions.new!(default: :allow, rules: [{tool.name, :ask}])
    price = ExAgent.CostGuard.estimator(%{input_per_1k_cents: 1_000, output_per_1k_cents: 1_000})
    opts = [permissions: permissions, estimate_cost: price]

    assert {:ok, %{status: :paused, run_id: run_id}} = Server.chat(owner, @prompt, opts)
    assert {:ok, [review]} = Continuation.pending(ctx.store, id)
    {:ok, view, _} = action_view(ctx)
    html = inspect_row(view, id)
    assert html =~ run_id
    assert html =~ "Child run"
    assert html =~ "Model attempt"
    assert html =~ review.permission_rule
    assert html =~ review.call_ref
    assert html =~ "≥ 7"
    assert html =~ "≥ 10.0000¢"
    assert html =~ "Reported (model)"
    assert html =~ "Unknown"
    assert_no_private(html)
    assert has_element?(view, "#{@dom} li[data-kind=approval]", "pending")
    refute has_element?(view, action_selector())
    refute_received :performed

    assert {:ok, %{continuation: approved}} =
             Server.decide(owner, review, :approve, actor: :reviewer, authorize: &authorize/3)

    assert {:error, _} = Server.resume(owner, approved, opts)
    assert_received :performed
    assert :ok = stop_supervised(id)
    assert {:ok, %{status: :uncertain} = before} = Continuation.get(ctx.store, id)
    effect = Enum.find(before.effects, &(&1.kind == :tool and &1.tool_name == tool.name))

    send(view.pid, :refresh)
    assert has_element?(view, "#{@dom} li[data-kind=tool]", "Outcome unconfirmed")
    refute has_element?(view, action_selector())
    assert has_element?(view, "#{@dom} li[data-kind=approval]", "reviewer-42")
    refute has_element?(view, "#{@dom} li[data-kind=reconciliation]")

    admin = [
      record_id: before.record_id,
      revision: before.revision,
      operation_id: "review-tool-outcome",
      actor: :reconciler,
      authorize: &authorize/3
    ]

    assert {:ok, _} =
             Continuation.reconcile(
               ctx.store,
               id,
               effect.effect_id,
               %{"status" => "succeeded", "data" => @result},
               admin
             )

    assert {:ok, after_reconcile} = Continuation.get(ctx.store, id)
    send(view.pid, :refresh)
    assert has_element?(view, "#{@dom} li[data-kind=tool]", "Confirmed · succeeded")
    assert has_element?(view, "#{@dom} li[data-kind=reconciliation]", "Reconciled")
    assert has_element?(view, "#{@dom} li[data-kind=reconciliation]", "operator-17")
    refute has_element?(view, "#{@dom} li[data-kind=tool]", "Outcome unconfirmed")
    assert_no_private(render(view))
    refute_received :performed
    assert {:ok, ^after_reconcile} = Continuation.get(ctx.store, id)
  end

  defp assert_actions_journey(ctx) do
    id = "settled-write"
    parent = self()

    tool =
      effect_tool(fn _, args ->
        send(parent, {:effect, args})
        @result
      end)

    model = %Test{script: [call(tool.name, %{"value" => @args}), @answer]}
    agent = ExAgent.new(model: model, tools: [tool])
    owner = owner(ctx, id, agent, continuation(ctx.durability))
    assert {:ok, %{run_id: run_id}} = Server.chat(owner, @prompt)
    assert_receive {:effect, %{"value" => @args}}
    assert :ok = stop_supervised(id)

    assert {:ok, %{record_id: record_id, revision: revision} = original} =
             Continuation.get(ctx.store, id)

    original_bytes = journal_bytes(ctx.durability, record_id)
    capture_target(agent, ctx.tmp_dir)
    {:ok, view, _} = action_view(ctx)
    assert_no_private(inspect_row(view, id))
    refute has_element?(view, "#exagent-inspector-history")

    html = click_action(view, "Fork after this turn")

    assert_receive {:authorize, @operator, :fork,
                    %{
                      namespace: ns,
                      id: ^id,
                      run_id: ^run_id,
                      revision: ^revision,
                      record_id: ^record_id,
                      destination_id: dest
                    }}

    assert ns == ctx.ns
    assert html =~ "Created conversation #{dest}."
    assert_no_private(html)
    assert {:ok, branch} = Store.load_agent_snapshot(ctx.store, dest)
    assert branch.metadata["forked_from"] == %{"id" => id, "turn_ref" => run_id}
    assert {:ok, history} = Snapshot.messages(branch)

    assert Enum.any?(
             history,
             &match?(%Request{parts: [%Part.ToolReturn{status: :succeeded}]}, &1)
           )

    assert {:error, :legacy_snapshot} = Continuation.get(ctx.store, dest)

    assert click_action(view, "Fork after this turn") =~
             "The destination conversation already exists."

    assert_receive {:authorize, @operator, :fork, %{destination_id: ^dest}}

    html = click_action(view, "Save as Eval case")
    assert html =~ "Saved the redacted Eval case and cassette."
    assert_receive {:authorize, @operator, :export, %{id: ^id, run_id: ^run_id}}
    assert_no_private(html)
    refute html =~ ctx.tmp_dir

    assert [case_path] = Path.wildcard(Path.join(ctx.tmp_dir, "**/case.json"))
    assert [fixture_path] = Path.wildcard(Path.join(ctx.tmp_dir, "**/fixture.json"))
    case_bytes = File.read!(case_path)
    assert_no_private(case_bytes)
    assert_no_private(File.read!(fixture_path))
    assert {:ok, entry} = case_bytes |> Jason.decode!() |> Eval.Case.from_map()
    assert entry.input == "safe prompt"

    report =
      Eval.run(agent, [entry],
        fixtures: [dir: ctx.tmp_dir],
        evaluators: [Eval.equals()]
      )

    assert %{passed: 1, errors: 0} = report.summary
    refute_received {:effect, _}
    assert {:ok, ^original} = Continuation.get(ctx.store, id)
    assert journal_bytes(ctx.durability, record_id) == original_bytes
  end

  # Read the source document bytes through each test-owned backend.
  defp journal_bytes(:ephemeral, record_id) do
    [bytes] =
      for {{:agent, _}, bytes, _} <- :ets.tab2list(__MODULE__.Store),
          Jason.decode!(bytes)["record_id"] == record_id,
          do: bytes

    bytes
  end

  defp journal_bytes(:durable, record_id) do
    %{rows: [[bytes]]} =
      InspectorFixture.Repo.query!(
        "SELECT data FROM #{InspectorFixture.table()} " <>
          "WHERE key LIKE 'agent:%' AND data::jsonb ->> 'record_id' = $1",
        [record_id]
      )

    bytes
  end

  defp capture_target(agent, dir) do
    Application.put_env(
      :exagent_dashboard,
      :inspector_test_capture_target,
      {:ok, agent, suite: "incident", name: "settled-run", expected: "safe answer", dir: dir}
    )
  end

  defp action_view(ctx, opts \\ []) do
    operator = Keyword.get(opts, :operator, @operator)
    nav = Keyword.get(opts, :nav, "continuations")
    conn = Plug.Test.init_test_session(ctx.conn, %{"test_operator" => operator})
    live(conn, "/dashboard/inspector_actions?nav=#{nav}")
  end

  defp action_selector, do: ~s(button[phx-click="#{@action}"])

  defp action_token(view, label) do
    html = view |> element(action_selector(), label) |> render()
    [_, token] = Regex.run(~r/phx-value-token="([^"]+)"/, html)
    token
  end

  defp click_action(view, label) do
    view |> element(action_selector(), label) |> render_click()
    await_feedback(view)
  end

  defp await_feedback(view, deadline \\ System.monotonic_time(:millisecond) + 3_000) do
    html = render(view)

    if html =~ ~s(id="exagent-inspector-feedback") do
      html
    else
      assert System.monotonic_time(:millisecond) < deadline, "inspector action did not settle"
      Process.sleep(10)
      await_feedback(view, deadline)
    end
  end

  defp authorize(:reviewer, :approve, _), do: {:ok, "reviewer-42"}
  defp authorize(:reconciler, :reconcile, _), do: {:ok, "operator-17"}

  defp owner(ctx, id, agent, config) do
    opts = [
      agent: agent,
      agent_id: id,
      namespace: ctx.ns,
      store: ctx.store,
      event_buffer: [max_events: 64, max_bytes: 131_072]
    ]

    opts = if config, do: Keyword.put(opts, :continuation, config), else: opts
    start_supervised!({Server, opts}, id: id)
  end

  defp effect_tool(call) do
    Tool.new(
      name: "write_effect",
      effect: :write,
      call: call,
      parameters_json_schema: %{"type" => "object"}
    )
  end

  defp call(tool, args) do
    %Response{
      finish_reason: :tool_calls,
      parts: [%Part.ToolCall{tool_name: tool, tool_call_id: @provider_id, args: args}]
    }
  end

  defp continuation(durability) do
    Map.merge(
      refs("root"),
      %{durability: durability, expires_at: nil, lease_ms: 60_000, active_time_limit_ms: 30_000}
    )
  end

  defp refs(id) do
    ref = %{"id" => id, "version" => "1"}

    %{
      definition: ref,
      model_ref: ref,
      policy: ref,
      model_codec: %{
        dump: fn model -> {:ok, %{"index" => model.index}} end,
        load: fn model, %{"index" => index} -> {:ok, %{model | index: index}} end
      }
    }
  end

  defp inspect_row(view, id),
    do:
      view
      |> element(~s(button[phx-click="exagent_inspect"][phx-value-id="#{id}"]))
      |> render_click()

  defp assert_no_private(html) do
    for marker <- [@prompt, @args, @result, @answer, @provider_id], do: refute(html =~ marker)
  end
end
