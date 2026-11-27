true = to_string(Application.spec(:exagent, :vsn)) == "2.3.0"
{:ok, chat} = OrderDesk.start_chat()
{:ok, %{output: "Order desk ready"}} = ExAgent.Server.chat(chat, "Prior order enquiry")
{:ok, %{status: :paused}} = OrderDesk.submit_review()
{:ok, %{status: :pending}} = ExAgent.Continuation.get(OrderDesk.store(), OrderDesk.review_id())
[[0]] = OrderDesk.Repo.query!("SELECT count(*) FROM released_orders").rows
