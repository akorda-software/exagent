defmodule ExAgent.DashboardTest do
  # F2.3: the LiveDashboard page, rendered through a test endpoint.
  use ExUnit.Case, async: false

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias ExAgent.{
    Dashboard,
    Guardrail,
    Jobs,
    Message,
    Permissions,
    Runtime,
    Server,
    Session,
    Store,
    Tool
  }

  alias ExAgent.Dashboard.Data
  alias ExAgent.Message.{Part, Request, Response, Usage}
  alias ExAgent.Models.Test
  alias ExAgent.Server.Snapshot
  alias ExAgent.DashboardTest.{Continuations, Inventory}
  alias ExAgent.UsageLimits.Budget

  @endpoint ExAgent.DashboardTest.Endpoint
  @secret "secret-7f3a91"
  @provider_id "synthetic-private-provider-call"

  defmodule Model do
    @moduledoc false
    # Answers with the secret; a prompt starting with "hold" calls a tool
    # whose arguments carry it.
    @behaviour ExAgent.Model
    defstruct usage: %Usage{input_tokens: 3, output_tokens: 2}, call_id: "c1"

    @impl true
    def model_name(_), do: "dashboard"
    @impl true
    def system(_), do: "test"
    @impl true
    def profile(_), do: %ExAgent.ModelProfile{supports_tools: true}
    @impl true
    def validate_resume(_, _, _, _), do: :ok

    @impl true
    def request(model, messages, _settings, _params) do
      prompt =
        for %Request{parts: parts} <- messages, %Part.User{content: c} <- parts, reduce: "" do
          _ -> c
        end

      parts =
        if String.starts_with?(prompt, "hold"),
          do: [
            %Part.ToolCall{
              tool_name: "effect",
              tool_call_id: model.call_id,
              args: %{"card" => secret()}
            }
          ],
          else: [%Part.Text{content: "answer " <> secret()}]

      {:ok,
       %Response{
         finish_reason: if(match?([%Part.ToolCall{}], parts), do: :tool_calls, else: :stop),
         parts: parts,
         usage: model.usage
       }, model}
    end

    defp secret, do: "secret-7f3a91"
  end

  setup do
    start_supervised!({Store.ETS, name: Continuations.table()}, id: Continuations.table())
    %{conn: build_conn()}
  end

  def budget, do: Budget.new(adapter: {Budget.ETS, __MODULE__.LocalBudget}, reservation_cents: 3)

  test "usage shows the configured account and preserves unknown charges", %{conn: conn} do
    name = __MODULE__.LocalBudget
    start_supervised!({Budget.ETS, name: name, limit_cents: 10, window_ms: :timer.hours(24)})

    assert :ok =
             Budget.ETS.reserve(
               name,
               %{id: "hold", request_id: "request", amount: 3_000_000},
               1_000
             )

    {:ok, view, _html} = live(conn, "/dashboard/exagent_runs?nav=usage")
    row = view |> element("#exagent-spend-budget tbody tr") |> render()
    assert row =~ "Partial"
    assert row =~ "10"
    assert row =~ "3"
    assert row =~ "—"

    {:ok, view, _html} = live(conn, "/dashboard/exagent?nav=usage")
    refute has_element?(view, "#exagent-spend-budget")
  end

  defp server(id, opts, model \\ %Model{}) do
    {call, opts} = Keyword.pop(opts, :tool_call, fn _, _ -> {:ok, "saved " <> @secret} end)
    {namespace, opts} = Keyword.pop(opts, :namespace, "dash")

    tool =
      Tool.new(
        name: "effect",
        parameters_json_schema: %{"type" => "object"},
        call: call
      )

    opts =
      [
        agent: ExAgent.new(model: model, tools: [tool]),
        agent_id: id,
        namespace: namespace,
        metadata: %{"card" => @secret}
      ] ++ opts

    start_supervised!({Server, opts}, id: id)
  end

  defp entry(pid), do: List.to_string(:erlang.pid_to_list(pid))

  defp open(conn, page, server) do
    {:ok, view, _html} = live(conn, "/dashboard/" <> page)
    view |> element("tr[phx-value-entry='#{entry(server)}']") |> render_click()
    assert_patch(view)
    view
  end

  test "lists a live Server and its detail follows the events", %{conn: conn} do
    server = server("chat-1", event_buffer: [max_events: 8])
    assert {:ok, _} = Server.chat(server, "hello " <> @secret)

    {:ok, view, html} = live(conn, "/dashboard/exagent")
    assert html =~ "chat-1"
    assert html =~ "dash"
    # 3 input + 2 output tokens, reported and exact.
    row = view |> element("#exagent-servers tbody tr", "chat-1") |> render()
    assert row =~ ~r/exagent-servers-tokens[^>]*>\s*5\s*</

    view |> element("tr[phx-value-entry='#{entry(server)}']") |> render_click()
    assert_patch(view)
    events = view |> element("#exagent-events") |> render()
    assert events =~ "run_started" and events =~ "run_finished"
    refute has_element?(view, "#exagent-events-lost")

    # A refresh reads only the events after the kept cursor.
    assert {:ok, _} = Server.chat(server, "again")
    send(view.pid, :refresh)
    events = view |> element("#exagent-events") |> render()
    assert length(String.split(events, "run_finished")) == 3

    # Past the buffer, the page says so and restarts from the oldest event.
    for _ <- 1..3, do: {:ok, _} = Server.chat(server, "more")
    send(view.pid, :refresh)
    assert has_element?(view, "#exagent-events-lost")

    # Unknown pids and processes that are not ExAgent's show an error.
    {:ok, view, _} = live(conn, "/dashboard/exagent?entry=#{entry(self())}")
    assert has_element?(view, "#exagent-detail-error")
    {:ok, view, _} = live(conn, "/dashboard/exagent?entry=bogus")
    assert has_element?(view, "#exagent-detail-error")
  end

  test "usage never counts an unknown as zero", %{conn: conn} do
    unknown = server("unknown", [], %Model{usage: nil})
    assert {:ok, _} = Server.chat(unknown, "hello")

    {:ok, view, _} = live(conn, "/dashboard/exagent?nav=usage")
    total = view |> element("#exagent-usage tbody tr", "All") |> render()
    assert length(Regex.scan(~r/<td>\s*—\s*<\/td>/, total)) == 4

    known = server("known", [])
    assert {:ok, _} = Server.chat(known, "hello")

    {:ok, view, _} = live(conn, "/dashboard/exagent")
    row = view |> element("tr[phx-value-entry='#{entry(unknown)}']") |> render()
    assert row =~ ~r/exagent-servers-tokens[^>]*>\s*—\s*</

    {:ok, view, _} = live(conn, "/dashboard/exagent?nav=usage")
    total = view |> element("#exagent-usage tbody tr", "All") |> render()
    assert total =~ "≥ 3" and total =~ "≥ 2"
    refute total =~ ~r/>\s*3\s*</
  end

  test "shows each conversation's cache ratio and preserves unknown coverage", %{conn: conn} do
    shares = [
      {"inclusive",
       Usage.normalized(%{
         input_tokens: 100,
         output_tokens: 5,
         cached_tokens: 25,
         input_includes_cached: true
       }), "25.0%"},
      {"exclusive",
       Usage.normalized(%{
         input_tokens: 20,
         output_tokens: 5,
         cached_tokens: 60,
         input_includes_cached: false
       }), "75.0%"},
      {"unknown-cache", %Usage{input_tokens: 100, output_tokens: 5}, "unknown"}
    ]

    for {id, usage, _} <- shares do
      pid = server(id, [], %Model{usage: usage})
      assert {:ok, _} = Server.chat(pid, "hello")
    end

    {:ok, view, html} = live(conn, "/dashboard/exagent")
    assert html =~ "Cache hit ratio"

    for {id, _, expected} <- shares do
      row = view |> element("#exagent-servers tbody tr", id) |> render()
      assert row =~ ~r/exagent-servers-cache_hit_ratio[^>]*>\s*#{Regex.escape(expected)}\s*</
    end

    {:ok, _view, totals} = live(conn, "/dashboard/exagent?nav=usage")
    refute totals =~ "Cache hit ratio"
  end

  test "usage shows mixed token provenance with complete counts", %{conn: conn} do
    for {id, usage} <- [
          {"normalized", Usage.normalized(%{input_tokens: 7, output_tokens: 3})},
          {"reported", %Usage{input_tokens: 7, output_tokens: 3}}
        ] do
      server = server(id, [], %Model{usage: usage})
      assert {:ok, _} = Server.chat(server, "check accounting")
    end

    {:ok, view, _html} = live(conn, "/dashboard/exagent?nav=usage")

    for label <- ["dash", "All"] do
      row = element(view, "#exagent-usage tbody tr", label)
      assert render(row) =~ ~r/<td>14<\/td>\s*<td>6<\/td>/
      assert render(row) =~ "Mixed (normalized / req_llm, reported / model)"
    end
  end

  test "usage refresh has one deadline across a capped sample of stalled and healthy owners" do
    agent = ExAgent.new(model: %Model{})

    for i <- 1..501 do
      start_supervised!({Server, agent: agent, agent_id: "sample-#{i}", namespace: "sample"},
        id: i
      )
    end

    {:ok, [%{pid: healthy} | stalled]} = Runtime.list(kind: :server, limit: 501)
    assert {:ok, _} = Server.chat(healthy, "check usage")
    Enum.each(stalled, &:sys.suspend(&1.pid))

    try do
      {elapsed, {:ok, rows, total, true}} = :timer.tc(fn -> Data.usage(node()) end)

      assert elapsed < 2_500_000

      assert [%{namespace: "sample", count: 500, input: {:at_least, 3}, output: {:at_least, 2}}] =
               rows

      assert %{
               namespace: "Sample",
               count: 500,
               input: {:at_least, 3},
               output: {:at_least, 2},
               cost: :unknown
             } = total

      assert total.provenance == MapSet.new([{"reported", "model"}])
    after
      Enum.each(stalled, &:sys.resume(&1.pid))
    end
  end

  test "sessions and jobs have their tables and details; a stuck process shows no reply",
       %{conn: conn} do
    participant = Session.Participant.new(id: {:private, @secret})

    session =
      start_supervised!(
        {Session, namespace: "dash", shared_state: %{v: @secret}, participants: [participant]}
      )

    assert {:ok, {:private, @secret}} = Session.start(session)
    jobs = start_supervised!({Jobs, namespace: "dash"}, id: :jobs)
    stuck = start_supervised!({Jobs, namespace: "stuck"}, id: :stuck)
    assert {:ok, %{id: job_id}} = Jobs.start(jobs, "nightly", fn -> @secret end)
    assert {:ok, %{status: :succeeded, result: @secret}} = Jobs.wait(jobs, job_id, 1_000)

    view = open(conn, "exagent?nav=sessions", session)
    assert view |> element("#exagent-detail") |> render() =~ "Participants"
    refute render(view) =~ @secret

    :sys.suspend(stuck)

    try do
      view = open(conn, "exagent?nav=jobs", jobs)
      assert view |> element("#exagent-job-list") |> render() =~ "nightly"
      assert view |> element("#exagent-jobs tbody tr", "stuck") |> render() =~ "no reply"
      refute render(view) =~ @secret
    after
      :sys.resume(stuck)
    end
  end

  test "the menu link is disabled on a node without ExAgent.Runtime" do
    {:ok, session, requirements} = Dashboard.init([])
    assert requirements == [module: ExAgent.Runtime]
    caps = %{applications: [], modules: [], processes: [], dashboard_running?: true}
    assert {:disabled, "ExAgent", _url} = Dashboard.menu_link(session, caps)
    assert {:ok, "ExAgent"} = Dashboard.menu_link(session, %{caps | modules: [ExAgent.Runtime]})
  end

  test "with content: false no message, argument or metadata text reaches the HTML", %{conn: conn} do
    store = {Store.ETS, Continuations.table()}

    call = %Part.ToolCall{
      tool_name: "effect",
      tool_call_id: @provider_id,
      args: %{"card" => @secret}
    }

    batch = {:tool_calls, [call]}
    model = %Test{script: ["answer " <> @secret, batch, batch, "done"]}

    config = %{
      continuation()
      | model_codec: %{
          dump: fn model -> {:ok, %{"index" => model.index}} end,
          load: fn model, %{"index" => index} -> {:ok, %{model | index: index}} end
        }
    }

    server = server("held", [store: store, continuation: config], model)
    assert {:ok, _} = Server.chat(server, "hello " <> @secret)
    ask = Permissions.new!(default: :ask)

    assert {:ok, %{status: :paused, run_id: run_id}} =
             Server.chat(server, "hold " <> @secret, permissions: ask)

    assert {:ok, [first]} = Server.pending(server)

    assert {:ok, %{status: :approved, continuation: approved}} =
             Server.decide(server, first, :approve,
               actor: :host,
               authorize: fn :host, :approve, _ -> {:ok, "reviewer"} end
             )

    assert {:ok, %{status: :paused, run_id: ^run_id}} =
             Server.resume(server, approved, permissions: ask)

    view = open(conn, "exagent", server)
    assert {:ok, [%{call_ref: reference}]} = Runtime.pending(server)
    refute reference == first.call_ref
    events = render(element(view, "#exagent-events"))
    assert events =~ reference and events =~ first.call_ref
    view |> element("#exagent-pending button") |> render_click()
    assert has_element?(view, "#exagent-pending td", reference)
    refute has_element?(view, "#exagent-pending td", first.call_ref)
    html = render(view)
    assert html =~ "effect" and html =~ "redacted"
    assert html =~ "run_finished"
    refute html =~ @secret
    refute html =~ @provider_id

    assert :ok = stop_supervised("held")
    view |> element("#exagent-pending button") |> render_click()
    assert view |> element("#exagent-pending") |> render() =~ "The process is unavailable."
    send(view.pid, :refresh)
    assert has_element?(view, "#exagent-detail-error", "The process is unavailable.")
    refute has_element?(view, "#exagent-pending")

    assert_raise ArgumentError, ~r/server_configuration_name/, fn ->
      Dashboard.init(content: {:redact, fn _, v -> v end})
    end

    assert_raise ArgumentError, fn -> Dashboard.init(continuations: [scope: fn -> nil end]) end
  end

  test "the signed Home session contains only references to the dashboard configuration", %{
    conn: conn
  } do
    html = conn |> get("/dashboard/home") |> html_response(200)
    assert [_, token] = Regex.run(~r/data-phx-session="([^"]+)"/, html)

    assert {:ok, %{session: %{"pages" => pages}}} =
             Phoenix.LiveView.Static.verify_token(@endpoint, token)

    assert Keyword.fetch!(pages, :exagent_saved) == {Dashboard, %{config: :saved}}
    assert Keyword.fetch!(pages, :exagent_scoped) == {Dashboard, %{config: :scoped}}
    refute inspect(pages) =~ "synthetic-redactor-option"
    refute inspect(pages) =~ "ExAgent.DashboardTest.Redactor"
  end

  test "a pending approval with a failing redactor exposes no formatter diagnostic", %{conn: conn} do
    store = Continuations.scope("dash")
    held = server("redactor-failure", store: store, continuation: continuation())

    assert {:ok, %{status: :paused}} =
             Server.chat(held, "hold", permissions: Permissions.new!(default: :ask))

    view = open(conn, "exagent_raising", held)
    view |> element("#exagent-pending button") |> render_click()
    assert has_element?(view, "#exagent-pending td", "redaction_failed")
    refute render(view) =~ @secret
    refute render(view) =~ "private formatter diagnostic"
  end

  test "an approval redactor cannot publish candidate text, metadata or typed job notices",
       %{conn: conn} do
    candidate = "rejected-stream-candidate"
    undeclared = "rejected-preview-tool-name"
    guard = Guardrail.output("deny-candidate", fn _ -> {:tripwire, nil} end)
    response = %Response{finish_reason: :stop, parts: [%Part.Text{content: candidate}]}

    script =
      Test.stream(
        [
          {:tool_call_delta, %{index: 0, name: undeclared, fragment: "{}"}},
          {:text_delta, candidate}
        ],
        {:finish, response}
      )

    server =
      start_supervised!(
        {Server,
         agent: ExAgent.new(model: %Test{script: [script]}, capabilities: [guard]),
         agent_id: "guarded",
         metadata: %{private: @secret},
         pubsub: :local}
      )

    job_id = "job-request-id"
    notice = %Part.JobNotice{job_id: job_id, tool_name: "private-notice-tool", status: :succeeded}
    key = Server.new_admission_key()

    assert :ok =
             ExAgent.PubSub.subscribe(
               {ExAgent.PubSub.Local, []},
               ExAgent.Event.agent_topic("guarded")
             )

    assert {:ok, receipt} =
             Server.send_message(server, notice,
               queue: false,
               stream_text: true,
               tool_call_deltas: true,
               request_id: job_id,
               idempotency_key: key
             )

    assert_receive {:exagent_event,
                    %ExAgent.Event{type: :text_delta, payload: %{text: ^candidate}}}

    assert_receive {:exagent_event, %ExAgent.Event{type: :run_failed, request_id: ^job_id}}
    assert {:ok, ^receipt} = Server.receipt(server, key)

    assert {:ok, ^receipt} =
             Server.send_message(server, notice,
               queue: false,
               stream_text: true,
               tool_call_deltas: true,
               request_id: job_id,
               idempotency_key: key
             )

    {:ok, %{items: items, output_guarded?: true}} =
      Server.history_page(server, projection: :visible_text)

    refute candidate in items

    view = open(conn, "exagent_saved", server)
    html = view |> element("#exagent-detail") |> render()
    assert html =~ "text_delta" and html =~ "run_failed" and html =~ job_id
    assert html =~ "tool_call_delta" and html =~ "unknown_tool"
    assert length(String.split(html, "run_started")) == 2
    refute html =~ candidate or html =~ @secret or html =~ "private-notice-tool"
    refute html =~ undeclared

    store = {Store.ETS, Continuations.table()}
    held = server("redacted-approval", store: store, continuation: continuation())

    assert {:ok, %{status: :paused}} =
             Server.chat(held, "hold", permissions: Permissions.new!(default: :ask))

    view = open(conn, "exagent_saved", held)
    view |> element("#exagent-pending button") |> render_click()
    assert has_element?(view, "#exagent-pending td", "approved-for-display")
    refute render(view) =~ @secret
  end

  test "the saved inventory pages scoped headers, including conversations without live owners",
       %{conn: conn} do
    for {namespace, id} <- [
          {"dash", "saved-a"},
          {"dash", "saved-b"},
          {"dash", "saved-c"},
          {"other", "saved-other"}
        ] do
      snapshot =
        Snapshot.new(
          agent_id: id,
          history: [Message.new_request([%Part.User{content: @secret}])],
          metadata: %{private: @secret},
          revision: 7
        )

      assert :ok = Store.save_agent_snapshot(Continuations.scope(namespace), snapshot)
    end

    {:ok, view, _} = live(conn, "/dashboard/exagent?nav=saved")
    refute has_element?(view, "#exagent-saved")

    {:ok, view, _} = live(conn, "/dashboard/exagent_saved?nav=saved")
    assert saved_ids(view) == ~w(saved-a saved-b)
    assert has_element?(view, "#exagent-saved tbody td", "7")
    refute render(view) =~ @secret
    view |> element("#exagent-saved-next") |> render_click()
    assert saved_ids(view) == ["saved-c"]
    refute has_element?(view, "#exagent-saved-next")

    send(view.pid, :refresh)
    assert saved_ids(view) == ["saved-c"]
    view |> element("#exagent-saved-first") |> render_click()
    assert saved_ids(view) == ~w(saved-a saved-b)
    view |> element("#exagent-saved-next") |> render_click()

    view |> form("#exagent-saved-filter", %{namespace: "other"}) |> render_change()
    assert saved_ids(view) == ["saved-other"]
    refute has_element?(view, "#exagent-saved-next")

    view |> form("#exagent-saved-filter", %{namespace: "wrong"}) |> render_change()

    assert has_element?(
             view,
             "#exagent-saved-error",
             "Could not resolve a Store scoped to this namespace."
           )

    assert saved_ids(view) == []

    view |> form("#exagent-saved-filter", %{namespace: "broken"}) |> render_change()
    assert has_element?(view, "#exagent-saved-error", "Could not read the selected Store page.")
    refute render(view) =~ "private-store-diagnostic"

    stop_supervised!(Continuations.table())
    view |> form("#exagent-saved-filter", %{namespace: "dash"}) |> render_change()
    assert has_element?(view, "#exagent-saved-error", "The Store is unavailable.")
  end

  test "a lost result acknowledgement and an uncertain effect stay visible for reconciliation",
       %{conn: conn} do
    test = self()

    tool = fn _, _ ->
      send(test, :effect_started)

      receive do
        :finish_effect -> {:ok, @secret}
      after
        10_000 -> {:error, :timed_out}
      end
    end

    server =
      server("uncertain-effect",
        store: {Store.ETS, Continuations.table()},
        continuation: continuation(),
        tool_call: tool
      )

    caller = Task.async(fn -> Server.chat(server, "hold", timeout: 1_000) end)
    assert_receive :effect_started, 2_000
    assert {:error, :result_unconfirmed} = Task.await(caller)

    {:ok, view, _} = live(conn, "/dashboard/exagent_runs?nav=continuations")
    assert has_element?(view, "#exagent-runs tbody td", "executing (outcome unconfirmed)")
    assert :ok = Server.abort(server)
    assert {:ok, %{status: :uncertain}} = Server.continuation(server)
    send(view.pid, :refresh)
    assert has_element?(view, "#exagent-runs tbody td", "uncertain (reconciliation required)")
    refute has_element?(view, "#exagent-runs tbody td", "executing")
    refute_received :effect_started
  end

  defp saved_ids(view) do
    html = view |> element("#exagent-saved tbody") |> render()
    Regex.scan(~r/saved-[a-z]+/, html) |> List.flatten()
  end

  test "the Continuations tab exists only when configured and pages list_runs", %{conn: conn} do
    store = {Store.ETS, Continuations.table()}
    ask = Permissions.new!(default: :ask)

    for id <- ~w(run-a run-b run-c) do
      server = server(id, store: store, continuation: continuation())
      assert {:ok, %{status: :paused}} = Server.chat(server, "hold", permissions: ask)
    end

    {:ok, _view, html} = live(conn, "/dashboard/exagent")
    refute html =~ "Continuations"
    {:ok, view, _} = live(conn, "/dashboard/exagent?nav=continuations")
    refute has_element?(view, "#exagent-runs")

    {:ok, view, html} = live(conn, "/dashboard/exagent_runs?nav=continuations")
    assert html =~ "Continuations"
    seen = ids(view)
    pages = [seen | for(_ <- 1..3, has_element?(view, "#exagent-runs-next"), do: next(view))]
    assert pages |> List.flatten() |> Enum.sort() == ~w(run-a run-b run-c)
    assert Enum.all?(pages, &(length(&1) <= 2))
    refute has_element?(view, "#exagent-runs-next")

    # A filter starts again from the first page; another namespace is empty.
    view
    |> form("#exagent-runs-filter", %{namespace: "dash", status: "completed"})
    |> render_change()

    assert ids(view) == []
    assert has_element?(view, "#exagent-runs-next")

    view
    |> form("#exagent-runs-filter", %{namespace: "dash", status: "pending"})
    |> render_change()

    assert length(ids(view)) == 2
    view |> form("#exagent-runs-filter", %{namespace: "other", status: ""}) |> render_change()
    assert ids(view) == []
  end

  describe "inventory authorization and cursor scope" do
    setup do
      put_inventory_env(Continuations.table(), ["dash", "other"])

      on_exit(fn ->
        Application.delete_env(:exagent_dashboard, :test_store)
        Application.delete_env(:exagent_dashboard, :test_namespaces)
      end)

      :ok
    end

    test "refresh clears rows and both cursors when the selected namespace is revoked", %{
      conn: conn
    } do
      runs_table = __MODULE__.Runs
      start_supervised!({Store.ETS, name: runs_table}, id: runs_table)

      for {nav, dom, table} <- [
            {"saved", "exagent-saved", Continuations.table()},
            {"continuations", "exagent-runs", runs_table}
          ] do
        put_inventory_env(table, ["dash", "other"])
        for id <- ~w(owned-a owned-b owned-c), do: save_inventory(nav, "dash", "#{nav}-#{id}")
        other_id = "#{nav}-other-namespace"
        save_inventory(nav, "other", other_id)

        {:ok, view, _} = open_inventory(conn, nav)
        view |> element("##{dom}-next") |> render_click()
        assert has_element?(view, "##{dom}-first")
        assert has_element?(view, "##{dom}-next")
        assert has_element?(view, "##{dom} tbody td", ~r/owned-/)

        put_inventory_env(table, ["other"])
        send(view.pid, :refresh)
        assert_inventory_cleared(view, dom)

        params =
          if nav == "saved", do: %{namespace: "other"}, else: %{namespace: "other", status: ""}

        view |> form("##{dom}-filter", params) |> render_change()

        # The continuation limit counts physical rows before the namespace filter.
        for _ <- 1..3,
            nav == "continuations",
            not has_element?(view, "##{dom} tbody td", other_id) do
          view |> element("##{dom}-next") |> render_click()
        end

        assert has_element?(view, "##{dom} tbody td", other_id),
               render(element(view, "##{dom}"))
      end
    end

    test "paging and filter cannot read a revoked namespace or accept browser cursors", %{
      conn: conn
    } do
      for {nav, dom} <- [{"saved", "exagent-saved"}, {"continuations", "exagent-runs"}] do
        for id <- ~w(owned-a owned-b), do: save_inventory(nav, "dash", "#{nav}-#{id}")
        save_inventory(nav, "other", "#{nav}-foreign-row")
        put_inventory_env(Continuations.table(), ["dash"])

        {:ok, view, _} =
          live(conn, "/dashboard/exagent_scoped?nav=#{nav}&namespace=other&after=fabricated")

        assert has_element?(view, "##{dom} tbody td", ~r/owned-/)
        refute has_element?(view, "##{dom} tbody td", "foreign-row")

        render_change(view, "exagent_inventory_filter", %{
          "namespace" => "other",
          "after" => "fabricated"
        })

        assert_inventory_cleared(view, dom)

        render_change(view, "exagent_inventory_filter", %{"namespace" => "dash"})
        assert has_element?(view, "##{dom}-next")
        put_inventory_env(Continuations.table(), ["other"])

        render_click(view, "exagent_inventory_next", %{"after" => "fabricated"})
        assert_inventory_cleared(view, dom)
      end
    end

    test "the next page starts at the beginning of a replacement Store", %{conn: conn} do
      replacement = __MODULE__.Replacement
      start_supervised!({Store.ETS, name: replacement}, id: replacement)

      for {nav, dom} <- [{"saved", "exagent-saved"}, {"continuations", "exagent-runs"}] do
        [before_cursor, first_original, second_original, after_cursor] = ordered_ids(nav)
        put_inventory_env(Continuations.table(), ["dash"])
        save_inventory(nav, "dash", first_original)
        save_inventory(nav, "dash", second_original)

        {:ok, view, _} = open_inventory(conn, nav)
        assert_first_cell(view, dom, first_original)
        assert has_element?(view, "##{dom}-next")

        put_inventory_env(replacement, ["dash"])
        save_inventory(nav, "dash", before_cursor)
        save_inventory(nav, "dash", after_cursor)
        view |> element("##{dom}-next") |> render_click()

        assert_first_cell(view, dom, before_cursor)
        refute has_element?(view, "##{dom}-first")
        view |> element("##{dom}-next") |> render_click()
        assert_first_cell(view, dom, after_cursor)
      end
    end
  end

  defp put_inventory_env(table, namespaces) do
    Application.put_env(:exagent_dashboard, :test_store, table)
    Application.put_env(:exagent_dashboard, :test_namespaces, namespaces)
  end

  defp open_inventory(conn, nav), do: live(conn, "/dashboard/exagent_scoped?nav=#{nav}")

  defp assert_inventory_cleared(view, dom) do
    refute has_element?(view, "##{dom} tbody td")
    refute has_element?(view, "##{dom}-first")
    refute has_element?(view, "##{dom}-next")
  end

  defp assert_first_cell(view, dom, id) do
    assert has_element?(view, "##{dom} tbody td:first-child", ~r/\A#{Regex.escape(id)}\z/)
  end

  defp ordered_ids(nav) do
    Enum.sort_by(for(suffix <- ~w(a m y z), do: "#{nav}-#{suffix}"), fn id ->
      {:ok, key} = ExAgent.RuntimeIdentity.key("dash", :agent, id)
      key
    end)
  end

  defp save_inventory("saved", namespace, id) do
    snapshot = Snapshot.new(agent_id: id, history: [], revision: 1)
    assert :ok = Store.save_agent_snapshot(Inventory.scope(namespace), snapshot)
  end

  defp save_inventory("continuations", namespace, id) do
    owner =
      server(id,
        namespace: namespace,
        store: Inventory.scope(namespace),
        continuation: continuation()
      )

    assert {:ok, %{status: :paused}} =
             Server.chat(owner, "hold", permissions: Permissions.new!(default: :ask))
  end

  defp next(view) do
    view |> element("#exagent-runs-next") |> render_click()
    ids(view)
  end

  defp ids(view) do
    html = view |> element("#exagent-runs") |> render()
    Regex.scan(~r/run-[abc]/, html) |> List.flatten() |> Enum.uniq()
  end

  defp continuation,
    do: %{
      durability: :ephemeral,
      lease_ms: 60_000,
      expires_at: nil,
      deadline_at: nil,
      active_time_limit_ms: 30_000,
      definition: %{"id" => "dashboard-agent", "version" => "1"},
      policy: %{"id" => "policy", "version" => "1"},
      model_ref: %{"id" => "test", "version" => "1"},
      model_codec: %{dump: fn _ -> {:ok, %{}} end, load: fn m, _ -> {:ok, m} end}
    }
end
