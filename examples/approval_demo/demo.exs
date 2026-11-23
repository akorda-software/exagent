Code.require_file("../continuation_integrations/job_dispatch.ex", __DIR__)

defmodule ApprovalDemo.Repo do
  use Ecto.Repo, otp_app: :approval_demo, adapter: Ecto.Adapters.Postgres
end

defmodule ApprovalDemo.Migration do
  use Ecto.Migration

  def up do
    Oban.Migration.up()

    create table(:published_notes) do
      add(:title, :text, null: false)
    end
  end
end

defmodule ApprovalDemo.Worker do
  use Oban.Worker, queue: :reviews
  alias ApprovalDemo.Repo
  alias ExAgent.{Models.Test, Permissions, Store, Tool}
  alias ExAgent.Message.Part.ToolCall

  def store, do: Store.scoped({Store.Postgres, Repo}, "local-review")
  def id, do: "release-note"

  @impl true
  def perform(%Oban.Job{}) do
    tool =
      Tool.new(
        name: "publish",
        parameters_json_schema: %{
          "type" => "object",
          "properties" => %{"title" => %{"type" => "string"}},
          "required" => ["title"]
        },
        call: fn _, %{"title" => title} ->
          Repo.query!("INSERT INTO published_notes (title) VALUES ($1)", [title])
          {:ok, "Published"}
        end
      )

    model = %Test{
      script: [
        {:tool_calls,
         [
           %ToolCall{
             tool_call_id: "publish-1",
             tool_name: "publish",
             args: %{"title" => "Our release notes"}
           }
         ]},
        "Done"
      ]
    }

    agent = ExAgent.new(model: model, tools: [tool])
    ref = %{"id" => id(), "version" => "1"}

    config = %{
      store: store(),
      id: id(),
      definition: ref,
      policy: ref,
      model_ref: ref,
      durability: :durable,
      expires_at: nil,
      lease_ms: 30_000,
      model_codec: %{
        dump: fn m -> {:ok, %{"index" => m.index}} end,
        load: fn m, %{"index" => i} -> {:ok, %{m | index: i}} end
      }
    }

    result =
      ExAgent.Examples.ContinuationJob.dispatch(agent, "Publish the release notes", config,
        permissions: Permissions.new!(default: :ask)
      )

    Phoenix.PubSub.broadcast(ApprovalDemo.Bus, "review", :refresh)

    case result do
      {:ok, _} -> :ok
      {:error, :attempt_in_progress} -> {:snooze, 2}
      {:error, _reason} -> {:cancel, :host_recovery_required}
    end
  end
end

defmodule ApprovalDemo.Layout do
  use Phoenix.Component

  def root(assigns) do
    ~H"""
    <!DOCTYPE html>
    <html lang="en">
      <head>
        <title>Release note review</title>
        <meta name="csrf-token" content={Plug.CSRFProtection.get_csrf_token()} />
        <script src="/assets/phoenix/phoenix.min.js"></script>
        <script src="/assets/live/phoenix_live_view.min.js"></script>
      </head>
      <body>
        {@inner_content}
        <script>
          new LiveView.LiveSocket("/live", Phoenix.Socket, {
            params: {_csrf_token: document.querySelector("meta[name=csrf-token]").content}
          }).connect()
        </script>
      </body>
    </html>
    """
  end
end

