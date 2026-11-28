Code.require_file("../continuation_integrations/job_dispatch.ex", __DIR__)

defmodule ApprovalDemo.Repo do
  use Ecto.Repo, otp_app: :approval_demo, adapter: Ecto.Adapters.Postgres
end

defmodule ApprovalDemo.Migration do
  use Ecto.Migration

  def up do
    Oban.Migration.up()
    create(table(:published_notes), do: add(:title, :text, null: false))
    create(table(:customer_notices), do: add(:audience, :text, null: false))
    # The outside translation desk: the deferring tool queues its work here.
    create(table(:translation_requests), do: add(:language, :text, null: false))

    create table(:agent_replies, primary_key: false) do
      add(:review, :text, primary_key: true)
      add(:text, :text, null: false)
    end
  end
end

defmodule ApprovalDemo.ExAgentMigration do
  use Ecto.Migration

  def up, do: ExAgent.Migration.up(version: 1)
  def down, do: ExAgent.Migration.down(version: 0)
end

defmodule ApprovalDemo.Worker do
  use Oban.Worker, queue: :reviews
  alias ApprovalDemo.Repo
  alias ExAgent.{Models.Test, Store, Tool}
  alias ExAgent.Message.Part.{ToolCall, ToolReturn}

  def store, do: Store.scoped({Store.Postgres, Repo}, "local-review")
  def id, do: "release-note"

  # The trusted tools. Editing a call or supplying a result passes the same one.
  def tools do
    [
      tool("publish", ["title"], true, fn %{"title" => title} ->
        Repo.query!("INSERT INTO published_notes (title) VALUES ($1)", [title])
        {:ok, ~s(Published "#{title}")}
      end),
      tool("notify", ["audience"], true, fn %{"audience" => audience} ->
        Repo.query!("INSERT INTO customer_notices (audience) VALUES ($1)", [audience])
        {:ok, "Notified #{audience}"}
      end),
      # Hands the text to the desk and pauses the run until its result is
      # supplied. This callable does not run again for the call.
      tool("translate", ["text", "language"], false, fn %{"language" => language} ->
        sql = "INSERT INTO translation_requests (language) VALUES ($1) RETURNING id"
        %{rows: [[request]]} = Repo.query!(sql, [language])
        {:defer, %{"request_id" => request}}
      end)
    ]
  end

  def tool(name), do: Enum.find(tools(), &(&1.name == name))

  defp tool(name, fields, approval?, call) do
    Tool.new(
      name: name,
      requires_approval: approval?,
      takes_ctx: false,
      call: call,
      parameters_json_schema: %{
        "type" => "object",
        "properties" => Map.new(fields, &{&1, %{"type" => "string", "minLength" => 1}}),
        "required" => fields,
        "additionalProperties" => false
      }
    )
  end

  @impl true
  def perform(%Oban.Job{}) do
    calls = [
      {"publish", %{"title" => "Our release notes"}},
      {"notify", %{"audience" => "all customers"}},
      {"translate", %{"text" => "Our release notes", "language" => "Spanish"}}
    ]

    # A scripted model, never a provider: one batch, then a reply built from
    # the tool results it receives.
    model = %Test{
      script: [
        {:tool_calls,
         for(
           {name, args} <- calls,
           do: %ToolCall{tool_call_id: name, tool_name: name, args: args}
         )},
        fn messages, _ ->
          for(%ToolReturn{} = r <- ExAgent.Message.parts(messages), do: r)
          |> Enum.map_join("; ", &"#{&1.tool_name} #{&1.status}: #{text(&1.content)}")
        end
      ]
    }

    agent = ExAgent.new(model: model, tools: tools())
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

    result = ExAgent.Examples.ContinuationJob.dispatch(agent, "Publish the release notes", config)

    # A copy for the page. A crash before this insert loses only the copy.
    with {:ok, %ExAgent.Result{status: :succeeded, output: reply}} <- result do
      sql = "INSERT INTO agent_replies VALUES ($1, $2) ON CONFLICT DO NOTHING"
      Repo.query!(sql, [id(), reply])
    end

    Phoenix.PubSub.broadcast(ApprovalDemo.Bus, "review", :refresh)

    case result do
      {:ok, _} -> :ok
      {:error, :attempt_in_progress} -> {:snooze, 2}
      {:error, _reason} -> {:cancel, :host_recovery_required}
    end
  end

  defp text(content) when is_binary(content), do: content
  defp text(content), do: Jason.encode!(content)
