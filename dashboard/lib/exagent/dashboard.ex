defmodule ExAgent.Dashboard do
  @moduledoc """
  A read-only [Phoenix LiveDashboard](https://hexdocs.pm/phoenix_live_dashboard)
  page for the processes of ExAgent: Servers, Sessions and Jobs on the selected
  node, their current run, recent events without content, qualified usage
  and cost, pending approvals and, when configured, continuation runs by
  namespace.

      live_dashboard "/dashboard",
        additional_pages: [
          exagent:
            {ExAgent.Dashboard,
             continuations: [
               scope: {MyApp.Agents, :store, []},
               namespaces: {MyApp.Agents, :namespaces, []}
             ]}
        ]

  Mount the dashboard behind operator authentication: the page shows process
  state that the host would not show to its end users.

  ## Options

    * `:content` - `false` (the default) or `{:redact, {module, function, args}}`,
      passed unchanged to `ExAgent.Runtime.info/2` and `ExAgent.Runtime.pending/2`.
      Only `false` guarantees that no content leaves the process's node: a
      redactor's return value crosses the network and the page shows it. A
      function is rejected because it is not stable across nodes.
    * `:continuations` - shows the Continuations tab when given:
      * `:scope` - `{module, function, args}` called as
        `apply(module, function, [namespace | args])`; returns the
        `ExAgent.Store.Scope` to list.
      * `:namespaces` - `{module, function, args}` returning the namespaces the
        operator may list.
      * `:limit` - runs per page, 1..100 (default 50).

  The page reads only through `ExAgent.Runtime` and
  `ExAgent.Continuation.list_runs/2`. It has no actions in this version.
  """
  use Phoenix.LiveDashboard.PageBuilder

  alias ExAgent.Dashboard.Data

  @tabs ~w(conversations sessions jobs continuations usage)

  @impl true
  def init(opts), do: {:ok, Data.session!(opts), [module: ExAgent.Runtime]}

  @impl true
  def menu_link(_session, %{modules: modules}) do
    if ExAgent.Runtime in modules,
      do: {:ok, "ExAgent"},
      else: {:disabled, "ExAgent", "https://hexdocs.pm/exagent_dashboard"}
  end

  @impl true
  def mount(_params, session, socket) do
    {:ok,
     assign(socket,
       session: session,
       nav: "conversations",
       detail: nil,
       namespaces: nil,
       runs: nil,
       usage: nil
     )}
  end

  @impl true
  def handle_params(params, _url, socket) do
    nav =
      if params["nav"] in tabs(socket.assigns.session), do: params["nav"], else: "conversations"

    socket
    |> assign(nav: nav)
    |> select(params["entry"])
    |> load_tab()
    |> then(&{:noreply, &1})
  end

  @impl true
  def handle_refresh(socket) do
    %{detail: detail, session: session} = socket.assigns

    socket =
      if detail, do: assign(socket, detail: Data.read(detail, session.content)), else: socket

    {:noreply, refresh_tab(socket)}
  end

  @impl true
  def handle_event("exagent_select", %{"entry" => entry}, socket) do
    {:noreply,
     push_patch(socket, to: live_dashboard_path(socket, socket.assigns.page, entry: entry))}
  end

  def handle_event("exagent_close", _params, socket) do
    page = socket.assigns.page
    page = %{page | params: Map.delete(page.params, "entry")}
    {:noreply, push_patch(socket, to: live_dashboard_path(socket, page))}
  end

  def handle_event("exagent_pending", _params, %{assigns: %{detail: %{pid: pid}}} = socket)
      when is_pid(pid) do
    %{detail: detail, session: session} = socket.assigns
    {:noreply, assign(socket, detail: %{detail | pending: Data.pending(detail, session.content)})}
  end

  def handle_event("exagent_runs_filter", params, %{assigns: %{runs: runs}} = socket)
      when is_map(runs) do
    namespace = if params["namespace"] in socket.assigns.namespaces, do: params["namespace"]
    runs = %{runs | namespace: namespace, status: Data.status(params["status"])}
    {:noreply, socket |> assign(runs: runs) |> read_runs(nil)}
  end

  def handle_event("exagent_runs_next", _params, %{assigns: %{runs: %{next: next}}} = socket)
      when is_binary(next),
      do: {:noreply, read_runs(socket, next)}

  def handle_event("exagent_runs_first", _params, %{assigns: %{runs: runs}} = socket)
      when is_map(runs),
      do: {:noreply, read_runs(socket, nil)}

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  defp tabs(%{continuations: nil}), do: @tabs -- ["continuations"]
  defp tabs(_session), do: @tabs

  defp select(socket, nil), do: assign(socket, detail: nil)
  defp select(%{assigns: %{detail: %{entry: entry}}} = socket, entry), do: socket

  defp select(socket, entry) do
    %{page: page, session: session} = socket.assigns
    assign(socket, detail: Data.detail(entry, page.node, session.content))
  end

  defp load_tab(%{assigns: %{nav: "continuations", runs: nil}} = socket) do
    continuations = socket.assigns.session.continuations

    runs = %{namespace: nil, status: nil, after: nil, rows: [], next: nil, error: nil}

    case Data.namespaces(continuations) do
      {:ok, namespaces} ->
        socket
        |> assign(namespaces: namespaces, runs: %{runs | namespace: List.first(namespaces)})
        |> read_runs(nil)

      {:error, message} ->
        assign(socket, namespaces: [], runs: %{runs | error: message})
    end
  end

  defp load_tab(%{assigns: %{nav: "usage"}} = socket),
    do: assign(socket, usage: Data.usage(socket.assigns.page.node))

  defp load_tab(socket), do: socket

  defp refresh_tab(%{assigns: %{nav: "continuations", runs: %{} = runs}} = socket),
    do: read_runs(socket, runs.after)

  defp refresh_tab(%{assigns: %{nav: "usage"}} = socket), do: load_tab(socket)
  defp refresh_tab(socket), do: socket

  defp read_runs(%{assigns: %{runs: %{namespace: nil} = runs}} = socket, _cursor),
    do: assign(socket, runs: %{runs | rows: [], next: nil, error: nil})

  defp read_runs(socket, cursor) do
    %{runs: runs, session: session} = socket.assigns

    runs =
      case Data.runs(session.continuations, runs.namespace, runs.status, cursor) do
        {:ok, rows, next} -> %{runs | after: cursor, rows: rows, next: next, error: nil}
        {:error, message} -> %{runs | after: cursor, rows: [], next: nil, error: message}
      end

    assign(socket, runs: runs)
  end

  # Tab content renders beside the nav bar, not in its slots: the nav bar is a
  # LiveComponent that does not re-render a slot when only this page's
  # assigns change.
  @impl true
  def render(assigns) do
    ~H"""
    <.live_nav_bar id="exagent-nav" page={@page}>
      <:item name="conversations" label="Conversations"></:item>
      <:item name="sessions" label="Sessions"></:item>
      <:item name="jobs" label="Jobs"></:item>
      <:item :if={@session.continuations} name="continuations" label="Continuations"></:item>
      <:item name="usage" label="Usage"></:item>
    </.live_nav_bar>
    <div :if={@nav == "conversations"} id="exagent-tab-conversations">
      <.live_table
        id="exagent-servers"
        dom_id="exagent-servers"
        page={@page}
        title="Conversations"
        rows_name="conversations"
        row_fetcher={&Data.rows(:server, &1, &2)}
        row_attrs={&row_attrs/1}
        default_sort_by={:started_at}
      >
        <:col field={:id} header="Id" sortable={:asc} />
        <:col field={:namespace} header="Namespace" sortable={:asc} />
        <:col field={:status} header="Status" />
        <:col field={:queue} header="Queue" text_align="right" />
        <:col field={:run} header="Run" />
        <:col field={:tokens} header="Tokens" text_align="right" />
        <:col field={:cost} header="Cost" text_align="right" />
        <:col field={:history} header="History" text_align="right" />
        <:col field={:memory} header="Memory" text_align="right" />
        <:col field={:mailbox} header="Mailbox" text_align="right" />
        <:col field={:started_at} header="Started" sortable={:desc} />
      </.live_table>
    </div>
    <div :if={@nav == "sessions"} id="exagent-tab-sessions">
      <.live_table
        id="exagent-sessions"
        dom_id="exagent-sessions"
        page={@page}
        title="Sessions"
        rows_name="sessions"
        row_fetcher={&Data.rows(:session, &1, &2)}
        row_attrs={&row_attrs/1}
        default_sort_by={:started_at}
      >
        <:col field={:id} header="Id" sortable={:asc} />
        <:col field={:namespace} header="Namespace" sortable={:asc} />
        <:col field={:status} header="Status" />
        <:col field={:participants} header="Participants" text_align="right" />
        <:col field={:current} header="Current" />
        <:col field={:revision} header="Revision" text_align="right" />
        <:col field={:memory} header="Memory" text_align="right" />
        <:col field={:mailbox} header="Mailbox" text_align="right" />
        <:col field={:started_at} header="Started" sortable={:desc} />
      </.live_table>
    </div>
    <div :if={@nav == "jobs"} id="exagent-tab-jobs">
      <.live_table
        id="exagent-jobs"
        dom_id="exagent-jobs"
        page={@page}
        title="Jobs"
        rows_name="job supervisors"
        row_fetcher={&Data.rows(:jobs, &1, &2)}
        row_attrs={&row_attrs/1}
        default_sort_by={:started_at}
      >
        <:col field={:id} header="Id" sortable={:asc} />
        <:col field={:namespace} header="Namespace" sortable={:asc} />
        <:col field={:status} header="Status" />
        <:col field={:finished} header="Finished" text_align="right" />
        <:col field={:memory} header="Memory" text_align="right" />
        <:col field={:mailbox} header="Mailbox" text_align="right" />
        <:col field={:started_at} header="Started" sortable={:desc} />
      </.live_table>
    </div>
    <div :if={@nav == "continuations"} id="exagent-tab-continuations">
      <.continuations runs={@runs} namespaces={@namespaces} />
    </div>
    <div :if={@nav == "usage"} id="exagent-tab-usage">
      <.usage usage={@usage} />
    </div>
    <.detail :if={@detail} detail={@detail} />
    """
  end

  defp row_attrs(row) do
    [
      {"phx-click", "exagent_select"},
      {"phx-value-entry", row.entry},
      {"phx-page-loading", true}
    ]
  end

  attr :detail, :map, required: true

  defp detail(assigns) do
    ~H"""
    <div id="exagent-detail" class="mt-4">
      <h5 class="card-title">
        {detail_title(@detail)}
        <button type="button" class="btn btn-link btn-sm" phx-click="exagent_close">Close</button>
      </h5>
      <p :if={@detail.error} class="text-danger" id="exagent-detail-error">{@detail.error}</p>
      <.fields_card :if={@detail.info} fields={Data.fields(@detail.info)} />
      <div :if={match?(%{info: %{events: _}}, @detail)} id="exagent-events">
        <.card_title
          title="Recent events"
          hint="The last 50 events the process retains, under the page's content policy."
        />
        <p :if={@detail.lost} class="text-warning" id="exagent-events-lost">
          Events were lost: the process's buffer moved past the last one shown.
        </p>
        <.simple_table
          rows={Enum.map(Enum.reverse(@detail.events), &Data.event_row/1)}
          columns={[
            seq: "Seq",
            type: "Type",
            run_id: "Run",
            request_id: "Request",
            occurred_at: "At",
            payload: "Payload"
          ]}
        />
      </div>
      <div :if={match?(%{info: %{jobs: _}}, @detail)} id="exagent-job-list">
        <.card_title title="Jobs" />
        <.simple_table
          rows={Data.job_rows(@detail.info)}
          columns={[id: "Id", name: "Name", status: "Status", started_at: "Started"]}
        />
      </div>
      <div :if={match?(%{info: %{kind: :server}}, @detail)} id="exagent-pending">
        <button type="button" class="btn btn-primary btn-sm mb-3" phx-click="exagent_pending">
          Read pending approvals
        </button>
        <.pending pending={@detail.pending} />
      </div>
    </div>
    """
  end

  defp detail_title(%{info: %{kind: :server}}), do: "Conversation"
  defp detail_title(%{info: %{kind: :session}}), do: "Session"
  defp detail_title(%{info: %{kind: :jobs}}), do: "Jobs"
  defp detail_title(_detail), do: "Process"

  attr :pending, :any, required: true

  defp pending(%{pending: nil} = assigns), do: ~H""

  defp pending(%{pending: {:error, _}} = assigns) do
    ~H"""
    <p class="text-danger">{elem(@pending, 1)}</p>
    """
  end

  defp pending(%{pending: {:ok, []}} = assigns) do
    ~H"""
    <p>No pending approvals or deferred calls.</p>
    """
  end

  defp pending(assigns) do
    ~H"""
    <.simple_table
      rows={
        for item <- elem(@pending, 1) do
          %{
            tool: Data.show(item.tool),
            call_id: Data.show(item.call_id),
            decisions: Data.show(item.decisions),
            expires_at: Data.show(item.expires_at),
            args: Data.show(item.args)
          }
        end
      }
      columns={[
        tool: "Tool",
        call_id: "Call",
        decisions: "Decisions",
        expires_at: "Expires",
        args: "Arguments"
      ]}
    />
    """
  end

  attr :runs, :map, required: true
  attr :namespaces, :list, required: true

  defp continuations(%{runs: nil} = assigns), do: ~H""

  defp continuations(assigns) do
    ~H"""
    <div id="exagent-runs">
      <form id="exagent-runs-filter" phx-change="exagent_runs_filter" class="form-inline mb-3">
        <label for="exagent-runs-namespace" class="mr-2">Namespace</label>
        <select
          name="namespace"
          id="exagent-runs-namespace"
          class="custom-select custom-select-sm mr-3"
        >
          {Phoenix.HTML.Form.options_for_select(@namespaces, @runs.namespace)}
        </select>
        <label for="exagent-runs-status" class="mr-2">Status</label>
        <select name="status" id="exagent-runs-status" class="custom-select custom-select-sm">
          {Phoenix.HTML.Form.options_for_select(
            [{"Any", ""} | Enum.map(Data.statuses(), &{&1, &1})],
            @runs.status || ""
          )}
        </select>
      </form>
      <p :if={@runs.error} class="text-danger" id="exagent-runs-error">{@runs.error}</p>
      <.simple_table
        rows={@runs.rows}
        columns={[
          id: "Id",
          status: "Status",
          revision: "Revision",
          updated_at: "Updated",
          pending: "Pending"
        ]}
      />
      <button
        :if={@runs.after != nil}
        type="button"
        class="btn btn-link btn-sm"
        phx-click="exagent_runs_first"
      >
        First page
      </button>
      <button
        :if={@runs.next}
        type="button"
        class="btn btn-link btn-sm"
        id="exagent-runs-next"
        phx-click="exagent_runs_next"
      >
        Next page
      </button>
    </div>
    """
  end

  attr :usage, :any, required: true

  defp usage(%{usage: nil} = assigns), do: ~H""

  defp usage(%{usage: {:error, _}} = assigns) do
    ~H"""
    <p class="text-danger">{elem(@usage, 1)}</p>
    """
  end

  defp usage(assigns) do
    {:ok, rows, total, capped?} = assigns.usage

    assigns =
      assign(assigns, rows: Enum.map(rows ++ [total], &Data.show_usage_row/1), capped?: capped?)

    ~H"""
    <div id="exagent-usage">
      <.card_title
        title="Conversation usage"
        hint="Unknown usage is shown as — and never counted as zero; a sum with unknown parts is a lower bound (≥). Cost is an estimate."
      />
      <p :if={@capped?}>Only the first 500 conversations on this node are counted.</p>
      <.simple_table
        rows={@rows}
        columns={[
          namespace: "Namespace",
          count: "Conversations",
          input: "Input tokens",
          output: "Output tokens",
          cost: "Cost"
        ]}
      />
    </div>
    """
  end

  attr :rows, :list, required: true
  attr :columns, :list, required: true

  defp simple_table(assigns) do
    ~H"""
    <div class="card tabular-card mb-4">
      <div class="card-body p-0">
        <div class="dash-table-wrapper">
          <table class="table table-hover mt-0 dash-table">
            <thead>
              <tr>
                <th :for={{_field, header} <- @columns}>{header}</th>
              </tr>
            </thead>
            <tbody>
              <tr :for={row <- @rows}>
                <td :for={{field, _header} <- @columns}>{to_string(Map.fetch!(row, field))}</td>
              </tr>
            </tbody>
          </table>
        </div>
      </div>
    </div>
    """
  end
end
