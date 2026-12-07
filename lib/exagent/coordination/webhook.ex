defmodule ExAgent.Coordination.Webhook do
  @moduledoc stability: :candidate
  @moduledoc """
  Delivers a `ExAgent.Coordination.Signal` as one CloudEvents 1.0 HTTP/1 POST
  under a single finite deadline, with optional HMAC-SHA256 signing and
  receiver verification.

  **Stability — Candidate.**

      {:ok, receipt} =
        ExAgent.Coordination.Webhook.deliver(signal, "https://hooks.example/events",
          secret: signing_secret,
          timeout: 5_000
        )

  Run delivery in an actor job or a durable write tool. The receiver can use
  the signal ID (binary mode header `ce-id`) for idempotency. A missing reply
  after upload may mean the receiver already acted — reconcile `:unconfirmed`
  by signal ID. See [Deliver a webhook from a job](signals.md#deliver-a-webhook-from-a-job).
  """
  alias ExAgent.{CallTimeout, Options, RuntimeTask}
  alias ExAgent.Coordination.Signal
  alias ExAgent.HTTP.Direct

  @deliver_options [:secret, :authorization, timeout: 5_000, mode: :binary, max_bytes: 1_048_576]
  @verify_options [:now, tolerance: 300]
  @timestamp "x-exagent-timestamp"
  @signature "x-exagent-signature"

  @type receipt :: %{id: String.t(), http_status: 200..299}
  @type failure ::
          :unconfirmed
          | {:http_status, 300..599}
          | {:not_sent,
             :connection_failed | :timeout | :invalid_endpoint | Signal.cloudevent_error()}

  @doc """
  POST a CloudEvents 1.0 envelope. The default `:binary` mode sends context in
  `ce-*` headers and JSON data in the body. `mode: :structured` sends the
  complete JSON envelope as `application/cloudevents+json`. Supply `:secret`
  for HMAC and `:authorization` for the HTTP Authorization field. The default
  timeout is 5,000 ms and the default envelope budget is 1 MiB.

  2xx returns a receipt. 3xx through 5xx return the status. A pre-upload
  failure returns `{:not_sent, reason}`. A transport failure once sending
  could have started returns `:unconfirmed`. Each error uses an `:error` tuple.
  """
  @doc validated_options: {@deliver_options, []}
  @spec deliver(Signal.t(), String.t(), keyword()) :: {:ok, receipt()} | {:error, failure()}
  def deliver(signal, endpoint, opts \\ []) do
    opts = Options.validate!(opts, "Webhook.deliver", @deliver_options)
    check!(opts[:timeout] in 1..4_294_967_295, :timeout, "a positive timeout in milliseconds")
    check!(opts[:mode] in [:binary, :structured], :mode, ":binary or :structured")

    check!(
      is_integer(opts[:max_bytes]) and opts[:max_bytes] > 0,
      :max_bytes,
      "a positive integer"
    )

    check!(is_nil(opts[:secret]) or secret?(opts[:secret]), :secret, "a nonempty binary")
    auth = opts[:authorization]

    check!(
      is_nil(auth) or (secret?(auth) and printable?(auth)),
      :authorization,
      "a printable header value"
    )

    started = System.monotonic_time()
    deadline = CallTimeout.deadline(opts[:timeout])

    {result, host} =
      case endpoint(endpoint) do
        {:ok, uri} -> {attempt(signal, uri, opts, deadline), uri.host}
        :error -> {{:error, {:not_sent, :invalid_endpoint}}, nil}
      end

    {outcome, status} =
      case result do
        {:ok, receipt} -> {:delivered, receipt.http_status}
        {:error, {:http_status, n}} -> {:http_status, n}
        {:error, {:not_sent, _}} -> {:not_sent, nil}
        {:error, :unconfirmed} -> {:unconfirmed, nil}
      end

    ExAgent.Telemetry.execute(
      [:webhook, :deliver],
      %{duration: System.monotonic_time() - started},
      %{host: host, outcome: outcome, http_status: status}
    )

    result
  end

  defp check!(condition, key, expected),
    do: Options.check!(condition, "Webhook.deliver", key, expected)

  defp secret?(value), do: is_binary(value) and byte_size(value) > 0
  defp printable?(value), do: not Regex.match?(~r/[^\x20-\x7e]/, value)

  defp endpoint(url) when is_binary(url) do
    case URI.new(url) do
      {:ok, %URI{scheme: scheme, host: host, port: port, userinfo: nil, fragment: nil} = uri}
      when scheme in ["http", "https"] and is_binary(host) and byte_size(host) in 1..253 and
             port in 1..65_535 ->
        {:ok, uri}

      _ ->
        :error
    end
  end

  defp endpoint(_), do: :error

  defp attempt(signal, uri, opts, deadline) do
    gate = Direct.new_gate()
    owner = self()
    # Task.async starts locally without queueing for a shared pool. The
    # guardian also closes the socket if the calling job exits normally.
    task =
      Task.async(fn ->
        RuntimeTask.with_owner(owner, fn ->
          try do
            post(signal, uri, opts, deadline, gate)
          rescue
            _ -> transport_failure(gate, :connection_failed)
          catch
            :exit, _ -> transport_failure(gate, :connection_failed)
          end
        end)
      end)

    case Task.yield(task, CallTimeout.remaining(deadline)) do
      {:ok, result} ->
        result

      nil ->
        result = transport_failure(gate, :timeout)
        Task.shutdown(task, :brutal_kill)
        result
    end
  end

  defp transport_failure(gate, reason) do
    if Direct.abandon(gate), do: {:error, :unconfirmed}, else: {:error, {:not_sent, reason}}
  end

  defp post(signal, uri, opts, deadline, gate) do
    case Signal.to_cloudevent(signal, max_bytes: opts[:max_bytes]) do
      {:ok, event} ->
        {body, headers} = wire(event, opts[:mode])
        headers = sign(headers, body, opts[:secret])

        headers =
          if opts[:authorization],
            do: [{"authorization", opts[:authorization]} | headers],
            else: headers

        request =
          Req.Request.new(
            method: :post,
            url: uri,
            headers: headers,
            body: body,
            adapter: __MODULE__.Adapter,
            options: [deadline: deadline, gate: gate]
          )

        case Req.Request.run_request(request) do
          {_, %Req.Response{status: n}} when n in 200..299 ->
            {:ok, %{id: signal.id, http_status: n}}

          {_, %Req.Response{status: n}} ->
            {:error, {:http_status, n}}

          _ ->
            transport_failure(gate, :connection_failed)
        end

      {:error, reason} ->
        {:error, {:not_sent, reason}}
    end
  end

  defp wire(event, :structured),
    do: {Jason.encode!(event), [{"content-type", "application/cloudevents+json"}]}

  defp wire(event, :binary) do
    headers =
      for {k, v} <- Map.drop(event, ["data", "datacontenttype"]) do
        {"ce-" <> k, URI.encode(to_string(v), &(&1 in 33..126 and &1 not in [?", ?%]))}
      end

    {Jason.encode!(event["data"]), [{"content-type", event["datacontenttype"]} | headers]}
  end

  defp sign(headers, _, nil), do: headers

  defp sign(headers, body, secret) do
    ts = Integer.to_string(System.system_time(:second))
    digest = mac(secret, ts, headers, body) |> Base.encode16(case: :lower)
    [{@timestamp, ts}, {@signature, digest} | headers]
  end

  @doc """
  Verifies a signed raw request before decoding its body. Accepts a Plug
  connection or a list/map of HTTP header pairs. Uses HMAC-SHA256 and constant
  time MAC comparison. `:now` overrides current Unix seconds for verification.
  The absolute timestamp tolerance is 300 seconds by default. See the
  [signals guide](signals.md#verify-an-incoming-structured-webhook) for the
  canonical bytes and receiver deduplication.
  """
  @doc validated_options: {@verify_options, []}
  @spec verify(map() | list(), binary(), binary(), keyword()) ::
          :ok | {:error, :invalid_signature}
  def verify(conn_or_headers, body, secret, opts \\ []) do
    opts = Options.validate!(opts, "Webhook.verify", @verify_options)
    now = Keyword.get(opts, :now, System.system_time(:second))
    tolerance = opts[:tolerance]

    for {key, v} <- [now: now, tolerance: tolerance],
        do:
          Options.check!(
            is_integer(v) and v >= 0,
            "Webhook.verify",
            key,
            "nonnegative Unix seconds"
          )

    with true <- is_binary(body) and secret?(secret),
         {:ok, headers} <- signed_headers(conn_or_headers),
         %{@signature => hex, @timestamp => ts, "content-type" => _} <- headers,
         true <- byte_size(hex) == 64 and byte_size(ts) in 1..12,
         {seconds, ""} <- Integer.parse(ts),
         true <- Integer.to_string(seconds) == ts and abs(now - seconds) <= tolerance,
         {:ok, sig} <- Base.decode16(hex, case: :lower),
         true <-
           :crypto.hash_equals(
             mac(secret, ts, Map.drop(headers, [@timestamp, @signature]), body),
             sig
           ) do
      :ok
    else
      _ -> {:error, :invalid_signature}
    end
  end

  defp signed_headers(%{req_headers: headers}), do: signed_headers(headers)

  defp signed_headers(map) when is_map(map) and not is_struct(map),
    do: signed_headers(Map.to_list(map))

  defp signed_headers(headers), do: signed_headers(headers, %{})

  defp signed_headers([], acc), do: {:ok, acc}

  defp signed_headers([{k, raw} | rest], acc) when is_binary(k) do
    name = String.downcase(k, :ascii)

    value =
      case raw do
        [one] -> one
        other -> other
      end

    cond do
      name not in [@timestamp, @signature, "content-type"] and
          not String.starts_with?(name, "ce-") ->
        signed_headers(rest, acc)

      Map.has_key?(acc, name) or not Regex.match?(~r/\A[a-z0-9-]+\z/, name) or
        not is_binary(value) or not printable?(value) ->
        :error

      true ->
        signed_headers(rest, Map.put(acc, name, value))
    end
  end

  defp signed_headers(_, _), do: :error

  defp mac(secret, timestamp, headers, body) do
    lines = headers |> Enum.sort() |> Enum.map(fn {name, value} -> [name, ":", value, "\n"] end)

    :crypto.mac(:hmac, :sha256, secret, [
      "exagent-webhook-v1\n",
      timestamp,
      "\n",
      lines,
      "\n",
      body
    ])
  end
end
