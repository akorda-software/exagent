defmodule ExAgent.DashboardTest do
  # F2.3: the LiveDashboard page, rendered through a test endpoint.
  use ExUnit.Case, async: false

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias ExAgent.{Dashboard, Permissions, Server, Store, Tool}
  alias ExAgent.Message.{Part, Request, Response, Usage}
  alias ExAgent.DashboardTest.Continuations

  @endpoint ExAgent.DashboardTest.Endpoint
  @secret "secret-7f3a91"

  defmodule Model do
    @moduledoc false
    # Answers with the secret; a prompt starting with "hold" calls a tool
    # whose arguments carry it.
    @behaviour ExAgent.Model
    defstruct usage: %Usage{input_tokens: 3, output_tokens: 2}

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
            %Part.ToolCall{tool_name: "effect", tool_call_id: "c1", args: %{"card" => secret()}}
          ],
          else: [%Part.Text{content: "answer " <> secret()}]

      {:ok, %Response{parts: parts, usage: model.usage}, model}
    end

    defp secret, do: "secret-7f3a91"
  end

  setup do
    start_supervised!({Store.ETS, table: Continuations.table()})
    %{conn: build_conn()}
  end

  defp server(id, opts, model \\ %Model{}) do
    tool =
      Tool.new(
        name: "effect",
        parameters_json_schema: %{"type" => "object"},
        call: fn _, _ -> {:ok, "saved " <> @secret} end
      )

    opts =
      [
        agent: ExAgent.new(model: model, tools: [tool]),
        agent_id: id,
        namespace: "dash",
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
    known = server("known", [])
    unknown = server("unknown", [], %Model{usage: nil})
    for s <- [known, unknown], do: assert({:ok, _} = Server.chat(s, "hello"))

    {:ok, view, _} = live(conn, "/dashboard/exagent")
    row = view |> element("#exagent-servers tbody tr", "unknown") |> render()
    assert row =~ ~r/exagent-servers-tokens[^>]*>\s*—\s*</

    {:ok, view, _} = live(conn, "/dashboard/exagent?nav=usage")
    total = view |> element("#exagent-usage tbody tr", "All") |> render()
    assert total =~ "≥ 3" and total =~ "≥ 2"
    refute total =~ ~r/>\s*3\s*</
  end

  test "sessions and jobs have their tables and details; a stuck process shows no reply",
       %{conn: conn} do
    session = start_supervised!({ExAgent.Session, namespace: "dash", shared_state: %{v: @secret}})
    jobs = start_supervised!({ExAgent.Jobs, namespace: "dash"}, id: :jobs)
    stuck = start_supervised!({ExAgent.Jobs, namespace: "stuck"}, id: :stuck)
    {:ok, _} = ExAgent.Jobs.start(jobs, "nightly", fn -> Process.sleep(:infinity) end)

    view = open(conn, "exagent?nav=sessions", session)
    assert view |> element("#exagent-detail") |> render() =~ "Participants"
    refute render(view) =~ @secret

    :sys.suspend(stuck)

    try do
      view = open(conn, "exagent?nav=jobs", jobs)
      assert view |> element("#exagent-job-list") |> render() =~ "nightly"
      assert view |> element("#exagent-jobs tbody tr", "stuck") |> render() =~ "no reply"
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
    server = server("held", store: store, continuation: continuation())
    assert {:ok, _} = Server.chat(server, "hello " <> @secret)
    ask = Permissions.new!(default: :ask)
    assert {:ok, %{status: :paused}} = Server.chat(server, "hold " <> @secret, permissions: ask)

    view = open(conn, "exagent", server)
    view |> element("#exagent-pending button") |> render_click()
    html = render(view)
    assert html =~ "effect" and html =~ "redacted"
    assert html =~ "run_finished"
    refute html =~ @secret

    # The redaction policy is an MFA; a function is refused at init.
    assert_raise ArgumentError, ~r/not stable across nodes/, fn ->
      Dashboard.init(content: {:redact, fn _, v -> v end})
    end

    assert_raise ArgumentError, fn -> Dashboard.init(continuations: [scope: fn -> nil end]) end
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

    view
    |> form("#exagent-runs-filter", %{namespace: "dash", status: "pending"})
    |> render_change()

    assert length(ids(view)) == 2
    view |> form("#exagent-runs-filter", %{namespace: "other", status: ""}) |> render_change()
    assert ids(view) == []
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