end

defmodule ApprovalDemo.Reviews do
  # What the page's buttons do. The self-test calls these same functions.
  alias ApprovalDemo.{Repo, Worker}
  alias ExAgent.Continuation
  alias ExAgent.Continuation.{ApprovalRequest, DeferredCall}

  def deliver, do: Oban.insert!(Worker.new(%{}))

  def snapshot do
    {status, items, effects} =
      case Continuation.get(Worker.store(), Worker.id()) do
        {:error, :not_found} ->
          {:new, [], []}

        {:ok, run} ->
          {:ok, items} = Continuation.pending(Worker.store(), Worker.id())
          {run.status, items, Enum.filter(run.effects, &(&1.kind == :tool))}
      end

    %{
      status: status,
      items: items,
      effects: effects,
      published: column("SELECT title FROM published_notes ORDER BY id"),
      notices: column("SELECT audience FROM customer_notices ORDER BY id"),
      translations: column("SELECT language FROM translation_requests ORDER BY id"),
      reply: List.first(column("SELECT text FROM agent_replies"))
    }
  end

  # The form's fields become the decision. The item is the one this reviewer
  # was shown, kept in trusted server state.
  def submit(%ApprovalRequest{} = request, "approve", params) do
    args = Map.get(params, "args", %{})
    decision = if args == request.args, do: :approve, else: {:approve, args: args}
    commit(request, &Continuation.decide(Worker.store(), request, decision, &1))
  end

  def submit(%ApprovalRequest{} = request, "deny", params) do
    decision =
      case String.trim(Map.get(params, "message", "")) do
        "" -> :deny
        message -> {:deny, message: message}
      end

    commit(request, &Continuation.decide(Worker.store(), request, decision, &1))
  end

  def submit(%DeferredCall{} = call, "supply", %{"result" => result}) do
    commit(call, &Continuation.supply_result(Worker.store(), call, {:succeeded, result}, &1))
  end

  def submit(_item, _action, _params), do: {:error, :unsupported_action}

  # The write and the Oban wake-up commit in one database transaction.
  defp commit(item, write) do
    reviewer = [
      actor: :local_reviewer,
      authorize: &authorize/3,
      tool: Worker.tool(item.tool_name)
    ]

    result =
      Repo.transaction(fn ->
        case write.(reviewer) do
          {:ok, reply} ->
            if reply.continuation, do: Oban.insert!(Worker.new(%{}))
            reply

          {:error, reason} ->
            Repo.rollback(reason)
        end
      end)

    Phoenix.PubSub.broadcast(ApprovalDemo.Bus, "review", :refresh)
    result
  end

  # Single-user localhost demo. A deployed app resolves its authenticated actor.
  defp authorize(:local_reviewer, _operation, _target), do: {:ok, "local-reviewer"}

  defp column(sql), do: Enum.map(Repo.query!(sql, []).rows, &hd/1)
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
  alias ApprovalDemo.Reviews
  alias ExAgent.Continuation.{ApprovalRequest, DeferredCall}

  def mount(_, _, socket) do
    if connected?(socket), do: Phoenix.PubSub.subscribe(ApprovalDemo.Bus, "review")
    {:ok, refresh(assign(socket, :message, nil))}
  end

  def handle_info(:refresh, socket), do: {:noreply, refresh(socket)}

  def handle_event("deliver", _, socket) do
    Reviews.deliver()
    {:noreply, assign(socket, :message, "Queued")}
  end

  def handle_event(action, %{"item" => key} = params, socket)
      when action in ["approve", "deny", "supply"] do
    message =
      case Enum.find(socket.assigns.items, &(&1.operation_id == key)) do
        nil -> "Refresh and review again"
        item -> item |> Reviews.submit(action, params) |> describe()
      end

    {:noreply, refresh(assign(socket, :message, message))}
  end

  defp describe({:ok, %{continuation: nil, pending: open}}) when open > 0,
    do: "Recorded. Still open: #{open}"

  defp describe({:ok, %{continuation: nil, status: status}}), do: "Recorded. The run is #{status}"
  defp describe({:ok, _}), do: "Recorded. The worker resumes the run"

  defp describe({:error, {:invalid_args, _}}),
    do: "Those arguments do not fit the tool's schema. Nothing was recorded"

  defp describe({:error, reason}),
    do: "Not recorded (#{inspect(reason)}). Refresh and review again"

  defp refresh(socket), do: assign(socket, Reviews.snapshot())

  def render(assigns) do
    ~H"""
    <main>
      <h1>Release note review</h1>
      <p>Status: <strong id="status">{@status}</strong></p>
      <p>Published notes: <strong id="published">{length(@published)}</strong> {Enum.join(@published, ", ")}</p>
      <p>Customer notices: <strong id="notices">{length(@notices)}</strong></p>
      <p>Translation requests: <strong id="translations">{length(@translations)}</strong></p>
      <button :if={@status in [:new, :completed]} phx-click="deliver">
        {if @status == :new, do: "Start review", else: "Deliver the job again"}
      </button>
      <section :for={item <- @items}><.item item={item} /></section>
      <p :if={@reply}>Agent reply: <q id="reply">{@reply}</q></p>
      <ul :if={@effects != []}>
        <li :for={e <- @effects}>
          {e.tool_name}: {e.status}<span :if={e.args_source}>, arguments from the {e.args_source}</span>
        </li>
      </ul>
      <p role="status">{@message}</p>
    </main>
    """
  end

  defp item(%{item: %ApprovalRequest{}} = assigns) do
    ~H"""
    <h2>{@item.tool_name} needs approval</h2>
    <form phx-submit="approve">
      <input type="hidden" name="item" value={@item.operation_id} />
      <label :for={{key, value} <- @item.args}>
        {key} <input name={"args[#{key}]"} value={value} readonly={:edit not in @item.decisions} />
      </label>
      <button>Approve</button>
    </form>
    <form phx-submit="deny">
      <input type="hidden" name="item" value={@item.operation_id} />
      <input name="message" placeholder="Message for the agent (optional)" />
      <button>Deny</button>
    </form>
    """
  end

  defp item(%{item: %DeferredCall{}} = assigns) do
    ~H"""
    <h2>{@item.tool_name} waits for translation request {@item.meta["request_id"]}</h2>
    <p>{@item.args["language"]}: {@item.args["text"]}</p>
    <form phx-submit="supply">
      <input type="hidden" name="item" value={@item.operation_id} />
      <input name="result" placeholder="Translated text" required />
      <button>Supply result</button>
    </form>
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

  def port, do: String.to_integer(System.get_env("EXAGENT_DEMO_PORT", "4100"))

  def start do
    port = port()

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
    Ecto.Migrator.up(Repo, 1, ApprovalDemo.Migration)
    Ecto.Migrator.up(Repo, 2, ApprovalDemo.ExAgentMigration)

    children = [
      {Phoenix.PubSub, name: ApprovalDemo.Bus},
      {Oban, repo: Repo, queues: [reviews: 1]},
      Endpoint
    ]

    {:ok, _} = Supervisor.start_link(children, strategy: :one_for_one)
    IO.puts("Open http://127.0.0.1:#{port}")
  end
end
