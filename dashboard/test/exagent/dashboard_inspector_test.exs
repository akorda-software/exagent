defmodule ExAgent.DashboardInspectorTest do
  use ExUnit.Case, async: false
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias ExAgent.{Continuation, Coordination, Permissions, Server, Store, Tool}
  alias ExAgent.DashboardTest.InspectorFixture
  alias ExAgent.Message.{Part, Response, Usage}
  alias ExAgent.Models.Test

  @endpoint ExAgent.DashboardTest.Endpoint
  @dom "#exagent-inspector"
  @prompt "private-inspector-prompt"
  @args "private-inspector-args"
  @result "private-inspector-result"
  @answer "private-inspector-answer"
  @provider_id "private-inspector-provider-id"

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

    on_exit(fn ->
      Application.delete_env(:exagent_dashboard, :inspector_test_store)
      Application.delete_env(:exagent_dashboard, :inspector_test_namespaces)
    end)

    %{conn: build_conn(), ns: ns, store: InspectorFixture.scope(ns), durability: durability}
  end

  test("the mounted inspector follows a C7 run in ETS", ctx, do: assert_c7_journey(ctx))

  @tag :postgres
  test("the mounted inspector follows a C7 run in PostgreSQL", ctx, do: assert_c7_journey(ctx))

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
    {:ok, view, _} = live(ctx.conn, "/dashboard/inspector?nav=continuations")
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
