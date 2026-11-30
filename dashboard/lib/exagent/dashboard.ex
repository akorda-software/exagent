defmodule ExAgent.Dashboard do
  @moduledoc """
  A [Phoenix LiveDashboard](https://hexdocs.pm/phoenix_live_dashboard)
  page for the processes of ExAgent: Servers, Sessions and Jobs on the selected
  node, their current run, recent events without content, qualified usage
  and cost, pending approvals and, when configured, paged conversation
  headers or continuation runs by namespace. The candidate inspector reads
  the timeline of a selected run or conversation, including the delegation
  path and status of child Frame3 pauses. The host can enable actions
  to fork a saved turn or export a supported settled root-only C7 run to Eval.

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
      for pending arguments and opt-in inspector history. The inspector
      accepts bounded UTF-8 text or nil from the redactor. Events always
      use the content-free Runtime projection.
    * `:inspector` - candidate option. Set it to `true` to offer a run
      or conversation timeline. Enable at least one scoped inventory and
      authorize the namespace on every inspection. Defaults to `false`.
    * `:inspector_actions` - candidate option, off by default. Configure a
      host `:authorize` MFA and enable `:fork` with `true` or `:export` with
      `:target` and `:redact` MFAs. The authorization callback receives
      `socket.assigns[:exagent_operator]`, the operation and the selected
      resource. It must return `:ok` to permit the action.
    * `:spend_budget` - a host `{module, function, args}` that returns the
      authorized `ExAgent.UsageLimits.Budget` for the Usage tab. It runs on
      the dashboard node within the refresh deadline.
    * `:conversations` and `:continuations` - enable the Saved conversations
      and Continuations tabs respectively. Each takes:
      * `:scope` - `{module, function, args}` called as
        `apply(module, function, [namespace | args])`; returns the
        Store scoped to the selected namespace with `ExAgent.Store.scoped/2`.
      * `:namespaces` - `{module, function, args}` returning the namespaces the
        operator may list. It runs before every Store read.
      * `:limit` - entries per page, 1..100 (default 50).

  The inventories use `ExAgent.Store.list_agent_headers/2` and
  `ExAgent.Continuation.list_runs/2`.
  """
  use Phoenix.LiveDashboard.PageBuilder

  alias ExAgent.Dashboard.{Data, InspectorActions}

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
       inspection_target: nil,
       inspection: nil,
       inspection_offers: %{},
       inspection_work: nil,
       inspection_feedback: nil,
       usage: nil,
       spend_budget: nil
     )}
  end

  @impl true
  def handle_params(params, _url, socket) do
    %{detail: detail, page: page} = socket.assigns

    nav =
      if params["nav"] in tabs(socket.assigns.config), do: params["nav"], else: "conversations"

    socket =
      if nav == socket.assigns.nav and params["entry"] == (detail && detail.entry) and
           (is_nil(detail) or detail.node == page.node),
         do: socket,
         else: close_inspector(socket)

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

    {:noreply, socket |> load_tab() |> read_inspector()}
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
     |> close_inspector()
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
        {:noreply,
         socket
         |> close_inspector()
         |> assign(deadline: Data.deadline())
         |> read_inventory(namespace, next)}

  def handle_event(
        "exagent_inventory_first",
        _params,
        %{assigns: %{nav: nav, inventory: %{nav: nav, namespace: namespace}}} = socket
      ),
      do:
        {:noreply,
         socket
         |> close_inspector()
         |> assign(deadline: Data.deadline())
         |> read_inventory(namespace, nil)}

  def handle_event(
        "exagent_inspect",
        %{"id" => id},
        %{assigns: %{config: %{inspector: true}, nav: nav, inventory: %{nav: nav} = page}} =
          socket
      )
      when is_map_key(@store_tabs, nav) do
    socket =
      if Enum.any?(page.rows, &(&1.id == id)) do
        target = %{
          kind: @store_tabs[nav],
          namespace: page.namespace,
          id: id,
          binding: nil,
          selection: :crypto.strong_rand_bytes(16)
        }

        open_inspector(socket, target)
      else
        socket
      end

    {:noreply, socket}
  end

  def handle_event(
        "exagent_inspect_live",
        _,
        %{
          assigns: %{
            config: %{inspector: true},
            nav: "conversations",
            detail: %{info: %{kind: :server}}
          }
        } = socket
      ),
      do: {:noreply, open_inspector(socket, :live)}

  def handle_event("exagent_inspect_close", _, socket), do: {:noreply, close_inspector(socket)}

  def handle_event(
        "exagent_inspector_action",
        %{"token" => token},
        %{assigns: %{inspection: {:ok, view}, inspection_work: nil} = assigns} = socket
      )
      when is_binary(token) do
    case Enum.find(assigns.inspection_offers, fn {_, offered} -> offered == token end) do
      nil ->
        {:noreply, socket}

      offer ->
        %{config: config, inspection_target: target} = assigns
        operator = assigns[:exagent_operator]
        parent = self()

        # Let an authorized Store write or bundle publication settle if the view closes.
        {pid, ref} =
          spawn_monitor(fn ->
            result = Data.inspector_action(config, target, view.source, operator, offer)
            send(parent, {:exagent_inspector_result, self(), result})
          end)

        work = %{pid: pid, ref: ref, selection: target.selection}
        {:noreply, assign(socket, inspection_work: work, inspection_feedback: nil)}
    end
  end

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  @impl true
  def handle_info(
        {:exagent_inspector_result, pid, result},
        %{assigns: %{inspection_work: %{pid: pid, ref: ref, selection: selection}}} = socket
      ) do
    Process.demonitor(ref, [:flush])
    {:noreply, finish_inspector_action(socket, selection, InspectorActions.feedback(result))}
  end

  def handle_info(
        {:DOWN, ref, :process, pid, _},
        %{assigns: %{inspection_work: %{pid: pid, ref: ref, selection: selection}}} = socket
      ) do
    feedback = {:error, "The inspector action result could not be confirmed."}
    {:noreply, finish_inspector_action(socket, selection, feedback)}
  end

  def handle_info(_, socket), do: {:noreply, socket}

  defp tabs(config) do
    @runtime_tabs ++ for {nav, kind} <- @store_tabs, config[kind], do: nav
  end

  defp select(socket, nil), do: assign(socket, detail: nil)

  defp select(
         %{assigns: %{detail: %{entry: entry, node: node}, page: %{node: node}}} = socket,
         entry
       ),
       do: socket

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

  defp open_inspector(socket, target) do
    socket
    |> assign(inspection_target: target, inspection_feedback: nil, deadline: Data.deadline())
    |> read_inspector()
  end

  defp close_inspector(socket) do
    assign(socket,
      inspection_target: nil,
      inspection: nil,
      inspection_offers: %{},
      inspection_feedback: nil
    )
  end

  defp finish_inspector_action(socket, selection, feedback) do
    socket = assign(socket, inspection_work: nil)

    case socket.assigns do
      %{inspection_target: %{selection: ^selection}, inspection: {:ok, _}} ->
        assign(socket, inspection_feedback: feedback)

      _ ->
        socket
    end
  end

  defp read_inspector(%{assigns: %{inspection_target: nil}} = socket), do: socket

  defp read_inspector(socket) do
    %{inspection_target: target, config: config, deadline: deadline} = socket.assigns

    result =
      if target == :live,
        do: Data.inspect_live(config, socket.assigns.detail, deadline),
        else: Data.inspect_run(config, target, deadline)

    case result do
      {:ok, binding, inspection} ->
        target = if target == :live, do: target, else: %{target | binding: binding}
        selection = if target != :live, do: target.selection
        offers = InspectorActions.offers(inspection, config.inspector_actions, selection)

        assign(socket,
          inspection_target: target,
          inspection: {:ok, inspection},
          inspection_offers: offers
        )

      {:error, _} = error ->
        assign(socket, inspection: error, inspection_offers: %{}, inspection_feedback: nil)
    end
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
    <.inspector
      :if={@inspection}
      result={@inspection}
      offers={@inspection_offers}
      busy={@inspection_work != nil}
      feedback={@inspection_feedback}
    />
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
        <:col field={:cache_hit_ratio} header="Cache hit ratio" text_align="right" />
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
        inspector={@config.inspector}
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
        inspector={@config.inspector}
        columns={[id: "Id", revision: "Revision", updated_at: "Updated"]}
      />
    </div>
    <div :if={@nav == "usage"} id="exagent-tab-usage">
      <.spend_budget budget={@spend_budget} />
      <.usage usage={@usage} />
    </div>
    <.detail :if={@detail} detail={@detail} inspector={@config.inspector and @nav == "conversations"} />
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
  attr :inspector, :boolean, required: true

  defp detail(assigns) do
    ~H"""
    <div id="exagent-detail" class="mt-4">
      <h5 class="card-title">
        {detail_title(@detail)}
        <button
          :if={@inspector and match?(%{info: %{kind: :server}}, @detail)}
          type="button"
          class="btn btn-link btn-sm"
          phx-click="exagent_inspect_live"
        >
          Inspect live runs
        </button>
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
  attr :inspector, :boolean, required: true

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
      <.simple_table rows={@inventory.rows} columns={@columns}>
        <:action :let={row} :if={@inspector}>
          <button
            type="button"
            class="btn btn-link btn-sm p-0"
            phx-click="exagent_inspect"
            phx-value-id={row.id}
            aria-label={"Inspect #{row.id}"}
          >
            Inspect
          </button>
        </:action>
      </.simple_table>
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

  attr :result, :any, required: true
  attr :offers, :map, required: true
  attr :busy, :boolean, required: true
  attr :feedback, :any, required: true

  defp inspector(assigns) do
    ~H"""
    <section id="exagent-inspector" class="card my-4" aria-labelledby="exagent-inspector-heading">
      <div class="card-body">
        <div class="d-flex align-items-start justify-content-between mb-3">
          <div>
            <h5 id="exagent-inspector-heading" class="card-title mb-1">
              {if match?({:ok, _}, @result), do: elem(@result, 1).title, else: "Run inspector"}
            </h5>
            <code :if={match?({:ok, _}, @result)}>{elem(@result, 1).id}</code>
          </div>
          <button type="button" class="btn btn-link btn-sm" phx-click="exagent_inspect_close">
            Close inspector
          </button>
        </div>
        <%= case @result do %>
          <% {:error, message} -> %>
            <p id="exagent-inspector-error" class="text-danger mb-0">{message}</p>
          <% {:ok, view} -> %>
            <.inspector_facts fields={view.fields} />
            <div :if={map_size(@offers) > 0 or @feedback} class="mb-3">
              <.inspector_action token={@offers[{:fork, view.fork_point}]} busy={@busy}>
                Fork after this turn
              </.inspector_action>
              <.inspector_action token={@offers[{:export, view.export_point}]} busy={@busy}>
                Save as Eval case
              </.inspector_action>
              <p :if={@busy} class="text-muted mb-0" role="status">Working…</p>
              <p
                :if={@feedback}
                id="exagent-inspector-feedback"
                class={["mb-0", elem(@feedback, 0) == :error && "text-danger"]}
                role="status"
              >
                {elem(@feedback, 1)}
              </p>
            </div>
            <h6>{view.usage_title}</h6>
            <.inspector_facts fields={view.usage} />
            <.spend_budget budget={view.budget} />
            <p :if={view.notice} class="text-warning">{view.notice}</p>
            <div :for={group <- view.groups} class="border-top pt-3 mt-3">
              <h6>
                {group.title}
                <code :if={group.id} class="ml-1">{group.id}</code>
                <small :if={group.status} class="text-muted ml-1">{group.status}</small>
              </h6>
              <.inspector_facts fields={group.fields} />
              <p :if={group.truncated?} class="text-muted">
                Showing the last 200 retained entries in this section.
              </p>
              <p :if={group.rows == []} class="text-muted">No retained entries.</p>
              <ol :if={group.rows != []} class="list-unstyled pl-3 mb-0">
                <li :for={row <- group.rows} data-kind={row.kind} class="border-left pl-3 pb-3">
                  <div class="d-flex flex-wrap align-items-baseline">
                    <strong>{row.label}</strong>
                    <span :if={row.status} class="ml-2">{row.status}</span>
                    <time :if={row.at} datetime={row.at} class="text-muted ml-2">{row.at}</time>
                  </div>
                  <.inspector_facts fields={row.fields ++ row.usage} />
                  <.inspector_action token={@offers[{:fork, row.fork_point}]} busy={@busy}>
                    Fork after this turn
                  </.inspector_action>
                </li>
              </ol>
            </div>
            <details :if={view.history != []} class="border-top pt-3" id="exagent-inspector-history">
              <summary>Redacted history</summary>
              <div :for={item <- view.history} class="mt-2">
                <strong>{item.label}</strong>
                <pre class="text-wrap mb-1">{if item.text == :redaction_failed, do: "Redaction failed", else: item.text}</pre>
              </div>
            </details>
        <% end %>
      </div>
    </section>
    """
  end

  attr :token, :string, required: true
  attr :busy, :boolean, required: true
  slot :inner_block, required: true

  defp inspector_action(assigns) do
    ~H"""
    <button
      :if={@token}
      type="button"
      class="btn btn-outline-secondary btn-sm"
      phx-click="exagent_inspector_action"
      phx-value-token={@token}
      disabled={@busy}
    >
      {render_slot(@inner_block)}
    </button>
    """
  end

  attr :fields, :list, required: true

  defp inspector_facts(assigns) do
    ~H"""
    <dl :if={@fields != []} class="d-flex flex-wrap small mb-2">
      <div :for={{label, value} <- @fields} class="mr-4 mb-1 text-break">
        <dt class="text-muted">{label}</dt>
        <dd class="mb-0">{value}</dd>
      </div>
    </dl>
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
  slot :action

  defp simple_table(assigns) do
    ~H"""
    <div class="card tabular-card mb-4">
      <div class="card-body p-0">
        <div class="dash-table-wrapper">
          <table class="table table-hover mt-0 dash-table">
            <thead>
              <tr>
                <th :for={{_field, header} <- @columns}>{header}</th>
                <th :if={@action != []}>Details</th>
              </tr>
            </thead>
            <tbody>
              <tr :for={row <- @rows}>
                <td :for={{field, _header} <- @columns}>{to_string(Map.fetch!(row, field))}</td>
                <td :if={@action != []}>{render_slot(@action, row)}</td>
              </tr>
            </tbody>
          </table>
        </div>
      </div>
    </div>
    """
  end
end
