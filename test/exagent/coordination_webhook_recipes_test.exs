defmodule ExAgent.Coordination.WebhookRecipesTest do
  use ExUnit.Case, async: false
  import ExUnit.CaptureLog
  alias ExAgent.{Continuation, Jobs, Store}
  alias ExAgent.Coordination.{Actors, Bus, Signal, Webhook}
  alias ExAgent.Test.{DocumentationSnippet, MCPHTTPServer}

  @guide "docs/guides/signals.md"
  @forward "### Forward a Bus subscription to Phoenix PubSub or Logger"
  @job "### Deliver a webhook from a job"

  defmodule PhoenixDouble.PubSub do
    def broadcast(subscriber, topic, message) do
      send(subscriber, {topic, message})
      :ok
    end
  end

  defmodule SendingActor do
    @behaviour ExAgent.Coordination.Actor
    def init(owner), do: owner
    def handle_signal(:deliver, directive, owner), do: {owner, [directive]}

    def handle_signal(:job_failed, result, owner) do
      send(owner, {:failed, result})
      {owner, []}
    end

    def handle_signal(_, _, owner), do: {owner, []}
  end

  defp snippet(heading, index), do: DocumentationSnippet.block(@guide, heading, index)

  setup_all do
    for heading <- [@forward, @job, "### Verify an incoming structured webhook"],
        do: DocumentationSnippet.eval(snippet(heading, 1))

    :ok
  end

  test "the PubSub and Logger subscriber recipes forward the same Bus publication" do
    bus = start_supervised!({Bus, name: __MODULE__.Bus})

    {pubsub_spec, _} =
      DocumentationSnippet.eval(
        snippet(@forward, 2),
        [bus: bus, pubsub: self()],
        "alias ExAgent.Coordination.WebhookRecipesTest.PhoenixDouble, as: Phoenix\n"
      )

    {logger_spec, _} = DocumentationSnippet.eval(snippet(@forward, 3), bus: bus)
    start_supervised!(pubsub_spec)
    logger = start_supervised!(logger_spec)

    signal =
      Signal.new!("order." <> String.duplicate("a", 100), "private payload",
        id: "private identifier",
        metadata: %{"private" => "private metadata"}
      )

    log =
      capture_log([metadata: [:signal_type, :signal_id_sha256]], fn ->
        assert {:ok, %{deliveries: [_, _]}} = Bus.publish(bus, signal)
        assert_receive {"orders", {:signal, ^signal}}
        :sys.get_state(logger)
      end)

    assert log =~ String.slice(signal.type, 0, 64)
    refute log =~ String.slice(signal.type, 0, 65)
    assert log =~ :crypto.hash(:sha256, signal.id) |> Base.encode16(case: :lower)
    refute log =~ "private"
  end

  test "an actor job and a durable write each reconcile a missing reply without a second POST" do
    server = start_supervised!({MCPHTTPServer, owner: self(), handler: fn _ -> :hold end})
    signal = Signal.new!("order.paid", %{}, id: "order-17", source: "/billing")
    bindings = [url: MCPHTTPServer.url(server), opts: [timeout: 300], signal: signal]
    {directive, _} = DocumentationSnippet.eval(snippet(@job, 2), bindings)

    rt = %Actors{
      registry: __MODULE__.Registry,
      supervisor: __MODULE__.Supervisor,
      jobs: __MODULE__.Jobs
    }

    start_supervised!({Jobs, name: rt.jobs})
    start_supervised!({Actors, rt})
    {:ok, _} = Actors.start(rt, :sender, SendingActor, self())
    {:ok, _} = Actors.call(rt, :sender, :deliver, directive)

    assert_receive {:failed,
                    %{tag: {:webhook, "order-17"}, job: %{status: :failed, error: error}}},
                   2_000

    assert inspect(error) =~ "Verify it before retrying"
    assert length(MCPHTTPServer.journal(server)) == 1

    ref = %{"id" => "deliver", "version" => "1"}

    {{:ok, agent, binding, []}, _} =
      DocumentationSnippet.eval(snippet(@job, 3), [ref: ref] ++ bindings)

    start_supervised!({Store.ETS, name: __MODULE__.Store})
    store = Store.scoped({Store.ETS, __MODULE__.Store}, "webhook")

    config =
      Map.merge(binding, %{
        id: "job",
        store: store,
        lease_ms: 5_000,
        durability: :ephemeral,
        expires_at: nil
      })

    {:ok, event} = Signal.to_cloudevent(signal)

    assert {:error, _} =
             ExAgent.run(agent, Jason.encode!(%{event: Jason.encode!(event)}),
               continuation: config
             )

    assert {:ok, %{status: :uncertain, effects: effects}} = Continuation.get(store, "job")
    assert [%{effect: :write, status: :unknown}] = Enum.filter(effects, &(&1.kind == :tool))
    assert length(MCPHTTPServer.journal(server)) == 2
  end

  test "the incoming Plug verifies the exact signed bytes before admitting the event" do
    server = start_supervised!({MCPHTTPServer, owner: self()})
    signal = Signal.new!("order.paid", %{"amount" => 1}, source: "/billing")
    secret = "local-recipe-key"

    assert {:ok, _} =
             Webhook.deliver(signal, MCPHTTPServer.url(server), mode: :structured, secret: secret)

    [request] = MCPHTTPServer.journal(server)

    options = [
      secret: secret,
      accept: fn event ->
        send(self(), {:accepted, event})
        :ok
      end
    ]

    conn = %{
      Plug.Test.conn(:post, "/events", request.body)
      | req_headers: Map.to_list(request.headers)
    }

    assert %{status: 202} = apply(MyApp.IncomingWebhook, :call, [conn, options])
    assert_received {:accepted, ^signal}

    assert %{status: 401} =
             apply(MyApp.IncomingWebhook, :call, [
               Plug.Conn.put_req_header(conn, "x-exagent-timestamp", "0"),
               options
             ])

    refute_received {:accepted, _}
  end
end
