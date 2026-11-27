defmodule OrderDesk.Repo do
  use Ecto.Repo, otp_app: :order_desk, adapter: Ecto.Adapters.Postgres
end

defmodule OrderDesk.Application do
  use Application

  @impl true
  def start(_type, _args),
    do: Supervisor.start_link([OrderDesk.Repo], strategy: :one_for_one)
end

defmodule OrderDesk do
  alias ExAgent.{Continuation, Models.Test, Permissions, Server, Store, Tool}
  alias ExAgent.Message.Part.ToolCall
  alias OrderDesk.Repo

  def store_config, do: {Repo, table: "order_snapshots"}
  def store, do: Store.scoped({Store.Postgres, store_config()}, "order-desk")
  def review_id, do: "order-42"

  def start_chat do
    Server.start_link(
      agent: ExAgent.new(model: %Test{label: "Order desk ready"}),
      agent_id: "front-desk",
      namespace: "order-desk",
      store: store()
    )
  end

  def submit_review do
    ExAgent.run(review_agent(), "Release order 42", review_options())
  end

  def review_agent do
    call = %ToolCall{
      tool_name: "release_order",
      tool_call_id: "release-42",
      args: %{"order" => 42}
    }

    ExAgent.new(
      model: %Test{script: [{:tool_calls, [call]}, "Order 42 released"]},
      tools: [tool()]
    )
  end

  def tool do
    Tool.new(
      name: "release_order",
      parameters_json_schema: %{
        "type" => "object",
        "properties" => %{"order" => %{"type" => "integer"}},
        "required" => ["order"]
      },
      takes_ctx: false,
      call: fn %{"order" => order} ->
        Repo.query!("INSERT INTO released_orders (order_number) VALUES ($1)", [order])
        "released"
      end
    )
  end

  def review_options do
    [
      permissions: Permissions.new!(default: :deny, rules: [{"release_order", :ask}]),
      continuation: %{
        store: store(),
        id: review_id(),
        durability: :durable,
        expires_at: nil,
        lease_ms: 30_000,
        definition: %{"id" => "order-release", "version" => "1"},
        policy: %{"id" => "order-approval", "version" => "1"},
        model_ref: %{"id" => "test", "version" => "1"},
        model_codec: %{
          dump: fn model -> {:ok, %{"index" => model.index}} end,
          load: fn model, %{"index" => index} -> {:ok, %{model | index: index}} end
        }
      }
    ]
  end

  def approve_review do
    authorize = fn :editor, :approve, _ -> {:ok, "editor"} end
    Continuation.decide(store(), review_id(), :approve, actor: :editor, authorize: authorize)
  end

  def resume_review(reference) do
    ExAgent.resume(review_agent(), reference, review_options())
  end
end
