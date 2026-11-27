defmodule ExAgent.Dashboard do
  @moduledoc """
  A read-only [Phoenix LiveDashboard](https://hexdocs.pm/phoenix_live_dashboard)
  page for the processes of ExAgent: Servers, Sessions and Jobs on the selected
  node, their current run, recent events without content, qualified usage
  and cost, pending approvals and, when configured, paged conversation
  headers or continuation runs by namespace.

      live_dashboard "/dashboard",
        additional_pages: [exagent: {ExAgent.Dashboard, config: :operations}]

  Configure the named page on the server:

      config :exagent_dashboard, :pages,
        operations: [
          conversations: [
            scope: {MyApp.Agents, :store, []},
            namespaces: {MyApp.Agents, :namespaces, []}
          ]
        ]

  Mount the dashboard behind operator authentication: the page shows process
  state that the host would not show to its end users.

  ## Server configuration

  The browser session contains only the configuration name. Without a name,
  the page uses the default options.

    * `:content` - `false` (the default) or `{:redact, {module, function, args}}`,
      for pending approval and deferred-call arguments. The trusted redactor
      runs on the process's node and its result is visible to the operator.
      Events always use the content-free Runtime projection.
    * `:spend_budget` - a host `{module, function, args}` that returns the
      authorized `ExAgent.UsageLimits.Budget` for the Usage tab. It runs on
      the dashboard node within the refresh deadline.
    * `:conversations` and `:continuations` - enable the Saved conversations
      and Continuations tabs respectively. Each takes:
      * `:scope` - `{module, function, args}` called as
        `apply(module, function, [namespace | args])`; returns the
        `ExAgent.Store.Scope` for the selected namespace.
      * `:namespaces` - `{module, function, args}` returning the namespaces the
        operator may list. It runs before every Store read.
      * `:limit` - entries per page, 1..100 (default 50).

  The inventories use `ExAgent.Store.list_agent_headers/2` and
  `ExAgent.Continuation.list_runs/2`.
  """
  use Phoenix.LiveDashboard.PageBuilder

  alias ExAgent.Dashboard.Data

  @runtime_tabs ~w(conversations sessions jobs usage)
  @store_tabs %{"saved" => :conversations, "continuations" => :continuations}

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
       config: Data.config!(session),
       deadline: Data.deadline(),
       nav: "conversations",
       detail: nil,
       inventory: nil,
       usage: nil,
       spend_budget: nil
     )}
  end

  @impl true
  def handle_params(params, _url, socket) do
    nav =
      if params["nav"] in tabs(socket.assigns.config), do: params["nav"], else: "conversations"

    socket
    |> assign(nav: nav, deadline: Data.deadline())
    |> select(params["entry"])
    |> load_tab()
    |> then(&{:noreply, &1})
  end

  @impl true
  def handle_refresh(socket) do
    %{detail: detail} = socket.assigns
    deadline = Data.deadline()

    socket = assign(socket, deadline: deadline)
    socket = if detail, do: assign(socket, detail: Data.read(detail, deadline)), else: socket

    {:noreply, load_tab(socket)}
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

  def handle_event(
        "exagent_pending",
        _params,
        %{assigns: %{detail: %{info: %{kind: :server}}}} = socket
      ) do
    %{detail: detail, config: config} = socket.assigns
    {:noreply, assign(socket, detail: %{detail | pending: Data.pending(detail, config.content)})}
  end

  def handle_event(
        "exagent_inventory_filter",
        params,
        %{assigns: %{nav: nav, inventory: %{nav: nav} = inventory}} = socket
      ) do
    status = if nav == "continuations", do: Data.status(params["status"])

    {:noreply,
     socket
     |> assign(inventory: %{inventory | status: status}, deadline: Data.deadline())
     |> read_inventory(params["namespace"], nil)}
  end

  def handle_event(
        "exagent_inventory_next",
        _params,
        %{assigns: %{nav: nav, inventory: %{nav: nav, namespace: namespace, next: next}}} = socket
      )
      when not is_nil(next),
      do:
        {:noreply, socket |> assign(deadline: Data.deadline()) |> read_inventory(namespace, next)}

  def handle_event(
        "exagent_inventory_first",
        _params,
        %{assigns: %{nav: nav, inventory: %{nav: nav, namespace: namespace}}} = socket
      ),
      do:
        {:noreply, socket |> assign(deadline: Data.deadline()) |> read_inventory(namespace, nil)}

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  defp tabs(config) do
    @runtime_tabs ++ for {nav, kind} <- @store_tabs, config[kind], do: nav
  end

  defp select(socket, nil), do: assign(socket, detail: nil)
  defp select(%{assigns: %{detail: %{entry: entry}}} = socket, entry), do: socket

  defp select(socket, entry) do
    %{page: page, deadline: deadline} = socket.assigns
    assign(socket, detail: Data.detail(entry, page.node, deadline))
  end

  defp load_tab(
         %{assigns: %{nav: "usage", page: page, config: config, deadline: deadline}} = socket
       ) do
    assign(socket,
      usage: Data.usage(page.node, deadline),
      spend_budget: Data.spend_budget(config.spend_budget, deadline)
    )
  end

  defp load_tab(%{assigns: %{nav: nav, inventory: %{nav: nav} = inventory}} = socket) do
    namespace = inventory.namespace || if(inventory.error, do: :first)
    read_inventory(socket, namespace, inventory.after)
  end

  defp load_tab(%{assigns: %{nav: nav}} = socket) when is_map_key(@store_tabs, nav),
    do: socket |> assign(inventory: %{nav: nav, status: nil}) |> read_inventory(:first, nil)

  defp load_tab(socket), do: socket

  defp read_inventory(socket, namespace, cursor) do
    %{inventory: inventory, config: config, deadline: deadline} = socket.assigns
    kind = @store_tabs[inventory.nav]
    page = Data.inventory(kind, config[kind], namespace, inventory.status, cursor, deadline)
    assign(socket, inventory: Map.merge(inventory, page))
  end

  # Tab content renders beside the nav bar, not in its slots: the nav bar is a
  # LiveComponent that does not re-render a slot when only this page's
  # assigns change.
  @impl true
  def render(assigns) do
    ~H"""
    <.live_nav_bar id="exagent-nav" page={@page}>
      <:item name="conversations" label="Live conversations"></:item>
      <:item :if={@config.conversations} name="saved" label="Saved conversations"></:item>
      <:item name="sessions" label="Sessions"></:item>
      <:item name="jobs" label="Jobs"></:item>
      <:item :if={@config.continuations} name="continuations" label="Continuations"></:item>
      <:item name="usage" label="Usage"></:item>
    </.live_nav_bar>
    <div :if={@nav == "conversations"} id="exagent-tab-conversations">
      <.live_table
        id="exagent-servers"
        dom_id="exagent-servers"
        page={@page}
        title="Live conversations"
        rows_name="conversations"
        row_fetcher={fn params, node -> Data.rows(:server, params, node, @deadline) end}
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
        row_fetcher={fn params, node -> Data.rows(:session, params, node, @deadline) end}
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
        row_fetcher={fn params, node -> Data.rows(:jobs, params, node, @deadline) end}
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
      <.inventory
        id="exagent-runs"
        inventory={@inventory}
        columns={[
          id: "Id",
          status: "Status",
          revision: "Revision",
          updated_at: "Updated",
          pending: "Pending"
        ]}
      />
    </div>
    <div :if={@nav == "saved"} id="exagent-tab-saved">
      <.inventory
        id="exagent-saved"
        inventory={@inventory}
        columns={[id: "Id", revision: "Revision", updated_at: "Updated"]}
      />
    </div>
    <div :if={@nav == "usage"} id="exagent-tab-usage">
      <.spend_budget budget={@spend_budget} />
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
      <div :if={@detail.cursor || @detail.lost} id="exagent-events">
        <.card_title
          title="Recent events"
          hint="Up to 50 recent events with content removed."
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
            call_ref: Data.show(item.call_ref),
            decisions: Data.show(item.decisions),
            expires_at: Data.show(item.expires_at),
            args: Data.show(item.args)
          }
        end
      }
      columns={[
        tool: "Tool",
        call_ref: "Call reference",
        decisions: "Decisions",
        expires_at: "Expires",
        args: "Arguments"
      ]}
    />
    """
  end

  attr :id, :string, required: true
  attr :inventory, :map, required: true
  attr :columns, :list, required: true

  defp inventory(assigns) do
    ~H"""
    <div :if={@inventory} id={@id}>
      <form
        id={"#{@id}-filter"}
        phx-change="exagent_inventory_filter"
        class="form-inline mb-3"
      >
        <label for={"#{@id}-namespace"} class="mr-2">Namespace</label>
        <select
          name="namespace"
          id={"#{@id}-namespace"}
          class="custom-select custom-select-sm mr-3"
        >
          <option :if={is_nil(@inventory.namespace)} value="">Select a namespace</option>
          {Phoenix.HTML.Form.options_for_select(@inventory.namespaces, @inventory.namespace)}
        </select>
        <%= if @inventory.nav == "continuations" do %>
          <label for={"#{@id}-status"} class="mr-2">Status</label>
          <select name="status" id={"#{@id}-status"} class="custom-select custom-select-sm">
            {Phoenix.HTML.Form.options_for_select(
              [{"Any", ""} | Enum.map(Data.statuses(), &{&1, &1})],
              @inventory.status || ""
            )}
          </select>
        <% end %>
      </form>
      <p :if={@inventory.error} class="text-danger" id={"#{@id}-error"}>{@inventory.error}</p>
      <.simple_table rows={@inventory.rows} columns={@columns} />
      <button
        :if={@inventory.after != nil}
        type="button"
        class="btn btn-link btn-sm"
        id={"#{@id}-first"}
        phx-click="exagent_inventory_first"
      >
        First page
      </button>
      <button
        :if={@inventory.next}
        type="button"
        class="btn btn-link btn-sm"
        id={"#{@id}-next"}
        phx-click="exagent_inventory_next"
      >
        Next page
      </button>
    </div>
    """
  end

  attr :budget, :any, required: true

  defp spend_budget(%{budget: nil} = assigns), do: ~H""

  defp spend_budget(%{budget: {:error, _}} = assigns) do
    ~H"""
    <p class="text-danger" id="exagent-spend-budget">{elem(@budget, 1)}</p>
    """
  end

  defp spend_budget(assigns) do
    ~H"""
    <div id="exagent-spend-budget">
      <.card_title title="Spend budget" />
      <.simple_table
        rows={[elem(@budget, 1)]}
        columns={[
          window: "Window start",
          limit: "Limit (¢)",
          charged: "Charged (¢)",
          held: "Held (¢)",
          coverage: "Coverage"
        ]}
      />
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
        hint="Unknown usage appears as —. A sum with unknown parts is a lower bound (≥). Cost is an estimate."
      />
      <p :if={@capped?}>This sample covers 500 live conversations on the selected node.</p>
      <.simple_table
        rows={@rows}
        columns={[
          namespace: "Namespace",
          count: "Conversations",
          input: "Input tokens",
          output: "Output tokens",
          provenance: "Token provenance",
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