defmodule ApprovalDemo.Review do
  use Phoenix.LiveView
  alias ApprovalDemo.{Repo, Worker}
  alias ExAgent.Continuation

  def mount(_, _, socket) do
    if connected?(socket), do: Phoenix.PubSub.subscribe(ApprovalDemo.Bus, "review")
    {:ok, refresh(assign(socket, :message, nil))}
  end

  def handle_info(:refresh, socket), do: {:noreply, refresh(socket)}

  def handle_event("dispatch", _, socket) do
    Oban.insert!(Worker.new(%{}))
    {:noreply, assign(socket, :message, "Queued")}
  end

  def handle_event(action, %{"request" => key}, socket) when action in ["approve", "deny"] do
    # Keep the operation shown to this reviewer bound to the rendered button.
    request = Enum.find(socket.assigns.requests, &(&1.operation_id == key))
    decision = if action == "approve", do: :approve, else: :deny

    result =
      Repo.transaction(fn ->
        with true <- not is_nil(request),
             {:ok, reply} <-
               Continuation.decide(Worker.store(), request, decision,
                 actor: :local_reviewer,
                 authorize: &authorize/3
               ) do
          if reply.continuation, do: Oban.insert!(Worker.new(%{}))
          :saved
        else
          _ -> Repo.rollback(:stale)
        end
      end)

    Phoenix.PubSub.broadcast(ApprovalDemo.Bus, "review", :refresh)

    message =
      if result == {:ok, :saved}, do: "Decision recorded", else: "Refresh and review again"

    {:noreply, refresh(assign(socket, :message, message))}
  end

  # Single-user localhost demo. A deployed app resolves its authenticated actor.
  defp authorize(:local_reviewer, _, _), do: {:ok, "local-reviewer"}

  defp refresh(socket) do
    {status, requests} =
      case Continuation.get(Worker.store(), Worker.id()) do
        {:error, :not_found} ->
          {:new, []}

        {:ok, %{status: status}} ->
          {:ok, requests} = Continuation.pending_approvals(Worker.store(), Worker.id())
          {status, requests}
      end

    %{rows: [[count]]} = Repo.query!("SELECT count(*) FROM published_notes", [])
    assign(socket, status: status, requests: requests, count: count)
  end

  def render(assigns) do
    ~H"""
    <main>
      <h1>Release note review</h1>
      <p>Status: <strong id="status">{@status}</strong></p>
      <p>Published notes: <strong id="count">{@count}</strong></p>
      <button :if={@status in [:new, :completed]} phx-click="dispatch">
        {if @status == :new, do: "Start review", else: "Deliver the job again"}
      </button>
      <section :for={r <- @requests}>
        <p>Requested tool: {r.tool_name} — {r.args["title"]}</p>
        <button phx-click="approve" phx-value-request={r.operation_id}>Approve</button>
        <button phx-click="deny" phx-value-request={r.operation_id}>Deny</button>
      </section>
      <p role="status">{@message}</p>
    </main>
    """
  end
end

defmodule ApprovalDemo.Router do
  use Phoenix.Router
  import Phoenix.LiveView.Router

  pipeline :browser do
    plug(:fetch_session)
    plug(:protect_from_forgery)
    plug(:put_root_layout, html: {ApprovalDemo.Layout, :root})
  end

  scope "/" do
    pipe_through(:browser)
    live("/", ApprovalDemo.Review)
  end
end

defmodule ApprovalDemo.Endpoint do
  use Phoenix.Endpoint, otp_app: :approval_demo
  @session [store: :cookie, key: "_exagent_review", signing_salt: "review-demo"]
  socket("/live", Phoenix.LiveView.Socket, websocket: [connect_info: [session: @session]])
  plug(Plug.Static, at: "/assets/phoenix", from: :phoenix, only: ["phoenix.min.js"])

  plug(Plug.Static,
    at: "/assets/live",
    from: :phoenix_live_view,
    only: ["phoenix_live_view.min.js"]
  )

  plug(Plug.Session, @session)
  plug(ApprovalDemo.Router)
end

defmodule ApprovalDemo do
  alias ApprovalDemo.{Endpoint, Repo}

  def start do
    port = String.to_integer(System.get_env("EXAGENT_DEMO_PORT", "4100"))

    Application.put_env(:approval_demo, Repo,
      database: "postgres",
      username: "demo",
      socket_dir: System.fetch_env!("EXAGENT_DEMO_SOCKET"),
      log: false
    )

    Application.put_env(:approval_demo, Endpoint,
      adapter: Bandit.PhoenixAdapter,
      server: true,
      http: [ip: {127, 0, 0, 1}, port: port],
      url: [host: "127.0.0.1", port: port],
      check_origin: ["http://127.0.0.1:#{port}"],
      secret_key_base: Base.encode64(:crypto.strong_rand_bytes(64)),
      live_view: [signing_salt: "local-review"],
      pubsub_server: ApprovalDemo.Bus
    )

    {:ok, _} = Repo.start_link()
    :ok = ExAgent.Store.Postgres.migrate(Repo)
    Ecto.Migrator.up(Repo, 1, ApprovalDemo.Migration)

    children = [
      {Phoenix.PubSub, name: ApprovalDemo.Bus},
      {Oban, repo: Repo, queues: [reviews: 1]},
      Endpoint
    ]

    {:ok, _} = Supervisor.start_link(children, strategy: :one_for_one)
    IO.puts("Open http://127.0.0.1:#{port}")
  end
end
