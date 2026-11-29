defmodule ExAgent.MCP.Client do
  @moduledoc stability: :stable
  @moduledoc api_struct: :internal,
             candidate_variants: [
               :authorization_required,
               :mcp_catalogue_drift,
               :mcp_catalogue_unverified,
               :mcp_tool_not_pinned
             ]
  @moduledoc """
  A client for [Model Context Protocol](https://modelcontextprotocol.io) servers
  over **stdio** or opt-in **Streamable HTTP**, exposing tools as `ExAgent.Tool`s.

  **Stability — Stable.**

  For HTTP use `transport: :streamable_http, url: url` with either
  `:headers_provider` or an application-owned HTTP1-only `:finch` pool. Allow
  at least two pooled connections if the peer sends requests during legacy SSE.
  By default HTTP probes MCP `2026-07-28` with `server/discover` and uses
  `initialize` when the peer speaks an earlier Streamable HTTP revision.
  Pass `:protocol_version` to pin a revision. HTTP never follows redirects
  or resumes a stream. Configure transport limits on `start_link/1`.
  After a session404, `reconnect/1` explicitly starts a new handshake. No tool
  request is replayed. Direct `call_tool/3` is transport IO, not runtime approval.
  Generated tools use the normal validation and permission boundary. Persisted
  continuation requires explicit trusted endpoint/principal references through
  `:continuation_binding`; ordinary tools work without those references.

  The candidate HTTP authorization challenge maps a 401 or 403 with a Bearer challenge to
  `{:error, {:authorization_required, challenge}}`. See
  `t:authorization_challenge/0` for the fields supplied by the peer.
  The host discovers the authorization server, obtains a token and updates
  the source read by `:headers_provider`. It can then retry the rejected
  operation once. The client makes no OAuth requests or automatic retries.
  An unconfirmed tool outcome must be reconciled before another invocation.
  An HTTP denial with no valid Bearer challenge returns `:unauthorized` or
  `:forbidden` as before.

  An MCP server is an external process that speaks JSON-RPC 2.0 over stdin/stdout
  (e.g. `npx -y @modelcontextprotocol/server-filesystem ./`). This client spawns
  it, performs the `initialize` handshake, lists its tools, and turns each into an
  `ExAgent.Tool` whose execution forwards a `tools/call` back to the server.

  ## Example

  `chat_model` is an explicitly configured `ExAgent.Models.ReqLLM` instance with
  credentials and the qualified tool profile (see the README recipe).

      # 1) start the server + handshake
      {:ok, client} =
        ExAgent.MCP.Client.start_link(
          command: System.find_executable("npx") || raise("npx not found on PATH"),
          args: ["-y", "@modelcontextprotocol/server-filesystem", "./data"]
        )

      # 2) discover its tools as ExAgent tools
      {:ok, tools} = ExAgent.MCP.Client.tools(client)

      # 3) use them like any ExAgent tool
      agent = ExAgent.new(model: chat_model, tools: tools)
      ExAgent.run(agent, "list the files")

  ## Concurrency and request ownership

  A client owns one transport. Requests are sent independently and can execute
  concurrently on the remote server; the GenServer does not serialize remote
  tool effects. Each pending request has a deadline and monitors its caller.
  A pending tool timeout returns `{:error, {:result_unconfirmed, :timeout}}`.
  Caller death drops the local request.
  Neither proves that a remote tool stopped or rolled back, and neither triggers
  replay. Requests beyond `:max_pending` return `{:error, :busy}` before sending.

  Incoming newline-delimited frames are limited by `:max_frame_bytes`. An oversized
  frame closes the transport, fails remaining pending requests, and leaves the
  client not ready. Complete responses preceding that frame are processed first,
  independently of transport chunk boundaries. These bounds limit pending state
  and individual frames, not the BEAM mailbox or aggregate traffic from a push
  transport.

  ## Testing seam

  The transport is pluggable: pass `transport: {send_fun, ref}` (mostly for
  tests) to inject a fake transport instead of spawning a real process. The
  client receives data as messages shaped `{ref, {:data, binary}}`.
  `send_fun` must return promptly: it runs in the client process, so a blocking
  callback delays deadlines and other client operations. `{:error, reason}`,
  `false`, exceptions and throws/exits indicate an unconfirmed send; other return
  values (including the value returned by `send/2`) retain their existing meaning.
  """

  use GenServer

  alias ExAgent.ServerCall
  alias ExAgent.MCP.{Binding, CatalogueCache, Trace}

  alias ExAgent.MCP.Client.{Catalogue, Config, HTTPRequests, Requests, Stdio, Tasks, ToolCall}
  alias ExAgent.MCP.StreamableHTTP, as: HTTP

  @defaults Config.defaults()
  @task_methods ~w(tasks/get tasks/cancel)

  defstruct transport_ref: nil,
            parent: nil,
            send_fun: nil,
            id: 0,
            # id => %{from, method, timer, monitor}; IDs never repeat.
            pending: %{},
            monitors: %{},
            buffer: "",
            ready: false,
            timeout: @defaults.timeout,
            max_pending: @defaults.max_pending,
            max_frame_bytes: @defaults.max_frame_bytes,
            http: nil,
            session: nil,
            generation: 0,
            catalogue_cache: %CatalogueCache{},
            catalogue_flight: nil,
            catalogue_key: nil,
            pin: nil,
            stdio_options: nil,
            workers: %{},
            controls: %{},
            execution_binding: :unbound,
            image_tools: MapSet.new(),
            trace?: false,
            # Negotiated MCP revision once initialize or discovery succeeds.
            protocol_version: nil,
            tasks?: false,
            closing: false

  @type t :: GenServer.server()

  @typedoc stability: :candidate
  @typedoc """
  The peer's protected resource metadata URL, space-delimited OAuth scope
  string and OAuth error code. Each absent or invalid field is `nil`.
  Treat these values as untrusted input to the host's OAuth implementation.
  """
  @type authorization_challenge :: %{
          resource_metadata: String.t() | nil,
          scope: String.t() | nil,
          error: String.t() | nil
        }

  # ---------------------------------------------------------------------------
  # Public API
  # ---------------------------------------------------------------------------

  @doc validated_options: Config.validated_options(),
       candidate_options: [:tasks, :pinned, :on_drift, :connect_on_start]
  @doc """
  Start the client and negotiate its revision. Stdio spawns a server and
  initializes it. HTTP uses the header provider or the supplied application-owned
  Finch instance.

  ## Options

    * `:command` — path to the executable to spawn directly (required for stdio).
      To look up a command on the host's `PATH`, use `System.find_executable/1`.
    * `:args` — list of args passed to the command (default `[]`).
    * `:env` — explicit environment for the spawned server (default `[]`).
      A list of `{name, value}` pairs accepts binaries or charlists.
      Set the value to `false` to remove a variable. Later pairs win.
    * `:environment_policy` — `:isolated` (default) retains a small set of
      OS runtime variables, including `PATH`, plus explicit `:env`.
      `:inherit` starts with the whole parent environment. This policy applies
      when the client owns the stdio subprocess.
    * `:timeout` — handshake / per-request timeout in ms (default `5000`).
      Accepts integers in `1..4_294_967_295`. A timed-out tool call can have effects.
    * `:control_timeout` — Streamable HTTP timeout in ms for control messages and
      session deletion (default `1000`). Accepts the same range as `:timeout`.
    * `:tasks` — opt in to the candidate MCP Tasks extension (default `false`).
      With the `2026-07-28` HTTP profile, the client checks server discovery before
      advertising Tasks on a tool call. Other peers receive the ordinary call.
      See `ExAgent.MCP.Client.Tasks`.
    * `:pinned` — candidate canonical JSON bytes from `snapshot/1`. Build the
      tool declarations without connecting or spawning a subprocess. Supply
      the normal transport options to enable execution. The snapshot fixes
      the revision and Tasks mode.
    * `:connect_on_start` — candidate boolean (default `false`).
      Set `true` with `:pinned` to connect and verify the lock before returning
      from `start_link/1`. An explicit `false` also works without `:pinned`.
      With `:reject`, drift fails startup. With `:serve_pinned`, only tools
      allowed by that policy are available and drift emits telemetry.
      Use this option in a supervisor child to verify on each start. With the
      default, call `reconnect/1` when ready to enable execution.
    * `:on_drift` — candidate policy for pinned clients. The default `:reject`
      rejects the catalogue. `:serve_pinned` permits matching declarations
      and description-only changes. Added, removed and incompatible tools
      stay unavailable.
    * `:max_pending` — maximum concurrent pending requests (default `128`).
    * `:image_tools` — names of tools whose successful MCP ImageContent should
      reach the model. Discovery declares them multimodal. Defaults to `[]`.
    * `:max_frame_bytes` — maximum bytes in a newline-delimited incoming frame,
      excluding its newline (default `8388608`, 8 MiB). Also bounds partial frames.
      Both limits must be positive integers.
    * `:cd` — working directory for the spawned server.
    * `:transport` — `{send_fun, ref}` test seam (see moduledoc). When set, no
      process is spawned; `send_fun.(ref, iodata)` must deliver bytes to the
      server and responses must arrive as `{ref, {:data, binary}}` messages.
      Alternatively `:streamable_http` selects the HTTP adapter and requires
      `:url` and either `:headers_provider` or `:finch`. With Finch, `:headers`
      defaults to `[]` and is sent on each request. Finch telemetry carries
      static request headers in `metadata.request.headers` and response
      headers in the recv stop event. Use `:headers_provider` for credentials.
      HTTP accepts `:protocol_version` as described below.
      Positive integer limits include `:max_request_bytes`
      and `:max_response_bytes` (1 MiB each), `:max_header_bytes` (16 KiB),
      `:max_session_bytes` (256), `:max_line_bytes` (64 KiB), `:max_event_bytes`
      (256 KiB), `:max_tools` (256), `:max_controls` (16), `:max_control_bytes`
      (64 KiB) and `:max_control_workers` (4). Byte limits apply to decoded
      HTTP data delivered to the client.
    * `:headers_provider` — host function `fn %{deadline: ms, principal: expected} -> result end`.
      It runs in the request worker for each HTTP exchange, including handshake,
      control POSTs and DELETE. Return `{:ok, principal, [{name, value}]}` or
      `{:error, reason}`. The deadline is absolute monotonic milliseconds.
      The returned principal is a non-secret id/version reference, equal to
      `expected` when a continuation binding is present. Otherwise `expected`
      is `nil`. Use a source scoped to the client's principal. The credential
      path opens one HTTP/1.1 connection per exchange with Mint's default TLS
      verification for HTTPS. Omit `:finch` and `:headers` in this mode.
    * `:trace` — opt in to OpenTelemetry client spans and W3C Trace Context in
      `params._meta` for the configured peer (default `false`). This captures
      the caller's span before dispatch and carries `traceparent` and optional
      `tracestate` without baggage. The host owns the optional OTel SDK.
    * `:continuation_binding` — `%{endpoint: reference, principal: reference}`
      for persisted tool identity; each reference is a non-secret
      `%{"id" => stable_id, "version" => version}` supplied by the trusted host.
      HTTP also binds a digest of its effective public URL and requires no
      userinfo, query or fragment. Stdio's endpoint reference identifies the
      command/args/environment's semantics without persisting those values.
      Transport and protocol are bound by the client. References do not
      authenticate the peer or prove the principal of supplied credentials;
      the host must maintain that association. A header provider can rotate
      credentials for the same principal on the existing client. A different
      principal requires a different binding and approval for persisted work.
      Headers, credentials, Finch names, PIDs and session IDs are never in this
      binding. Missing binding leaves ordinary IO usable but durable execution
      fails before model/tool IO; invalid explicit binding rejects startup.
      Stdio may add `protocol_version:` inside `:continuation_binding` with one
      of the accepted revisions (default `"2025-06-18"`). Records persisted by
      2.x bound `"2024-11-05"`: restore them with a client that pins that value
      inside `:continuation_binding`. For HTTP set the revision as the
      top-level `:protocol_version` option alongside `:continuation_binding` to
      restore with the revision already stored by C7.

  Options are checked per transport before anything starts: an unknown option,
  an option of the other transport (for example `:url` with stdio or `:env`
  with `:streamable_http`), a duplicate, or a missing `:command` (stdio) or
  `:url` plus `:finch` or `:headers_provider` (HTTP) raises `ArgumentError`
  naming the keys. An invalid
  option value, including `:continuation_binding`, also raises `ArgumentError`
  in the caller naming the key, for both transports. `start_link/1` returns
  `{:error, reason}` only for runtime failures: `{:stdio_spawn_failed, reason}`,
  a failed handshake (`:timeout`, `{:jsonrpc_error, code}`, `:invalid_initialize`,
  `:unsupported_protocol_version`, ...) or `:mcp_protocol_binding_mismatch`.

  ## Protocol revision

  Stdio requests MCP `2025-06-18`.
  An unbound stdio client accepts the server's answer in `2025-06-18`,
  `2025-03-26` or `2024-11-05`. An `initialize` result requires a
  `capabilities` object and a `serverInfo` with
  string `name` and `version`; otherwise `:invalid_initialize`. Another revision
  gives `:unsupported_protocol_version`. A bound stdio client requests the pinned
  revision of its `:continuation_binding` and requires the same answer, otherwise
  `:mcp_protocol_binding_mismatch`.

  Stdio and legacy HTTP SSE answer well-formed server requests with either a
  `ping` result or JSON-RPC `-32601` for unsupported methods. A request whose
  `params` is present and is not an object, or whose ID is invalid, receives
  `-32600`. The error uses a null ID when the request ID is unusable.

  An unpinned HTTP client starts with `server/discover` at `2026-07-28`.
  A legacy rejection or a compatible revision offered by the peer leads to
  `initialize` at `2025-11-25`, `2025-06-18` or `2025-03-26`.
  A malformed discovery returns `:invalid_discovery`. An incompatible
  revision returns `:unsupported_protocol_version`. An explicit pin limits
  the exchange to that revision. The negotiated revision applies for the
  life of the client and to any persisted tool binding.

  Modern requests include per-request metadata and routing headers. A server
  request on response SSE ends the exchange with `:unexpected_server_request`.
  A negotiated Tasks response is followed by task-ID lookups. A bound C7 root
  tool advertises form elicitation and pauses on `input_required`. Use
  `ExAgent.Continuation.supply_result/4` with `{:input, responses}` and resume
  the run to send the next round. Unknown result types leave the tool
  outcome unconfirmed.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    Config.options!(opts)
    {opts, pin} = Config.pin_options!(opts)
    Config.values!(opts)
    name = Keyword.get(opts, :name)

    trace = if opts[:trace], do: Trace.capture()

    with {:ok, client} <- GenServer.start_link(__MODULE__, {opts, trace, pin}, name: name) do
      if opts[:connect_on_start] == true or (opts[:transport] == :streamable_http and is_nil(pin)),
        do: connect_at_start(client),
        else: {:ok, client}
    end
  end

  defp connect_at_start(client) do
    case reconnect(client) do
      :ok ->
        {:ok, client}

      {:ok, {:mcp_catalogue_drift, _}} ->
        {:ok, client}

      {:error, reason} ->
        # The first handshake reports its startup cause. Later commands expose
        # uncertainty with respect to an already running client.
        _ = close(client)

        case reason do
          {:result_unconfirmed, cause} -> {:error, cause}
          _ -> {:error, reason}
        end
    end
  end

  @doc candidate_variants: [:mcp_catalogue_drift, :pinned_catalogue]
  @doc """
  Start a fresh HTTP handshake after session invalidation. A missing client returns
  `{:error, :unavailable}`. A lost acknowledgement returns `{:error, :result_unconfirmed}`
  or `{:error, {:result_unconfirmed, cause}}`. Reconnection never replays tools.

  For a pinned client, connect its transport if needed and verify a fresh
  `tools/list`. Exact matches return `:ok`. Drift returns
  `{:error, {:mcp_catalogue_drift, details}}` with `:reject` or
  `{:ok, {:mcp_catalogue_drift, details}}` with `:serve_pinned`.
  A declarations-only client returns `{:error, :not_available}`.
  """
  @spec reconnect(GenServer.server()) ::
          :ok | {:ok, {:mcp_catalogue_drift, map()}} | {:error, term()}
  def reconnect(client) do
    case ServerCall.call(client, {:connect, Trace.capture()}, :infinity, :result_unconfirmed) do
      {:verify_pin, owner, check} -> Catalogue.verify_pin(owner, check)
      reply -> reply
    end
  end

  @doc stability: :candidate
  @doc """
  Capture canonical JSON declarations with a lowercase SHA-256 digest.

  An unpinned client traverses the live catalogue without using the TTL cache.
  A pinned client returns the original lock bytes without contacting the peer.
  The bytes are accepted by the `:pinned` option and `ExAgent.MCP.Snapshot.decode/1`.
  """
  @spec snapshot(GenServer.server()) :: {:ok, binary()} | {:error, term()}
  def snapshot(client), do: Catalogue.snapshot(client)

  @doc """
  List the server's tools as `ExAgent.Tool`s. Each tool's `call` forwards a
  `tools/call` to the server. A declared object `outputSchema` becomes
  `Tool.result_schema`. A successful call returns its validated
  `structuredContent` map. Other tools return text or the opted-in image
  result. Discovery rejects an invalid object schema with `{:error, :invalid_tools}`.

  Confirmed JSON-RPC rejections return `{:error, {:jsonrpc_error, code}}`.
  A peer reporting an uncertain effect returns `{:unknown, :result_unconfirmed}`
  from the generated callback. Discovery returns `{:error, :unavailable}` if
  the client process cannot be reached or exits without replying.

  Paginated catalogues are followed through `nextCursor`, up to
  32 pages; Streamable HTTP's `:max_tools` bounds the whole catalogue. A
  name repeated across pages, a repeated cursor or too many pages return
  `{:error, :invalid_tools}` or `{:error, :discovery_limit}`, never a truncated
  catalogue. Every page must contain a `tools` list. An empty list can
  carry a cursor to the next page. If a registered name now resolves to a
  different ready client, or the HTTP client has reconnected between pages,
  discovery returns `{:error, :session_invalidated}`. Call `tools/1` again on
  the ready client to read the catalogue from the first page. Streamable HTTP
  discovery can also return the session errors described in `call_tool/3`.

  For an unbound client, a complete catalogue with positive `ttlMs` and matching
  `cacheScope` hints on every page can be reused until the earliest page expiry.
  Concurrent lookups for the same identity can wait for one cold traversal.
  The local cache admits up to 256 declarations and 1 MiB of external term
  bytes. A continuation-bound client discovers live definitions for C7 fingerprints.
  A pinned client lists the verified lock declarations locally (even before
  connecting). After a comparison it omits incompatible declarations with
  `:serve_pinned` or returns the drift error with `:reject`.
  """
  @spec tools(GenServer.server()) :: {:ok, [ExAgent.Tool.t()]} | {:error, term()}
  def tools(client), do: Catalogue.tools(client)

  @doc """
  Call a tool on the server by name. A successful reply returns `{:ok, text}`
  or the opted-in image projection. Empty content can project structured
  data as JSON text. A valid reply with `isError: true` returns
  `{:tool_error, text}`. Use a callback from `tools/1` for a map validated
  against the discovered tool's object result schema.

  With negotiated Tasks, this call polls by ID until the result is ready or
  the original request deadline elapses. Use
  `ExAgent.MCP.Client.Tasks.start_tool/3` to obtain the handle for work that
  can outlive that deadline.

  A missing client returns `{:error, :unavailable}`. If the client exits after
  dispatch without replying, the result is `{:error, :result_unconfirmed}`.
  If a transport or protocol cause is known, the result is
  `{:error, {:result_unconfirmed, cause}}`. Examples include a tool timeout,
  an incomplete response, a failed stdio send, or an HTTP worker dying while
  awaiting the result. Generated tools return `{:unknown, cause}` (or
  `{:unknown, :result_unconfirmed}` without a cause). Reconcile the effect
  before another call. A caller linked to a failed client can receive its exit signal.

  With a header provider, failure before upload returns
  `{:error, {:mcp_headers, :unavailable | :invalid | :principal_mismatch}}` or
  `{:error, :http_pre_dispatch_timeout}`. These receipts confirm that the tool
  POST did not start. A callback failure while answering an SSE control request
  can leave the original tool result unconfirmed.

  A top-level `{:authorization_required, challenge}` is a confirmed HTTP
  rejection. A challenge on an SSE control POST or on a task poll is nested
  under `:result_unconfirmed` because the original tool was already dispatched.

  The request's own HTTP 404 returns `{:error, :session_expired}`. A pending tool
  interrupted by another request's 404 returns
  `{:error, {:result_unconfirmed, :session_invalidated}}`.
  Confirmed JSON-RPC rejections return `{:error, {:jsonrpc_error, code}}` with
  just the integer code. A peer reporting an uncertain effect, with wire
  code `-32004` or July's `10001`, gives `{:error, :result_unconfirmed}` on
  all transports. A generated tool returns `{:unknown, :result_unconfirmed}`.
  A host tool forwarding the direct error also records an unknown outcome.

  With a name listed in `:image_tools`, an image reply returns
  `{:content, parts}` using the shapes in `ExAgent.Tool.Content`.
  With the HTTP `2026-07-28` profile, direct calls read the catalogue first
  to obtain any declared parameter headers. They can reuse fresh declarations
  from the same session and credentials. The server authorizes every tool call.
  A confirmed catalogue rejection or list-change notification clears the
  cache for subsequent requests. Generated tools use the routing and result
  declarations from their own discovery result. If the route becomes stale
  again after one fresh lookup, the direct call returns
  `{:error, :session_invalidated}` before uploading.

  Pinned calls require a verified catalogue. Before verification or after
  invalidation, the client returns `{:error, :mcp_catalogue_unverified}`.
  A tool excluded by known drift returns the drift diagnostic. A name
  outside the lock returns `{:error, :mcp_tool_not_pinned}`.
  """
  @spec call_tool(GenServer.server(), String.t(), map()) ::
          {:ok, String.t()}
          | {:content, [map()]}
          | {:tool_error, String.t()}
          | {:error, term()}
  def call_tool(client, name, arguments) do
    client |> ToolCall.dispatch_tool(name, arguments) |> Tasks.complete(:wait)
  end

  @doc false
  def dispatch_tool(client, name, arguments), do: ToolCall.dispatch_tool(client, name, arguments)

  @doc """
  Shut down. HTTP makes a bounded DELETE when sessionful. A missing client returns
  `{:error, :unavailable}`. An unacknowledged close has the same uncertainty
  receipts as `call_tool/3`. A DELETE error still stops the client.
  """
  @spec close(GenServer.server()) :: :ok | {:error, term()}
  def close(client) do
    ServerCall.call(client, :close, :infinity, :result_unconfirmed)
  end

  # ---------------------------------------------------------------------------
  # GenServer
  # ---------------------------------------------------------------------------

  @impl true
  def init(opts) when is_list(opts), do: init({opts, nil, nil})

  def init({opts, trace, pin}) do
    with {:ok, binding} <- ExAgent.MCP.Binding.from_options(opts),
         {:ok, timeout} <- Config.request_timeout(opts),
         {:ok, max_pending} <- Config.positive_option(opts, :max_pending, @defaults.max_pending),
         {:ok, max_frame_bytes} <-
           Config.positive_option(opts, :max_frame_bytes, @defaults.max_frame_bytes) do
      revision = if pin, do: pin.snapshot["revision"]

      state = %__MODULE__{
        pin: pin,
        protocol_version: revision,
        execution_binding: if(pin, do: Binding.protocol(binding, revision), else: binding),
        image_tools: MapSet.new(Keyword.get(opts, :image_tools, [])),
        trace?: Keyword.get(opts, :trace, false),
        parent: Stdio.parent_pid(),
        timeout: timeout,
        max_pending: max_pending,
        max_frame_bytes: max_frame_bytes
      }

      init_transport(opts, state, trace)
    else
      {:error, reason} -> {:stop, reason}
    end
  end

  defp init_transport(opts, state, trace) do
    cond do
      opts[:transport] == :streamable_http ->
        case HTTP.config(opts) do
          {:ok, config} ->
            key = if config.headers_provider, do: :crypto.strong_rand_bytes(32)
            {:ok, %{state | http: config, catalogue_key: key}}

          {:error, reason} ->
            {:stop, reason}
        end

      state.pin ->
        stdio =
          if opts[:transport] || Keyword.has_key?(opts, :command),
            do: Keyword.take(opts, ~w(transport command cd args env environment_policy)a)

        {:ok, %{state | stdio_options: stdio}}

      true ->
        Stdio.init_stdio(opts, state, trace)
    end
  end

  @impl true
  def handle_call({:connect, _}, _from, %{pin: pin, ready: true, closing: false} = state)
      when not is_nil(pin) do
    {reply, state} = Catalogue.begin_pin_check(state)
    {:reply, reply, state}
  end

  def handle_call(
        {:connect, trace},
        from,
        %{http: http, ready: false, closing: false} = state
      )
      when not is_nil(http) do
    if map_size(state.pending) == 0,
      do: {:noreply, HTTPRequests.http_request(state, :initialize, %{}, from, trace)},
      else: {:reply, {:error, :busy}, state}
  end

  def handle_call({:connect, trace}, _from, %{stdio_options: opts, ready: false} = state)
      when is_list(opts) do
    trace = if state.trace?, do: trace
    state = %{state | generation: state.generation + 1}

    case Stdio.init_stdio(opts, state, trace) do
      {:ok, %{ready: true} = state} ->
        {reply, state} = Catalogue.begin_pin_check(state)
        {:reply, reply, state}

      {:ok, state} ->
        {:reply, {:error, :not_ready}, state}

      {:linked_exit, reason} ->
        {:stop, reason, state}

      {:stop, reason} ->
        {:reply, {:error, reason}, %{state | id: state.id + 1}}
    end
  end

  def handle_call({:connect, _}, _from, state),
    do: {:reply, {:error, :not_available}, state}

  def handle_call(:snapshot, _from, %{pin: %{bytes: bytes}} = state),
    do: {:reply, {:ok, bytes}, state}

  def handle_call(:snapshot, _from, %{ready: true} = state),
    do: {:reply, {:live, self()}, state}

  def handle_call({:verify_pin, check, scope, declarations}, _from, state),
    do: Catalogue.verify(state, check, scope, declarations)

  def handle_call(:close, from, %{http: http, closing: false} = state) when not is_nil(http),
    do: HTTPRequests.close(state, from)

  def handle_call(:close, _from, %{closing: true} = state),
    do: {:reply, {:error, :closed}, state}

  def handle_call(:close, _from, state) do
    {:stop, :normal, :ok, Requests.fail_all(state, :closed)}
  end

  def handle_call({:tools, nil, mode, _}, _from, %{pin: pin} = state)
      when not is_nil(pin) and mode in [:discover, :route, :refresh_route],
      do: Catalogue.pinned_tools(state, pin)

  def handle_call({:tools, _, {:verify_pin, check}, _}, _from, %{pin: %{check: current}} = state)
      when check != current,
      do: {:reply, {:error, :session_invalidated}, state}

  def handle_call(
        {:tools, page, mode, trace},
        from,
        %{ready: true, generation: generation} = state
      ),
      do: Catalogue.list_page(state, from, trace, page, mode, generation)

  def handle_call({:remember_catalogue, candidate}, _from, %{ready: true} = state),
    do: Catalogue.remember(state, candidate)

  def handle_call(
        {:mcp_catalogue_access, generation, id, credential},
        {worker, _} = from,
        %{ready: true, generation: generation} = state
      ),
      do: Catalogue.access(state, id, credential, worker, from)

  def handle_call({:mcp_catalogue_access, _, _, _}, _from, state),
    do: {:reply, {:error, :session_invalidated}, state}

  def handle_call({request, trace}, from, state)
      when is_tuple(request) and
             elem(request, 0) in [:call_tool, :call_known_tool, :call_input_tool],
      do: ToolCall.dispatch_request(state, request, trace, from)

  def handle_call({:task_request, method, id, deadline, trace}, from, %{ready: true} = state)
      when method in @task_methods,
      do: HTTPRequests.task_request(state, method, id, deadline, trace, from)

  def handle_call(_call, _from, %__MODULE__{ready: false} = state),
    do: {:reply, {:error, :not_ready}, state}

  @impl true
  def handle_cast({:catalogue_finished, id}, state),
    do: {:noreply, Catalogue.complete_catalogue_flight(state, id)}

  @impl true
  def handle_info({:mcp_http, generation, id, worker, result}, %{generation: generation} = state),
    do: HTTPRequests.handle_result(state, id, worker, result)

  def handle_info({:mcp_http, _, _, _, _}, state), do: {:noreply, state}

  def handle_info(
        {:mcp_catalogue_changed, generation, id, worker},
        %{generation: generation} = state
      ) do
    case state.pending[id] do
      %{worker: ^worker} -> {:noreply, Catalogue.invalidate_catalogue(state)}
      _ -> {:noreply, state}
    end
  end

  # Incoming data from the port or injected stdio transport.
  def handle_info(
        {ref, {:data, chunk}},
        %__MODULE__{http: nil, transport_ref: ref, ready: true} = state
      ),
      do: Stdio.receive_data(state, chunk)

  # Transport exited — fail any pending callers and mark not-ready. The client
  # process is left alive (ready: false) so the host can observe the failure and
  # shut it down cleanly, rather than racing a reply against an EXIT.
  def handle_info(
        {ref, {:exit_status, status}},
        %__MODULE__{http: nil, transport_ref: ref} = state
      ) do
    Stdio.close_transport(state)
    {:noreply, Requests.fail_all(state, {:server_exited, status})}
  end

  def handle_info({ref, {:eof, _}}, %__MODULE__{http: nil, transport_ref: ref} = state) do
    Stdio.close_transport(state)
    {:noreply, Requests.fail_all(state, :eof)}
  end

  def handle_info({ref, :eof}, %__MODULE__{http: nil, transport_ref: ref} = state) do
    Stdio.close_transport(state)
    {:noreply, Requests.fail_all(state, :eof)}
  end

  def handle_info({:EXIT, ref, reason}, %__MODULE__{transport_ref: ref} = state)
      when is_port(ref) do
    {:noreply, Requests.fail_all(state, {:port_exited, reason})}
  end

  # Preserve ordinary link semantics for links other than the owned transport.
  # Parent exits are normally consumed by GenServer itself, before handle_info.
  def handle_info({:EXIT, _from, :normal}, state), do: {:noreply, state}
  def handle_info({:EXIT, _from, reason}, state), do: {:stop, reason, state}

  def handle_info({:timeout, timer, {:request_timeout, id}}, state),
    do: Requests.timeout(state, timer, id)

  def handle_info({:DOWN, monitor, :process, _pid, _reason}, state),
    do: Requests.down(state, monitor)

  def handle_info(_msg, state), do: {:noreply, state}

  @impl true
  def terminate(reason, state) do
    Requests.fail_all(state, {:client_stopped, reason})
    HTTPRequests.stop_controls(state)
    Stdio.close_transport(state)
    :ok
  end

  @impl true
  def format_status(status), do: ExAgent.Runtime.format_status(status, :redacted)
end
