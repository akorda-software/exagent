defmodule ExAgent.Coordination.WebhookTest do
  use ExUnit.Case, async: false
  import ExUnit.CaptureLog
  alias ExAgent.Coordination.{Signal, Webhook}
  alias ExAgent.Test.MCPHTTPServer, as: Server

  setup do
    server = start_supervised!({Server, owner: self()})

    signal =
      Signal.new!("payment.ready", %{"amount" => 17},
        id: "order-17",
        source: "/orders",
        subject: "€ 10%"
      )

    %{server: server, url: Server.url(server), signal: signal}
  end

  test "each status and ambiguous connection outcome makes exactly one POST", ctx do
    for {response, expected} <- [
          {{202, [], ""}, {:ok, %{id: "order-17", http_status: 202}}},
          {{422, [], "private rejection"}, {:error, {:http_status, 422}}},
          {{503, [], ""}, {:error, {:http_status, 503}}},
          {{307, [{"location", ctx.url <> "/redirect"}], ""}, {:error, {:http_status, 307}}},
          {:disconnect, {:error, :unconfirmed}},
          {:hold, {:error, :unconfirmed}}
        ] do
      before = length(Server.journal(ctx.server))
      Server.handler(ctx.server, fn _ -> response end)
      assert Webhook.deliver(ctx.signal, ctx.url, timeout: 350) == expected
      assert length(Server.journal(ctx.server)) == before + 1
      request = List.last(Server.journal(ctx.server))
      assert request.method == "POST"
      assert request.path == "/mcp"
      assert request.json == ctx.signal.data
      assert request.headers["ce-id"] == ctx.signal.id
      assert request.headers["ce-specversion"] == "1.0"
      assert request.headers["ce-subject"] == "%E2%82%AC%2010%25"
      assert request.headers["content-type"] == "application/json"
    end
  end

  test "connection refusal is known to precede the send", ctx do
    :ok = stop_supervised(Server)
    assert {:error, {:not_sent, :connection_failed}} = Webhook.deliver(ctx.signal, ctx.url, [])
    assert {:error, {:not_sent, :invalid_endpoint}} = Webhook.deliver(ctx.signal, "/relative", [])
  end

  test "authenticated incoming structured and binary requests cover routing, freshness and body",
       ctx do
    secret = "local-fixture-signing-key"

    for mode <- [:binary, :structured] do
      assert {:ok, _} = Webhook.deliver(ctx.signal, ctx.url, mode: mode, secret: secret)
      %{headers: headers, body: body} = List.last(Server.journal(ctx.server))
      assert :ok = Webhook.verify(%{req_headers: Map.to_list(headers)}, body, secret)

      if mode == :structured do
        assert headers["content-type"] == "application/cloudevents+json"
        assert {:ok, signal} = Signal.from_cloudevent(body)
        assert signal == ctx.signal
      end

      assert {:error, :invalid_signature} = Webhook.verify(headers, body <> " ", secret)

      assert {:error, :invalid_signature} =
               Webhook.verify(Map.put(headers, "ce-id", "other"), body, secret)

      assert {:error, :invalid_signature} =
               Webhook.verify(
                 Map.put(headers, "x-exagent-signature", String.duplicate("0", 64)),
                 body,
                 secret
               )

      assert {:error, :invalid_signature} =
               Webhook.verify([{"Ce-Id", "other"} | Map.to_list(headers)], body, secret)

      timestamp = String.to_integer(headers["x-exagent-timestamp"])

      assert {:error, :invalid_signature} =
               Webhook.verify(headers, body, secret, now: timestamp + 301)

      assert {:error, :invalid_signature} =
               Webhook.verify(headers, body, secret, now: timestamp - 301)
    end
  end

  def collect(name, measures, metadata, pid), do: send(pid, {:event, name, measures, metadata})

  test "verifies a SHA256 vector independently generated with Python hmac" do
    headers = [
      {"X-Exagent-Timestamp", "1777777777"},
      {"Content-Type", "application/json"},
      {"Ce-Id", "example"},
      {"X-Exagent-Signature", "db58674eddbf661995789cfec45ae35b29274261121bc0fd3e29e64f2322def8"}
    ]

    assert :ok = Webhook.verify(headers, "{}", "fixture", now: 1_777_777_777, tolerance: 0)
    map = Map.new(headers, fn {k, v} -> {k, [v]} end)
    assert :ok = Webhook.verify(map, "{}", "fixture", now: 1_777_777_777)

    assert {:error, :invalid_signature} =
             Webhook.verify(Map.put(map, "Ce-Id", ["a", "b"]), "{}", "fixture",
               now: 1_777_777_777
             )
  end

  test "the deadline also covers a stalled TLS handshake before any HTTP upload", ctx do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(listener)
    started = System.monotonic_time(:millisecond)

    assert {:error, {:not_sent, reason}} =
             Webhook.deliver(ctx.signal, "https://127.0.0.1:#{port}/", timeout: 200)

    assert reason in [:timeout, :connection_failed]
    assert System.monotonic_time(:millisecond) - started < 1_000
    :gen_tcp.close(listener)
  end

  test "logs, errors and telemetry omit credentials, signature, URL path and body", ctx do
    secret = "secret-marker-w5"
    auth = "Bearer auth-marker-w5"
    server = ctx.server
    Server.handler(server, fn _ -> {403, [], secret} end)
    ref = make_ref()

    :ok =
      :telemetry.attach_many(
        ref,
        [[:exagent, :webhook, :deliver], [:finch, :request, :start]],
        &__MODULE__.collect/4,
        self()
      )

    on_exit(fn -> :telemetry.detach(ref) end)

    log =
      capture_log(fn ->
        assert {:error, {:http_status, 403}} =
                 Webhook.deliver(ctx.signal, ctx.url <> "?private-path",
                   secret: secret,
                   authorization: auth
                 )
      end)

    refute log =~ secret
    refute log =~ auth

    exception =
      assert_raise ArgumentError, fn ->
        Webhook.deliver(ctx.signal, ctx.url, authorization: auth <> "\r")
      end

    refute Exception.message(exception) =~ auth
    assert_receive {:event, [:exagent, :webhook, :deliver], %{duration: duration}, meta}
    assert duration >= 0
    assert meta == %{host: "127.0.0.1", outcome: :http_status, http_status: 403}
    refute_received {:event, [:finch, :request, :start], _, _}
    assert [%{headers: %{"authorization" => ^auth}}] = Server.journal(server)
  end
end
