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

  alias ExAgent.{ServerCall, Tool}
  alias ExAgent.MCP.{Binding, CatalogueCache, Input, Modern, Protocol, Routing, Snapshot, Trace}
  alias ExAgent.MCP.Client.Tasks
  alias ExAgent.MCP.StreamableHTTP, as: HTTP
  alias ExAgent.MCP.StreamableHTTP.Message, as: HTTPMessage
  import ExAgent.CallTimeout, only: [is_finite_timeout: 1]

  @default_timeout 5_000
  @default_max_pending 128
  @default_max_frame_bytes 8_388_608
  @task_methods ~w(tasks/get tasks/cancel)
  @stdio_unix_env ~w(HOME LANG LC_ALL LC_CTYPE LOGNAME PATH SHELL TERM TMPDIR USER)c
  @stdio_windows_env ~w(
    APPDATA COMSPEC HOMEDRIVE HOMEPATH LOCALAPPDATA PATH PATHEXT PROCESSOR_ARCHITECTURE
    PROGRAMDATA SYSTEMDRIVE SYSTEMROOT TEMP TMP USERNAME USERPROFILE WINDIR
  )c
  @stdio_spawn_errors [:badarg, :eacces, :emfile, :enoent, :enomem, :enotdir, :system_limit]

  @common_options ~w(name transport timeout max_pending max_frame_bytes continuation_binding image_tools trace pinned on_drift connect_on_start)a
  @stdio_options @common_options ++ ~w(command args env environment_policy cd)a
  @stdio_required [:command]
  @http_required [:url, :finch]
  @http_provider_required [:url]

  defstruct transport_ref: nil,
            parent: nil,
            send_fun: nil,
            id: 0,
            # id => %{from, method, timer, monitor}; IDs never repeat.
            pending: %{},
            monitors: %{},
            buffer: "",
            ready: false,
            timeout: @default_timeout,
            max_pending: @default_max_pending,
            max_frame_bytes: @default_max_frame_bytes,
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

  @doc validated_options: [
         stdio: {@stdio_options, @stdio_required},
         streamable_http: {{@common_options, HTTP}, @http_required},
         streamable_http_with_headers_provider: {{@common_options, HTTP}, @http_provider_required}
       ],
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
      Stdio may add `protocol_version:` with one of the accepted revisions
      (default `"2025-06-18"`). Records persisted by 2.x bound `"2024-11-05"`:
      restore them with a client that passes that value. For HTTP set the
      revision on the client itself, alongside `:continuation_binding`, to
      restore with the revision already stored by C7.

  Options are checked per transport before anything starts: an unknown option,
  an option of the other transport (for example `:url` with stdio or `:env`
  with `:streamable_http`), a duplicate, or a missing `:command` (stdio) or
  `:url`/`:finch` (HTTP) raises `ArgumentError` naming the keys. An invalid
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
    options!(opts)
    {opts, pin} = pin_options!(opts)
    values!(opts)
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

  # Each transport accepts its own options; one of the other transport is
  # rejected like an unknown one, before any process or connection starts.
  defp options!(opts) do
    unless Keyword.keyword?(opts),
      do: raise(ArgumentError, "MCP.Client options must be a keyword list")

    case Keyword.get(opts, :transport) do
      :streamable_http ->
        allowed = @common_options ++ HTTP.option_keys()

        required =
          if Keyword.has_key?(opts, :headers_provider),
            do: @http_provider_required,
            else: @http_required

        ExAgent.Options.validate!(opts, "MCP.Client (streamable_http)", allowed, required)

      nil ->
        required = if Keyword.has_key?(opts, :pinned), do: [], else: @stdio_required
        ExAgent.Options.validate!(opts, "MCP.Client (stdio)", @stdio_options, required)

      {send_fun, _ref} when is_function(send_fun, 2) ->
        ExAgent.Options.validate!(opts, "MCP.Client (stdio)", @stdio_options)

      _ ->
        ExAgent.Options.invalid!(
          "MCP.Client",
          :transport,
          "nil (stdio), :streamable_http or a {send_fun, ref} test seam"
        )
    end
  end

  defp pin_options!(opts) do
    policy = Keyword.get(opts, :on_drift, :reject)
    connect_on_start = Keyword.get(opts, :connect_on_start, false)

    ExAgent.Options.check!(
      policy in [:reject, :serve_pinned] and
        (Keyword.has_key?(opts, :pinned) or not Keyword.has_key?(opts, :on_drift)),
      "MCP.Client",
      :on_drift,
      ":reject or :serve_pinned with :pinned"
    )

    ExAgent.Options.check!(
      is_boolean(connect_on_start) and
        (not connect_on_start or Keyword.has_key?(opts, :pinned)),
      "MCP.Client",
      :connect_on_start,
      "a boolean (true requires :pinned)"
    )

    case Keyword.fetch(opts, :pinned) do
      :error ->
        {opts, nil}

      {:ok, bytes} ->
        snapshot =
          case Snapshot.decode(bytes) do
            {:ok, snapshot} ->
              snapshot

            {:error, _} ->
              ExAgent.Options.invalid!("MCP.Client", :pinned, "verified MCP lock JSON")
          end

        opts = pin_transport!(opts[:transport], opts, snapshot["revision"], snapshot["tasks"])

        {opts,
         %{
           bytes: bytes,
           snapshot: snapshot,
           names: MapSet.new(snapshot["tools"], & &1["name"]),
           policy: policy,
           blocked: MapSet.new(),
           diagnostic: nil,
           check: nil,
           scope: nil
         }}
    end
  end

  defp pin_transport!(:streamable_http, opts, revision, tasks?) do
    for {key, pinned} <- [protocol_version: revision, tasks: tasks?] do
      ExAgent.Options.check!(
        Keyword.get(opts, key, pinned) === pinned,
        "MCP.Client",
        key,
        "the value in :pinned"
      )
    end

    Keyword.merge(opts, protocol_version: revision, tasks: tasks?)
  end

  defp pin_transport!(_transport, opts, revision, _tasks?) do
    if opts[:transport] || Keyword.has_key?(opts, :command) || opts[:continuation_binding] do
      ExAgent.Options.check!(
        revision in Protocol.stdio_protocol_versions(),
        "MCP.Client",
        :pinned,
        "an MCP lock with a supported stdio revision"
      )
    end

    case opts[:continuation_binding] do
      %{protocol_version: version} when version != revision ->
        ExAgent.Options.invalid!("MCP.Client", :continuation_binding, "the revision in :pinned")

      _ ->
        opts
    end
  end

  # Option values, checked in the caller like the keys. init/1 repeats the same
  # checks for a process started without start_link/1.
  defp values!(opts) do
    names = Keyword.get(opts, :image_tools, [])

    ExAgent.Options.check!(
      is_boolean(Keyword.get(opts, :trace, false)),
      "MCP.Client",
      :trace,
      "a boolean"
    )

    ExAgent.Options.check!(
      is_list(names) and not List.improper?(names) and
        Enum.all?(names, &(is_binary(&1) and &1 != "")),
      "MCP.Client",
      :image_tools,
      "a list of tool names"
    )

    result =
      with {:ok, _} <- request_timeout(opts),
           {:ok, _} <- positive_option(opts, :max_pending, @default_max_pending),
           {:ok, _} <- positive_option(opts, :max_frame_bytes, @default_max_frame_bytes),
           :ok <- transport_values(opts),
           {:ok, _} <- ExAgent.MCP.Binding.from_options(opts),
           do: :ok

    case result do
      :ok ->
        :ok

      {:error, :invalid_mcp_continuation_binding} ->
        ExAgent.Options.invalid!("MCP.Client", :continuation_binding, expectation(:binding))

      {:error, {:invalid_option, key}} ->
        ExAgent.Options.invalid!("MCP.Client", key, expectation(key))
    end
  end

  defp transport_values(opts) do
    case opts[:transport] do
      :streamable_http ->
        with {:ok, _} <- HTTP.config(opts), do: :ok

      nil ->
        with {:ok, _} <- stdio_command(opts),
             {:ok, _} <- port_path(opts, :cd),
             {:ok, _} <- port_list(:args, Keyword.get(opts, :args, []), &port_string/1, []),
             {:ok, _} <- port_environment(opts),
             do: :ok

      _ ->
        :ok
    end
  end

  defp stdio_command(opts) do
    if Keyword.has_key?(opts, :pinned) and not Keyword.has_key?(opts, :command),
      do: {:ok, nil},
      else: port_path(opts, :command)
  end

  defp expectation(key) when key in [:timeout, :control_timeout],
    do: "an integer from 1 to 4294967295"

  defp expectation(:command), do: "an executable path (non-empty binary or charlist, no NUL)"
  defp expectation(:cd), do: "a directory path (binary or charlist, no NUL), nil or false"
  defp expectation(:args), do: "a list of binaries or charlists without NUL"
  defp expectation(:env), do: "a list of {name, value} pairs; value a string, charlist or false"
  defp expectation(:environment_policy), do: ":isolated or :inherit"

  defp expectation(:url),
    do: "an http(s) URL of at most 8192 bytes without userinfo or fragment"

  defp expectation(:finch),
    do: "the name of an application-owned Finch pool, without :headers_provider"

  defp expectation(:protocol_version), do: Enum.join(Protocol.http_protocol_versions(), ", ")
  defp expectation(:tasks), do: "a boolean"

  defp expectation(:headers),
    do:
      "a list of {name, value} binaries that fits :max_header_bytes, without reserved headers or :headers_provider"

  defp expectation(:headers_provider), do: "a function of arity 1"

  defp expectation(:binding),
    do:
      ~s(%{endpoint: reference, principal: reference}, each %{"id" => id, "version" => v}; ) <>
        ~s(stdio may add protocol_version: "2025-06-18", "2025-03-26" or "2024-11-05"; ) <>
        "HTTP also needs a URL without userinfo, query or fragment"

  defp expectation(_), do: "a positive integer"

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
      {:verify_pin, owner, check} -> verify_pin(owner, check)
      reply -> reply
    end
  end

  defp verify_pin(client, check) do
    with {:ok, declarations, _, discovery} <-
           tool_catalogue(client, &Snapshot.declaration/2, {:verify_pin, check}) do
      result =
        ServerCall.read(
          client,
          {:verify_pin, check, discovery.scope, Enum.map(declarations, &elem(&1, 1))},
          :infinity
        )

      case result do
        {tag, {:mcp_catalogue_drift, details}} when tag in [:ok, :error] ->
          drift_event(details, tag)

        _ ->
          :ok
      end

      result
    end
  end

  defp drift_event(details, tag) do
    policy = if tag == :ok, do: :serve_pinned, else: :reject
    counts = for key <- [:added, :removed, :changed], into: %{}, do: {key, length(details[key])}

    :telemetry.execute([:exagent, :mcp, :catalogue, :drift], counts, %{
      revision: details.revision,
      on_drift: policy
    })
  end

  @doc stability: :candidate
  @doc """
  Capture canonical JSON declarations with a lowercase SHA-256 digest.

  An unpinned client traverses the live catalogue without using the TTL cache.
  A pinned client returns the original lock bytes without contacting the peer.
  The bytes are accepted by the `:pinned` option and `ExAgent.MCP.Snapshot.decode/1`.
  """
  @spec snapshot(GenServer.server()) :: {:ok, binary()} | {:error, term()}
  def snapshot(client) do
    case ServerCall.read(client, :snapshot, :infinity) do
      {:live, owner} ->
        with {:ok, declarations, _, discovery} <-
               tool_catalogue(owner, &Snapshot.declaration/2, :snapshot) do
          Snapshot.encode(
            discovery.version,
            discovery.tasks?,
            Enum.map(declarations, &elem(&1, 1))
          )
        end

      reply ->
        reply
    end
  end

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
  def tools(client) do
    result =
      case tool_catalogue(client, &discovered_tool/2, :discover) do
        :catalogue_stale -> tool_catalogue(client, &discovered_tool/2, :discover)
        reply -> reply
      end

    case result do
      {:ok, entries, _, _} -> {:ok, for({_, %Tool{} = tool} <- entries, do: tool)}
      :catalogue_stale -> {:error, :session_invalidated}
      {:error, _} = error -> error
    end
  end

  @max_tool_pages 32

  defp tool_catalogue(client, prepare, mode) do
    first = read_tool_page(client, mode, nil)

    try do
      case tool_pages(client, prepare, mode, first, [], MapSet.new(), MapSet.new(), :first) do
        :catalogue_stale when mode == :snapshot or is_tuple(mode) ->
          {:error, :session_invalidated}

        reply ->
          reply
      end
    after
      case first do
        {:ok, _, _, _, %{client: owner, flight: flight}, _} ->
          GenServer.cast(owner, {:catalogue_finished, flight})

        _ ->
          :ok
      end
    end
  end

  defp read_tool_page(client, mode, cursor),
    do: ServerCall.read(client, {:tools, cursor, mode, Trace.capture()}, :infinity)

  defp next_tool_page(client, mode, cursor, %{scope: current}) do
    reply = read_tool_page(client, mode, cursor)

    case reply do
      {:ok, _, _, _, %{scope: scope}, _}
      when scope !== current and (mode == :snapshot or is_tuple(mode)) ->
        :catalogue_stale

      _ ->
        reply
    end
  end

  defp tool_pages(client, prepare, mode, reply, acc, names, cursors, candidate) do
    case reply do
      {:cached_tools, specs, discovery, revision} ->
        with {:ok, tools} <- map_tools(specs, discovery, prepare),
             do: {:ok, tools, revision, discovery}

      {:ok, specs, next, limit, discovery, hint} ->
        with {:ok, tools} <- map_tools(specs, discovery, prepare) do
          page_names = Enum.map(tools, &elem(&1, 0))
          names_after = MapSet.union(names, MapSet.new(page_names))
          acc = [tools | acc]
          candidate = CatalogueCache.collect(candidate, hint, specs)

          cond do
            MapSet.size(names_after) != MapSet.size(names) + length(page_names) ->
              {:error, :invalid_tools}

            limit != nil and MapSet.size(names_after) > limit ->
              {:error, :discovery_limit}

            next == nil ->
              remember_catalogue(discovery.client, candidate)

              {:ok, acc |> Enum.reverse() |> Enum.concat(),
               candidate && {candidate.revision, nil}, discovery}

            MapSet.member?(cursors, next) ->
              {:error, :invalid_tools}

            MapSet.size(cursors) + 2 > @max_tool_pages ->
              {:error, :discovery_limit}

            true ->
              tool_pages(
                client,
                prepare,
                mode,
                next_tool_page(client, mode, next, discovery),
                acc,
                names_after,
                MapSet.put(cursors, next),
                candidate
              )
          end
        end

      reply ->
        reply
    end
  end

  defp remember_catalogue(_client, nil), do: :ok

  defp remember_catalogue(client, candidate),
    do: ServerCall.read(client, {:remember_catalogue, candidate}, :infinity)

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
    client |> dispatch_tool(name, arguments) |> Tasks.complete(:wait)
  end

  @doc false
  def dispatch_tool(client, name, arguments) do
    reply =
      case request_tool(client, {:call_tool, name, arguments}) do
        {:discover_routing, owner} ->
          case call_routed_tool(owner, name, arguments, :route) do
            :catalogue_stale -> call_routed_tool(owner, name, arguments, :refresh_route)
            reply -> reply
          end

        reply ->
          reply
      end

    tool_receipt(reply)
  end

  defp call_routed_tool(client, name, arguments, mode) do
    with {:ok, schemas, revision, _} <- tool_catalogue(client, &routing_schema/2, mode),
         {:ok, routing} <- call_routing(schemas, name) do
      request_tool(client, {:call_known_tool, name, arguments, routing, nil, revision, true})
    end
  end

  defp routing_schema(spec, _discovery), do: {:ok, spec["inputSchema"]}

  defp call_routing(schemas, name) do
    {^name, schema} = List.keyfind(schemas, name, 0, {name, nil})

    case Routing.declarations(schema) do
      {:ok, routing} -> {:ok, routing}
      {:error, _} -> {:error, :invalid_request}
    end
  end

  defp request_tool(client, request, trace \\ Trace.capture()) do
    client
    |> ServerCall.call({request, trace}, :infinity, :result_unconfirmed)
    |> Protocol.validate_tool_result()
  end

  defp tool_receipt({:error, {:jsonrpc_error, code}} = reply) do
    if code == Protocol.unconfirmed_effect_code(), do: {:error, :result_unconfirmed}, else: reply
  end

  defp tool_receipt(:catalogue_stale), do: {:error, :session_invalidated}
  defp tool_receipt(reply), do: reply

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
         {:ok, timeout} <- request_timeout(opts),
         {:ok, max_pending} <- positive_option(opts, :max_pending, @default_max_pending),
         {:ok, max_frame_bytes} <-
           positive_option(opts, :max_frame_bytes, @default_max_frame_bytes) do
      revision = if pin, do: pin.snapshot["revision"]

      state = %__MODULE__{
        pin: pin,
        protocol_version: revision,
        execution_binding: if(pin, do: Binding.protocol(binding, revision), else: binding),
        image_tools: MapSet.new(Keyword.get(opts, :image_tools, [])),
        trace?: Keyword.get(opts, :trace, false),
        parent: parent_pid(),
        timeout: timeout,
        max_pending: max_pending,
        max_frame_bytes: max_frame_bytes
      }

      init_transport(opts, state, trace)
    else
      {:error, reason} -> {:stop, reason}
    end
  end

  defp request_timeout(opts) do
    case Keyword.get(opts, :timeout, @default_timeout) do
      ms when is_finite_timeout(ms) and ms > 0 -> {:ok, ms}
      _ -> {:error, {:invalid_option, :timeout}}
    end
  end

  defp positive_option(opts, key, default) do
    case Keyword.get(opts, key, default) do
      value when is_integer(value) and value > 0 -> {:ok, value}
      _ -> {:error, {:invalid_option, key}}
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
        init_stdio(opts, state, trace)
    end
  end

  defp init_stdio(opts, state, trace) do
    with {:ok, ref, send_fun} <- stdio_transport(opts) do
      initialize_stdio(%{state | transport_ref: ref, send_fun: send_fun}, trace)
    else
      {:error, reason} -> {:stop, reason}
    end
  end

  defp stdio_transport(opts) do
    case Keyword.get(opts, :transport) do
      {fun, ref} when is_function(fun, 2) ->
        if is_port(ref), do: Process.flag(:trap_exit, true)
        {:ok, ref, fun}

      nil ->
        # A linked Port can exit as soon as it opens.
        Process.flag(:trap_exit, true)

        with {:ok, port} <- open_port(opts) do
          {:ok, port, fn ref, data -> true = Port.command(ref, data) end}
        end
    end
  end

  defp initialize_stdio(state, trace) do
    # Consume initialize synchronously. A known response followed by a broken
    # frame still completes initialize, then leaves Client alive but not ready,
    # just as when those bytes arrive as separate chunks.
    with {:ok, result, state, frame_error} <-
           request_sync(state, "initialize", handshake_params(state), trace),
         {:ok, version} <- stdio_initialize(state, result),
         :ok <- send_data(state, Protocol.encode_notification("notifications/initialized", %{})) do
      state = %{state | ready: true, protocol_version: version}

      if frame_error do
        close_transport(state)
        {:ok, fail_all(state, frame_error)}
      else
        {:ok, state}
      end
    else
      {:error, {:linked_exit, reason}} ->
        close_transport(state)
        if state.pin, do: {:linked_exit, reason}, else: {:stop, reason}

      {:error, reason} ->
        close_transport(state)
        {:stop, reason}
    end
  end

  defp stdio_initialize(%{pin: nil, execution_binding: :unbound}, result),
    do: Protocol.initialize_result(result, Protocol.stdio_protocol_versions())

  # A bound client requested its pinned revision; any other answer cannot carry
  # the persisted identity.
  defp stdio_initialize(state, result) do
    case Protocol.initialize_result(result, [stdio_version(state)]) do
      {:error, :unsupported_protocol_version} -> {:error, :mcp_protocol_binding_mismatch}
      other -> other
    end
  end

  defp stdio_version(%{pin: %{snapshot: %{"revision" => version}}}), do: version
  defp stdio_version(%{execution_binding: :unbound}), do: Protocol.stdio_protocol_version()
  defp stdio_version(%{execution_binding: binding}), do: binding["protocol_version"]

  # GenServer handles its parent's EXIT in the normal loop. During the inline
  # initialize receive we must do the same rather than await the request timeout.
  defp parent_pid do
    case Process.get(:"$ancestors", []) do
      [pid | _] when is_pid(pid) -> pid
      [name | _] when is_atom(name) -> Process.whereis(name)
      _ -> nil
    end
  end

  defp handshake_params(state) do
    %{
      "protocolVersion" => stdio_version(state),
      "capabilities" => %{},
      "clientInfo" => %{"name" => "exagent", "version" => ExAgent.MCP.Protocol.client_version()}
    }
  end

  defp open_port(opts) do
    with {:ok, command} <- port_path(opts, :command),
         {:ok, cd} <- port_path(opts, :cd),
         {:ok, args} <- port_list(:args, Keyword.get(opts, :args, []), &port_string/1, []),
         {:ok, env} <- port_environment(opts) do
      options = [:binary, :use_stdio, :stream, :exit_status, args: args, env: env]
      options = if cd, do: [{:cd, cd} | options], else: options
      spawn_stdio(command, options)
    end
  end

  defp spawn_stdio(command, options) do
    {:ok, Port.open({:spawn_executable, command}, options)}
  catch
    :error, reason ->
      reason = if reason in @stdio_spawn_errors, do: reason, else: :spawn_failed
      {:error, {:stdio_spawn_failed, reason}}
  end

  defp port_environment(opts) do
    with {:ok, policy} <- environment_policy(Keyword.get_values(opts, :environment_policy)),
         {:ok, env} <- explicit_environment(Keyword.get_values(opts, :env)) do
      {:ok, inherited_environment(policy) ++ env}
    end
  end

  defp environment_policy([]), do: {:ok, :isolated}
  defp environment_policy([policy]) when policy in [:isolated, :inherit], do: {:ok, policy}
  defp environment_policy(_), do: {:error, {:invalid_option, :environment_policy}}

  defp explicit_environment([]), do: {:ok, []}
  defp explicit_environment([env]), do: port_list(:env, env, &port_env_pair/1, [])
  defp explicit_environment(_), do: {:error, {:invalid_option, :env}}

  defp inherited_environment(:inherit), do: []

  defp inherited_environment(:isolated) do
    {family, _} = :os.type()

    # OTP applies these removals to the environment at spawn, then applies
    # the caller's explicit overrides in order.
    for {name, _} <- :os.env(), not stdio_env_allowed?(name, family), do: {name, false}
  end

  defp stdio_env_allowed?(name, :win32), do: :string.uppercase(name) in @stdio_windows_env
  defp stdio_env_allowed?(name, _), do: name in @stdio_unix_env

  defp port_env_pair({name, value}) do
    with [_ | _] = name <- port_string(name),
         false <- ?= in name,
         value when is_list(value) or value == false <-
           if(value == false, do: false, else: port_string(value)) do
      {name, value}
    else
      _ -> :invalid
    end
  end

  defp port_env_pair(_), do: :invalid

  defp port_path(opts, key) do
    case opts[key] do
      optional when key == :cd and optional in [nil, false] ->
        {:ok, nil}

      value ->
        case port_string(value) do
          [_ | _] = path -> {:ok, path}
          _ -> {:error, {:invalid_option, key}}
        end
    end
  end

  defp port_list(_key, [], _convert, reversed), do: {:ok, Enum.reverse(reversed)}

  defp port_list(key, [value | rest], convert, reversed) do
    case convert.(value) do
      :invalid -> {:error, {:invalid_option, key}}
      converted -> port_list(key, rest, convert, [converted | reversed])
    end
  end

  defp port_list(key, _invalid, _convert, _reversed), do: {:error, {:invalid_option, key}}

  defp port_string(value) when is_binary(value) or is_list(value) do
    case :unicode.characters_to_list(value) do
      chars when is_list(chars) -> if 0 in chars, do: :invalid, else: chars
      _ -> :invalid
    end
  rescue
    ArgumentError -> :invalid
  end

  defp port_string(_), do: :invalid

  @impl true
  def handle_call({:connect, _}, _from, %{pin: pin, ready: true, closing: false} = state)
      when not is_nil(pin) do
    {reply, state} = begin_pin_check(state)
    {:reply, reply, state}
  end

  def handle_call(
        {:connect, trace},
        from,
        %{http: http, ready: false, closing: false} = state
      )
      when not is_nil(http) do
    if map_size(state.pending) == 0,
      do: {:noreply, http_request(state, :initialize, %{}, from, trace)},
      else: {:reply, {:error, :busy}, state}
  end

  def handle_call({:connect, trace}, _from, %{stdio_options: opts, ready: false} = state)
      when is_list(opts) do
    trace = if state.trace?, do: trace
    state = %{state | generation: state.generation + 1}

    case init_stdio(opts, state, trace) do
      {:ok, %{ready: true} = state} ->
        {reply, state} = begin_pin_check(state)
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

  def handle_call({:verify_pin, check, scope, declarations}, _from, state) do
    if state.ready and match?(%{check: ^check}, state.pin) and scope === catalogue_scope(state) do
      {reply, state} = finish_pin_check(state, scope, declarations)
      {:reply, reply, state}
    else
      {:reply, {:error, :session_invalidated}, state}
    end
  end

  def handle_call(:close, from, %{http: http, closing: false} = state) when not is_nil(http) do
    state = state |> fail_all(:closed) |> stop_controls()

    if state.session do
      {:noreply, http_request(%{state | closing: true}, :delete, %{}, from, nil)}
    else
      {:stop, :normal, :ok, state}
    end
  end

  def handle_call(:close, _from, %{closing: true} = state),
    do: {:reply, {:error, :closed}, state}

  def handle_call(:close, _from, state) do
    {:stop, :normal, :ok, fail_all(state, :closed)}
  end

  def handle_call({:tools, nil, mode, _}, _from, %{pin: pin} = state)
      when not is_nil(pin) and mode in [:discover, :route, :refresh_route] do
    reply =
      case pin do
        %{policy: :reject, diagnostic: {:mcp_catalogue_drift, _} = error} ->
          {:error, error}

        _ ->
          tools = Enum.reject(pin.snapshot["tools"], &MapSet.member?(pin.blocked, &1["name"]))
          discovery = %{discovery(state) | pinned?: true, tasks?: pin.snapshot["tasks"]}
          {:cached_tools, tools, discovery, nil}
      end

    {:reply, reply, state}
  end

  def handle_call({:tools, _, {:verify_pin, check}, _}, _from, %{pin: %{check: current}} = state)
      when check != current,
      do: {:reply, {:error, :session_invalidated}, state}

  def handle_call(
        {:tools, page, mode, trace},
        from,
        %{ready: true, generation: generation} = state
      ) do
    case page do
      nil ->
        list_tools(state, from, trace, %{}, catalogue_mode(state, mode, :first))

      {client, ^generation, cursor} when client == self() and is_binary(cursor) ->
        list_tools(
          state,
          from,
          trace,
          %{"cursor" => cursor},
          catalogue_mode(state, mode, :next)
        )

      _ ->
        {:reply, {:error, :session_invalidated}, state}
    end
  end

  def handle_call({:remember_catalogue, candidate}, _from, %{ready: true} = state) do
    cache = CatalogueCache.remember(state.catalogue_cache, candidate, HTTP.now())
    {:reply, :ok, %{state | catalogue_cache: cache}}
  end

  def handle_call(
        {:mcp_catalogue_access, generation, id, credential},
        {worker, _} = from,
        %{ready: true, generation: generation} = state
      ) do
    case state.pending[id] do
      %{worker: ^worker, method: "tools/list", catalogue_mode: mode} = request ->
        state = observe_catalogue(state, credential)
        request = %{request | catalogue_revision: mode && state.catalogue_cache.revision}
        state = %{state | pending: Map.put(state.pending, id, request)}

        case mode do
          :reuse when not is_nil(state.catalogue_cache.snapshot) ->
            {:reply, :catalogue_hit, state}

          :reuse ->
            join_catalogue_flight(state, id, {:http, from})

          _ ->
            {:reply, :ok, state}
        end

      %{worker: ^worker, method: "tools/call", route_scope: scope, tool_name: name} ->
        state = observe_catalogue(state, credential)
        reply = with :ok <- check_route_scope(state, scope), do: pin_allows(state, name)
        {:reply, reply, state}

      _ ->
        {:reply, {:error, :session_invalidated}, state}
    end
  end

  def handle_call({:mcp_catalogue_access, _, _, _}, _from, state),
    do: {:reply, {:error, :session_invalidated}, state}

  def handle_call({request, trace}, from, state)
      when is_tuple(request) and
             elem(request, 0) in [:call_tool, :call_known_tool, :call_input_tool] do
    case pin_allows(state, elem(request, 1)) do
      :ok -> dispatch_call(request, trace, from, state)
      error -> {:reply, error, state}
    end
  end

  def handle_call({:task_request, method, id, deadline, trace}, from, %{ready: true} = state)
      when method in @task_methods do
    cond do
      not state.tasks? ->
        {:reply, {:error, :mcp_tasks_unavailable}, state}

      deadline && deadline <= HTTP.now() ->
        {:reply, {:error, :timeout}, state}

      true ->
        {:noreply,
         http_request(state, method, %{"taskId" => id}, from, trace,
           tasks: true,
           deadline: deadline
         )}
    end
  end

  def handle_call(_call, _from, %__MODULE__{ready: false} = state),
    do: {:reply, {:error, :not_ready}, state}

  defp dispatch_call(_request, _trace, _from, %{ready: false} = state),
    do: {:reply, {:error, :not_ready}, state}

  defp dispatch_call({:call_tool, name, args}, trace, from, %{http: nil} = state) do
    call_stdio(state, from, trace, name, args, nil)
  end

  defp dispatch_call({:call_tool, name, args}, trace, from, state) do
    cond do
      not http_tool_args?(name, args) -> {:reply, {:error, :invalid_request}, state}
      state.protocol_version == Modern.version() -> {:reply, {:discover_routing, self()}, state}
      true -> call_http(state, from, trace, name, args, %{}, nil, nil)
    end
  end

  defp dispatch_call(
         {:call_known_tool, name, args, _, validator, nil, _},
         trace,
         from,
         %{http: nil} = state
       ) do
    call_stdio(state, from, trace, name, args, validator)
  end

  defp dispatch_call(
         {:call_known_tool, name, args, routing, validator, scope, tasks?},
         trace,
         from,
         %{http: http} = state
       )
       when not is_nil(http) do
    if http_tool_args?(name, args) do
      call_http(state, from, trace, name, args, routing, validator, scope, tasks?)
    else
      {:reply, {:error, :invalid_request}, state}
    end
  end

  defp dispatch_call(
         {:call_input_tool, name, args, routing, validator, tasks?, input, deadline},
         trace,
         from,
         %{protocol_version: "2026-07-28", http: http} = state
       )
       when not is_nil(http) do
    if http_tool_args?(name, args) do
      params = Map.merge(%{"name" => name, "arguments" => args}, input)

      wire_id =
        if map_size(input) > 0,
          do: "input-" <> Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)

      {:noreply,
       http_request(state, "tools/call", params, from, trace,
         routing: routing,
         validator: validator,
         tasks: tasks?,
         input: true,
         deadline: deadline,
         wire_id: wire_id
       )}
    else
      {:reply, {:error, :invalid_request}, state}
    end
  end

  defp pin_allows(%{pin: nil}, _), do: :ok

  defp pin_allows(%{pin: pin} = state, name) do
    cond do
      not state.ready or pin.scope !== catalogue_scope(state) ->
        {:error, :mcp_catalogue_unverified}

      pin.diagnostic && (pin.policy == :reject or MapSet.member?(pin.blocked, name)) ->
        {:error, pin.diagnostic}

      not MapSet.member?(pin.names, name) ->
        {:error, :mcp_tool_not_pinned}

      true ->
        :ok
    end
  end

  defp begin_pin_check(%{pin: pin} = state) do
    check = make_ref()
    {{:verify_pin, self(), check}, %{state | pin: %{pin | check: check, scope: nil}}}
  end

  defp finish_pin_check(%{pin: pin} = state, scope, declarations) do
    if state.tasks? === pin.snapshot["tasks"] do
      {drift, blocked} = Snapshot.compare(pin.snapshot, declarations)

      reply =
        case {drift, pin.policy} do
          {nil, _} -> :ok
          {error, :reject} -> {:error, error}
          {diagnostic, :serve_pinned} -> {:ok, diagnostic}
        end

      {reply,
       %{state | pin: %{pin | check: nil, scope: scope, diagnostic: drift, blocked: blocked}}}
    else
      {{:error, :mcp_tasks_unavailable}, state}
    end
  end

  defp catalogue_scope(state), do: {state.generation, state.catalogue_cache.revision}

  @impl true
  def handle_cast({:catalogue_finished, id}, state),
    do: {:noreply, complete_catalogue_flight(state, id)}

  # A bound discovery creates executable definitions for C7. It always reads
  # the peer; only direct routing on that client can use the catalogue cache.
  defp catalogue_mode(%{execution_binding: binding}, :discover, _) when binding != :unbound,
    do: nil

  defp catalogue_mode(_state, :snapshot, _), do: :fresh
  defp catalogue_mode(_state, {:verify_pin, _}, _), do: :fresh
  defp catalogue_mode(_state, :refresh_route, _), do: :fill
  defp catalogue_mode(_state, _mode, :first), do: :reuse
  defp catalogue_mode(_state, _mode, :next), do: :fill

  defp list_tools(%{http: nil} = state, from, trace, params, mode) do
    state = observe_catalogue(state, :fixed)

    if mode == :reuse and state.catalogue_cache.snapshot do
      {:reply, cached_tools(state), state}
    else
      revision = mode && state.catalogue_cache.revision

      {:noreply,
       stdio_request(state, "tools/list", params, from, trace,
         catalogue: revision,
         catalogue_mode: mode,
         single_flight: mode == :reuse
       )}
    end
  end

  defp list_tools(state, from, trace, params, mode),
    do: {:noreply, http_request(state, "tools/list", params, from, trace, catalogue: mode)}

  defp observe_catalogue(state, credential) do
    endpoint = if state.http, do: state.http.url, else: state.transport_ref
    identity = {endpoint, state.protocol_version, state.session, state.generation, credential}

    cache =
      state.catalogue_cache
      |> CatalogueCache.observe(identity)
      |> CatalogueCache.expire(HTTP.now())

    set_catalogue(state, cache)
  end

  defp set_catalogue(state, cache) do
    changed? = state.catalogue_cache.revision != cache.revision
    state = %{state | catalogue_cache: cache}
    if changed?, do: release_catalogue_flight(state, :catalogue_stale), else: state
  end

  # The owner admits waiters after the transport proves its identity. They keep
  # their own caller monitor and request timer while the leader traverses pages.
  defp join_catalogue_flight(state, id, waiter) do
    {caller, _} = state.pending[id].from

    case state.catalogue_flight do
      nil ->
        flight = %{id: id, caller: caller, monitor: Process.monitor(caller)}
        state = put_in(state.pending[id][:catalogue_flight], id)
        {:reply, :ok, %{state | catalogue_flight: flight}}

      %{caller: ^caller} ->
        {:reply, :ok, state}

      _ ->
        {:noreply, put_in(state.pending[id][:catalogue_waiter], waiter)}
    end
  end

  defp complete_catalogue_flight(%{catalogue_flight: %{id: id}} = state, id) do
    cache = CatalogueCache.expire(state.catalogue_cache, HTTP.now())
    reply = if cache.snapshot, do: :catalogue_hit, else: :ok
    release_catalogue_flight(%{state | catalogue_cache: cache}, reply)
  end

  defp complete_catalogue_flight(state, _id), do: state

  defp release_catalogue_flight(%{catalogue_flight: nil} = state, _reply), do: state

  defp release_catalogue_flight(state, reply) do
    state = clear_catalogue_flight(state)

    Enum.reduce(state.pending, state, fn {id, request}, state ->
      case request[:catalogue_waiter] do
        {:http, from} ->
          GenServer.reply(from, reply)
          update_in(state.pending[id], &Map.delete(&1, :catalogue_waiter))

        {:stdio, trace} when reply == :ok ->
          if Process.read_timer(request.timer),
            do: dispatch_stdio_request(state, id, %{}, trace),
            else: finish_pending(state, id, {:error, :timeout})

        {:stdio, _trace} when reply == :catalogue_hit ->
          finish_pending(state, id, cached_tools(state))

        {:stdio, _trace} ->
          finish_pending(state, id, reply)

        nil ->
          state
      end
    end)
  end

  defp clear_catalogue_flight(%{catalogue_flight: nil} = state), do: state

  defp clear_catalogue_flight(state) do
    Process.demonitor(state.catalogue_flight.monitor, [:flush])
    %{state | catalogue_flight: nil}
  end

  defp check_route_scope(_state, nil), do: :ok

  defp check_route_scope(%{catalogue_cache: %{revision: revision}}, {revision, expires_at}) do
    if is_nil(expires_at) or expires_at > HTTP.now(), do: :ok, else: :catalogue_stale
  end

  defp check_route_scope(_state, _scope), do: :catalogue_stale

  defp call_stdio(state, from, trace, name, arguments, validator) do
    params = %{"name" => name, "arguments" => arguments || %{}}
    {:noreply, stdio_request(state, "tools/call", params, from, trace, validator: validator)}
  end

  defp call_http(state, from, trace, name, arguments, routing, validator, scope, tasks? \\ false) do
    params = %{"name" => name, "arguments" => arguments}

    {:noreply,
     http_request(state, "tools/call", params, from, trace,
       routing: routing,
       validator: validator,
       route_scope: scope,
       tasks: tasks?
     )}
  end

  defp http_tool_args?(name, args), do: is_binary(name) and name != "" and is_non_struct_map(args)

  # Incoming data from the transport (Port or injected ref). Buffer + split lines.
  @impl true
  def handle_info({:mcp_http, generation, id, worker, result}, %{generation: generation} = state) do
    case state.pending[id] do
      %{worker: ^worker, deadline: deadline, method: method} = request ->
        result =
          if HTTP.now() >= deadline or result == {:error, :timeout},
            do: http_timeout(request),
            else: result

        state = http_result(state, id, result)
        if method == :delete, do: {:stop, :normal, state}, else: {:noreply, state}

      _ ->
        case state.controls[id] do
          %{worker: ^worker} ->
            state = remove_control(state, id)

            if result == {:error, :session_expired},
              do: {:noreply, invalidate_session(state)},
              else: {:noreply, state}

          _ ->
            {:noreply, state}
        end
    end
  end

  def handle_info({:mcp_http, _, _, _, _}, state), do: {:noreply, state}

  def handle_info(
        {:mcp_catalogue_changed, generation, id, worker},
        %{generation: generation} = state
      ) do
    case state.pending[id] do
      %{worker: ^worker} -> {:noreply, invalidate_catalogue(state)}
      _ -> {:noreply, state}
    end
  end

  def handle_info(
        {ref, {:data, chunk}},
        %__MODULE__{http: nil, transport_ref: ref, ready: true} = state
      ) do
    {lines, state, frame_error} = receive_frames(state, chunk)
    {state, send_error} = dispatch_lines(lines, state, state, &dispatch_stdio_event/2)

    if reason = send_error || frame_error do
      close_transport(state)
      {:noreply, fail_all(state, reason)}
    else
      {:noreply, state}
    end
  end

  # Transport exited — fail any pending callers and mark not-ready. The client
  # process is left alive (ready: false) so the host can observe the failure and
  # shut it down cleanly, rather than racing a reply against an EXIT.
  def handle_info(
        {ref, {:exit_status, status}},
        %__MODULE__{http: nil, transport_ref: ref} = state
      ) do
    close_transport(state)
    {:noreply, fail_all(state, {:server_exited, status})}
  end

  def handle_info({ref, {:eof, _}}, %__MODULE__{http: nil, transport_ref: ref} = state) do
    close_transport(state)
    {:noreply, fail_all(state, :eof)}
  end

  def handle_info({ref, :eof}, %__MODULE__{http: nil, transport_ref: ref} = state) do
    close_transport(state)
    {:noreply, fail_all(state, :eof)}
  end

  def handle_info({:EXIT, ref, reason}, %__MODULE__{transport_ref: ref} = state)
      when is_port(ref) do
    {:noreply, fail_all(state, {:port_exited, reason})}
  end

  # Preserve ordinary link semantics for links other than the owned transport.
  # Parent exits are normally consumed by GenServer itself, before handle_info.
  def handle_info({:EXIT, _from, :normal}, state), do: {:noreply, state}
  def handle_info({:EXIT, _from, reason}, state), do: {:stop, reason, state}

  def handle_info({:timeout, timer, {:request_timeout, id}}, state) do
    case Map.get(state.pending, id) do
      %{timer: ^timer, method: :delete} = request ->
        {:stop, :normal, finish_pending(state, id, http_timeout(request))}

      %{timer: ^timer} = request ->
        {:noreply, finish_pending(state, id, http_timeout(request))}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:DOWN, monitor, :process, _pid, _reason}, state) do
    cond do
      id = state.workers[monitor] ->
        pending = state.pending[id]

        result =
          cond do
            HTTP.now() >= pending.deadline -> http_timeout(pending)
            HTTP.abandon(pending.dispatch_gate) -> {:error, :http_worker_down}
            true -> {:error, :http_transport_error}
          end

        state = finish_pending(state, id, result)
        if pending.method == :delete, do: {:stop, :normal, state}, else: {:noreply, state}

      id = state.monitors[monitor] ->
        method = state.pending[id].method
        state = finish_pending(state, id, :no_reply)
        if method == :delete, do: {:stop, :normal, state}, else: {:noreply, state}

      match?(%{monitor: ^monitor}, state.catalogue_flight) ->
        id = state.catalogue_flight.id

        state =
          if is_map_key(state.pending, id),
            do: finish_pending(state, id, :no_reply),
            else: complete_catalogue_flight(state, id)

        {:noreply, state}

      true ->
        case Enum.find(state.controls, fn {_, control} -> control.monitor == monitor end) do
          {id, _} -> {:noreply, remove_control(state, id)}
          nil -> {:noreply, state}
        end
    end
  end

  def handle_info(_msg, state), do: {:noreply, state}

  defp http_timeout(request) do
    if HTTP.abandon(Map.get(request, :dispatch_gate)),
      do: {:error, :timeout},
      else: {:error, :http_pre_dispatch_timeout}
  end

  @impl true
  def terminate(reason, state) do
    fail_all(state, {:client_stopped, reason})
    stop_controls(state)
    close_transport(state)
    :ok
  end

  defp close_transport(%{transport_ref: ref}) when is_port(ref) do
    Port.close(ref)
    :ok
  rescue
    ArgumentError -> :ok
  end

  defp close_transport(_), do: :ok

  # ---------------------------------------------------------------------------
  # Request machinery
  # ---------------------------------------------------------------------------

  # A synchronous request used during init (before the GenServer loop is serving
  # calls): we send and then receive the matching response inline.
  defp request_sync(state, method, params, trace) do
    id = state.id
    deadline = System.monotonic_time(:millisecond) + state.timeout
    span = Trace.start_client(trace, method, params, id, params["protocolVersion"], :stdio)

    result =
      with {:ok, iod} <- encode_request(id, method, Trace.inject(params, span)),
           :ok <- send_data(state, iod) do
        await_response(%{state | id: id + 1}, id, deadline)
      end

    Trace.finish_client(span, result)
    result
  end

  # Store the caller and send. Replies arrive later in handle_info/2.
  defp stdio_request(state, method, params, from, trace, contract) do
    if map_size(state.pending) >= state.max_pending do
      GenServer.reply(from, {:error, :busy})
      state
    else
      id = state.id
      monitor = Process.monitor(elem(from, 0))
      timer = :erlang.start_timer(state.timeout, self(), {:request_timeout, id})

      pending = %{
        from: from,
        method: method,
        monitor: monitor,
        timer: timer,
        image?: image_request?(state, method, params),
        result_validator: contract[:validator],
        catalogue_mode: contract[:catalogue_mode],
        catalogue_revision: contract[:catalogue]
      }

      state = %{
        state
        | id: id + 1,
          pending: Map.put(state.pending, id, pending),
          monitors: Map.put(state.monitors, monitor, id)
      }

      if contract[:single_flight] do
        case join_catalogue_flight(state, id, {:stdio, trace}) do
          {:reply, :ok, state} -> dispatch_stdio_request(state, id, params, trace)
          {:noreply, state} -> state
        end
      else
        dispatch_stdio_request(state, id, params, trace)
      end
    end
  end

  defp dispatch_stdio_request(state, id, params, trace) do
    method = state.pending[id].method
    trace = if state.trace?, do: trace

    {span, owned_span} =
      Trace.dispatch_client(trace, method, params, id, state.protocol_version, :stdio)

    state =
      update_in(
        state.pending[id],
        &(&1 |> Map.delete(:catalogue_waiter) |> Map.put(:span, owned_span))
      )

    with {:ok, iod} <- encode_request(id, method, Trace.inject(params, span)),
         :ok <- send_data(state, iod) do
      state
    else
      {:error, reason} -> finish_pending(state, id, {:error, reason})
    end
  end

  defp encode_request(id, method, params) do
    {:ok, Protocol.encode_request(id, method, params)}
  rescue
    error -> {:error, {:encode_failed, error}}
  end

  defp send_data(state, iod) do
    case state.send_fun.(state.transport_ref, iod) do
      {:error, reason} -> {:error, {:send_failed, reason}}
      false -> {:error, {:send_failed, :rejected}}
      _ -> :ok
    end
  rescue
    error -> {:error, {:send_failed, {:exception, error}}}
  catch
    kind, reason -> {:error, {:send_failed, {kind, reason}}}
  end

  # Selective receive leaves other transports and unrelated mailbox messages
  # untouched. Preserve a trailing partial frame when initialize completes.
  defp await_response(%{transport_ref: ref, parent: parent} = state, id, deadline) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining <= 0 do
      {:error, :timeout}
    else
      receive do
        {^ref, {:data, chunk}} ->
          {lines, state, frame_error} = receive_frames(state, chunk)

          # The peer may send more server requests in the initialize response chunk.
          case dispatch_lines(lines, state, :none, fn
                 :none, {:reply, ^id, reply} -> reply
                 found, _ -> found
               end) do
            {_, reason} when reason != nil -> {:error, reason}
            {{:ok, result}, nil} -> {:ok, result, state, frame_error}
            {{:error, _} = error, nil} -> error
            {:none, nil} when frame_error != nil -> {:error, frame_error}
            {:none, nil} -> await_response(state, id, deadline)
          end

        {:EXIT, ^ref, reason} when is_port(ref) ->
          {:error, {:port_exited, reason}}

        {:EXIT, ^parent, reason} when is_pid(parent) ->
          {:error, {:linked_exit, reason}}

        {:EXIT, _from, reason} when reason != :normal ->
          {:error, {:linked_exit, reason}}

        {^ref, {:exit_status, status}} ->
          {:error, {:server_exited, status}}

        {^ref, :eof} ->
          {:error, :eof}

        {^ref, {:eof, _}} ->
          {:error, :eof}
      after
        remaining -> {:error, :timeout}
      end
    end
  end

  defp dispatch_lines(lines, state, acc, on_reply, send_error \\ nil)

  defp dispatch_lines([], _state, acc, _on_reply, send_error), do: {acc, send_error}

  defp dispatch_lines([line | rest], state, acc, on_reply, send_error) do
    case Protocol.decode(line) do
      {kind, id}
      when kind in [:ping, :unsupported_request, :invalid_request] and is_nil(send_error) ->
        response = Protocol.server_request_response(kind, id)

        case send_data(state, [Jason.encode_to_iodata!(response), "\n"]) do
          :ok -> dispatch_lines(rest, state, acc, on_reply, nil)
          {:error, reason} -> dispatch_lines(rest, state, acc, on_reply, reason)
        end

      {:response, id, result} ->
        event = {:reply, id, {:ok, result}}
        dispatch_lines(rest, state, on_reply.(acc, event), on_reply, send_error)

      {:error_response, id, error} ->
        event = {:reply, id, error_reply(error)}
        dispatch_lines(rest, state, on_reply.(acc, event), on_reply, send_error)

      {:notification, "notifications/tools/list_changed", _} ->
        dispatch_lines(rest, state, on_reply.(acc, :catalogue_changed), on_reply, send_error)

      _ ->
        dispatch_lines(rest, state, acc, on_reply, send_error)
    end
  end

  # Server data/strings can contain credentials. Expose only the code, as HTTP.
  defp error_reply(%{"code" => code}), do: {:error, {:jsonrpc_error, code}}
  defp error_reply(reason), do: {:error, reason}

  defp dispatch_stdio_event(state, {:reply, id, reply}) do
    case state.pending[id] do
      %{catalogue_waiter: {:stdio, _}} -> state
      _ -> finish_pending(state, id, reply)
    end
  end

  defp dispatch_stdio_event(state, :catalogue_changed), do: invalidate_catalogue(state)

  defp finish_pending(%{pending: pending} = state, id, reply) do
    case Map.pop(pending, id) do
      {nil, _} ->
        state

      {%{from: from, method: method, timer: timer, monitor: monitor} = request, pending} ->
        Process.cancel_timer(timer)
        Process.demonitor(monitor, [:flush])
        state = %{state | pending: pending, monitors: Map.delete(state.monitors, monitor)}
        state = maybe_invalidate_catalogue(state, method, reply)

        reply_to_caller =
          if reply == :no_reply, do: :no_reply, else: map_reply(method, reply, state, request)

        Trace.finish_client(Map.get(request, :span), reply_to_caller)
        if reply_to_caller != :no_reply, do: GenServer.reply(from, reply_to_caller)

        state = finish_http_worker(state, id, request, reply)

        if not match?({:ok, _, _, _, %{flight: ^id}, _}, reply_to_caller),
          do: complete_catalogue_flight(state, id),
          else: state
    end
  end

  defp finish_http_worker(state, id, %{worker: worker} = request, reply) do
    sent? = HTTP.abandon(request.dispatch_gate)
    Process.exit(worker, :kill)
    Process.demonitor(request.worker_monitor, [:flush])
    state = %{state | workers: Map.delete(state.workers, request.worker_monitor)}

    if sent? and reply in [:no_reply, {:error, :timeout}] and is_binary(request.method),
      do: cancel_request(state, id, request.trace_context),
      else: state
  end

  defp finish_http_worker(state, _id, _request, _reply), do: state

  defp image_request?(state, "tools/call", %{"name" => name}),
    do: MapSet.member?(state.image_tools, name)

  defp image_request?(_, _, _), do: false

  # The protocol uses -32602 for both unknown tools and invalid parameters.
  # Refresh conservatively after a confirmed rejection, without retaining the
  # peer's error text or retrying a tool effect.
  defp maybe_invalidate_catalogue(state, "tools/call", {:error, {:jsonrpc_error, code}})
       when code in [-32602, -32601, -32020],
       do: invalidate_catalogue(state)

  defp maybe_invalidate_catalogue(state, _method, _reply), do: state

  defp invalidate_catalogue(state),
    do: set_catalogue(state, CatalogueCache.invalidate(state.catalogue_cache))

  defp map_reply("tools/call", :catalogue_stale, _state, _request), do: :catalogue_stale

  defp map_reply(method, reply, state, request) do
    case method do
      "tools/list" ->
        map_tools_reply(reply, state, request)

      "tools/call" ->
        reply
        |> tools_call_reply(request, state.protocol_version == Modern.version())
        |> unconfirmed_result(state)

      _ ->
        transport_receipt(reply)
    end
  rescue
    _ ->
      case method do
        "tools/list" -> {:error, :invalid_tools}
        "tools/call" -> {:error, {:result_unconfirmed, :invalid_tool_result}}
        _ -> {:error, :invalid_jsonrpc}
      end
  end

  defp cached_tools(state) do
    cache = state.catalogue_cache

    {:cached_tools, cache.snapshot.specs, discovery(state),
     {cache.revision, cache.snapshot.expires_at}}
  end

  defp discovery(state) do
    %{
      client: self(),
      binding: state.execution_binding,
      image_tools: state.image_tools,
      pinned?: false,
      scope: catalogue_scope(state),
      version: state.protocol_version,
      modern?: state.protocol_version == Modern.version(),
      tasks?: state.tasks?,
      trace:
        if(state.trace?, do: {state.protocol_version, if(state.http, do: :http, else: :stdio)})
    }
  end

  defp map_tools_reply({:ok, _}, state, %{catalogue_mode: :fresh, catalogue_revision: revision})
       when revision != state.catalogue_cache.revision,
       do: :catalogue_stale

  defp map_tools_reply({:ok, %{"tools" => tools} = result}, state, request) when is_list(tools) do
    case result["nextCursor"] do
      next when is_nil(next) or is_binary(next) ->
        # The caller bounds the whole catalogue across pages.
        page = if is_binary(next), do: {self(), state.generation, next}

        hint =
          if request.catalogue_mode != :fresh,
            do: CatalogueCache.page_hint(result, request.catalogue_revision)

        discovery = discovery(state)

        discovery =
          if hint && request[:catalogue_flight],
            do: Map.put(discovery, :flight, request.catalogue_flight),
            else: discovery

        {:ok, ExAgent.Retention.detach_slices(tools), page, state.http && state.http.max_tools,
         discovery, hint}

      _ ->
        {:error, :invalid_tools}
    end
  end

  defp map_tools_reply({:ok, _}, _state, _request), do: {:error, :invalid_tools}

  defp map_tools_reply({:error, {:result_unconfirmed, reason}}, _state, _request),
    do: {:error, reason}

  defp map_tools_reply(reply, _state, _request), do: reply

  defp tools_call_reply(
         {:ok, %{"resultType" => "task"} = result},
         %{tasks?: true} = request,
         true
       ) do
    with {:ok, task} <- Protocol.created_task(result) do
      projection = {request.image?, request.result_validator}
      {:remote_task, self(), task, request.deadline, projection}
    end
  end

  defp tools_call_reply({:ok, %{"resultType" => "input_required"} = result}, _, true) do
    case Input.parse_round(result) do
      {:ok, round} -> {:error, {:input_required, round}}
      {:error, :invalid_mcp_input} -> {:error, {:result_unconfirmed, :invalid_mcp_input}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp tools_call_reply({:ok, result}, request, modern?),
    do: Protocol.project_tool_result(result, request.image?, modern?, request.result_validator)

  defp tools_call_reply({:error, _} = e, _, _), do: e

  defp unconfirmed_result({:error, reason}, %{http: nil})
       when reason in [:invalid_jsonrpc, :duplicate_json_key],
       do: {:error, {:result_unconfirmed, reason}}

  defp unconfirmed_result({:error, reason}, _state)
       when reason in [:invalid_tool_result, :invalid_task_result],
       do: {:error, {:result_unconfirmed, reason}}

  defp unconfirmed_result({:error, {:send_failed, _} = reason}, _state),
    do: {:error, {:result_unconfirmed, reason}}

  defp unconfirmed_result(reply, _state), do: transport_receipt(reply)

  defp transport_receipt({:error, reason})
       when reason in [:timeout, :http_worker_down, :session_invalidated],
       do: {:error, {:result_unconfirmed, reason}}

  defp transport_receipt(reply), do: reply

  defp map_tools(specs, discovery, prepare) do
    Enum.reduce_while(specs, {:ok, []}, fn %{"name" => name} = spec, {:ok, acc} ->
      case prepare.(spec, discovery) do
        {:ok, value} -> {:cont, {:ok, [{name, value} | acc]}}
        {:error, :invalid_tools} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, entries} -> {:ok, Enum.reverse(entries)}
      error -> error
    end
  rescue
    _ -> {:error, :invalid_tools}
  end

  defp discovered_tool(%{"name" => name} = spec, discovery) do
    case if(discovery.modern?, do: Routing.declarations(spec["inputSchema"]), else: {:ok, %{}}) do
      {:ok, routing} ->
        with {:ok, validator} <- result_validator(spec, discovery.modern?) do
          image? = MapSet.member?(discovery.image_tools, name)
          tool = build_tool(spec, discovery, routing, validator, image?)
          {:ok, with_input(%{tool | mcp_pinned: discovery.pinned?}, discovery, routing)}
        end

      {:error, _} ->
        {:ok, nil}
    end
  end

  defp with_input(tool, %{modern?: true} = discovery, routing) do
    %{client: client, trace: trace, tasks?: tasks?} = discovery
    name = tool.name

    input = fn ctx, args, {params, number}, validator ->
      mode = if tasks?, do: task_mode(ctx), else: :sync

      call_discovered_tool(
        client,
        name,
        args,
        routing,
        validator,
        trace,
        mode,
        {params, number, ctx.deadline}
      )
    end

    %{tool | mcp_input: {tool.call, input}}
  end

  defp with_input(tool, _discovery, _routing), do: tool

  defp result_validator(%{"outputSchema" => %{"type" => "object"} = schema}, _) do
    case Tool.Validator.prepare(schema) do
      {:ok, validator} -> {:ok, validator}
      {:error, _} -> {:error, :invalid_tools}
    end
  end

  # July accepts other schema roots on the wire. Only the object contract is
  # imported in this client.
  defp result_validator(%{"outputSchema" => schema}, true) when is_map(schema), do: {:ok, nil}
  defp result_validator(%{"outputSchema" => _}, _), do: {:error, :invalid_tools}
  defp result_validator(_, _), do: {:ok, nil}

  defp build_tool(spec, %{tasks?: true} = discovery, routing, validator, image?) do
    %{client: client, trace: trace, binding: binding} = discovery
    spec = if validator, do: spec, else: Map.delete(spec, "outputSchema")

    call = fn name, ctx, args ->
      call_discovered_tool(client, name, args, routing, validator, trace, task_mode(ctx))
    end

    reconcile = fn _key, %{"task_id" => id} ->
      Tasks.reconcile_result(client, id, {image?, validator})
    end

    tool = Protocol.to_tool(spec, call, binding, reconcile)

    cond do
      validator ->
        schema = tool.result_schema

        %{
          tool
          | execution_binding: Binding.with_output_schema(binding, schema),
            prepared_result_validator: {schema, validator}
        }

      image? ->
        %{tool | result_mode: :multimodal}

      true ->
        tool
    end
  end

  defp build_tool(spec, discovery, routing, validator, image?) do
    %{client: client, trace: trace} = discovery
    legacy_spec = Map.delete(spec, "outputSchema")
    legacy_call = &call_discovered_tool(client, &1, &2, routing, nil, trace)

    legacy = Protocol.to_tool(legacy_spec, legacy_call, discovery.binding)
    legacy = if image?, do: %{legacy | result_mode: :multimodal}, else: legacy

    if validator do
      call = &call_discovered_tool(client, &1, &2, routing, validator, trace)
      tool = Protocol.to_tool(spec, call, discovery.binding)
      schema = tool.result_schema

      %{
        tool
        | execution_binding: Binding.with_output_schema(tool.execution_binding, schema),
          prepared_result_validator: {schema, validator},
          mcp_legacy_result: {schema, tool.call, legacy.call, legacy.result_mode}
      }
    else
      legacy
    end
  end

  defp task_mode(%{continuation: nil}), do: :wait

  # Workflow leaves and delegated runs have a parent. Only the durable
  # agent root can pause on an external deferral.
  defp task_mode(%{parent_run_id: nil}), do: :defer
  defp task_mode(_), do: :sync

  defp call_discovered_tool(
         client,
         name,
         args,
         routing,
         validator,
         trace,
         mode \\ :sync,
         input \\ nil
       ) do
    request =
      case input do
        {params, _, deadline} ->
          {:call_input_tool, name, args, routing, validator, mode != :sync, params, deadline}

        nil ->
          {:call_known_tool, name, args, routing, validator, nil, mode != :sync}
      end

    Trace.tool_call(trace, name, fn span ->
      client
      |> request_tool(request, span)
      |> Tasks.complete(mode)
    end)
    |> tool_receipt()
    |> case do
      {:tool_result_schema_error, _} ->
        {:tool_error, Tool.Result.schema_error()}

      {:error, {:input_required, round}} when not is_nil(input) ->
        Input.defer(round, elem(input, 1))

      {:error, {:input_required, _}} ->
        {:tool_error, "The MCP peer requires a durable input continuation."}

      {:error, :unsupported_mcp_input} ->
        {:tool_error, "The MCP peer requested unsupported input."}

      {:error, {:result_unconfirmed, cause}} ->
        {:unknown, cause}

      {:error, :result_unconfirmed} ->
        {:unknown, :result_unconfirmed}

      reply ->
        reply
    end
  end

  defp fail_all(state, reason) do
    state = %{state | ready: false, buffer: "", catalogue_cache: %CatalogueCache{}}
    state = clear_catalogue_flight(state)

    Enum.reduce(Map.keys(state.pending), state, fn id, state ->
      finish_pending(state, id, {:error, {:result_unconfirmed, reason}})
    end)
  end

  defp http_request(state, method, params, from, trace, contract \\ []) do
    if map_size(state.pending) >= state.max_pending do
      GenServer.reply(from, {:error, :busy})
      state
    else
      id = state.id
      timeout = if method == :delete, do: state.http.control_timeout, else: state.timeout
      now = HTTP.now()
      deadline = min(now + timeout, contract[:deadline] || now + timeout)
      tasks? = state.tasks? and contract[:tasks] == true
      trace = if state.trace?, do: trace

      config =
        state.http
        |> HTTP.request_config(state.execution_binding)
        |> Map.merge(%{trace: trace, tasks?: tasks?, input?: contract[:input] == true})

      config =
        if method in ["tools/list", "tools/call"] do
          Map.put(
            config,
            :catalogue_observer,
            {self(), state.generation, id, state.catalogue_key}
          )
        else
          config
        end

      session = state.session
      routing = Keyword.get(contract, :routing, %{})
      wire_id = contract[:wire_id] || id

      fun = fn ->
        case method do
          :initialize -> HTTP.initialize(config, id, deadline)
          :delete -> HTTP.delete(config, session, deadline)
          _ -> HTTP.request(config, method, params, wire_id, session, deadline, routing)
        end
      end

      {worker, worker_monitor} = HTTP.spawn_request(self(), state.generation, id, deadline, fun)
      monitor = Process.monitor(elem(from, 0))
      timer = :erlang.start_timer(max(1, deadline - now), self(), {:request_timeout, id})

      pending = %{
        from: from,
        method: method,
        image?: image_request?(state, method, params),
        result_validator: contract[:validator],
        tool_name: params["name"],
        catalogue_mode: contract[:catalogue],
        catalogue_revision: nil,
        route_scope: contract[:route_scope],
        tasks?: tasks?,
        timer: timer,
        monitor: monitor,
        worker: worker,
        worker_monitor: worker_monitor,
        dispatch_gate: Map.get(config, :dispatch_gate),
        trace_context: Trace.parent_context(trace),
        deadline: deadline
      }

      %{
        state
        | id: id + if(method == :initialize and config.auto_version?, do: 2, else: 1),
          pending: Map.put(state.pending, id, pending),
          monitors: Map.put(state.monitors, monitor, id),
          workers: Map.put(state.workers, worker_monitor, id)
      }
    end
  end

  defp http_result(state, id, {:error, reason} = error)
       when reason in [:session_expired, :session_invalidated],
       do: state |> finish_pending(id, error) |> invalidate_session()

  defp http_result(state, id, {:error, _} = error), do: finish_pending(state, id, error)

  defp http_result(state, id, :catalogue_hit) do
    revision = state.pending[id].catalogue_revision
    cache = CatalogueCache.expire(state.catalogue_cache, HTTP.now())
    state = %{state | catalogue_cache: cache}

    reply =
      if cache.revision == revision and cache.snapshot,
        do: cached_tools(state),
        else: :catalogue_stale

    finish_pending(state, id, reply)
  end

  defp http_result(state, id, :catalogue_stale), do: finish_pending(state, id, :catalogue_stale)

  defp http_result(state, id, {:ok, result, session, version}) do
    http = %{state.http | protocol_version: version, auto_version?: false}

    state = %{
      state
      | ready: true,
        session: session,
        http: http,
        execution_binding: Binding.protocol(state.execution_binding, version),
        protocol_version: version,
        tasks?: version == Modern.version() and http.tasks and Protocol.tasks_advertised?(result)
    }

    {reply, state} = if state.pin, do: begin_pin_check(state), else: {:ok, state}
    finish_pending(state, id, reply)
  end

  defp http_result(state, id, {:ok, result, _session}) do
    case state.pending[id].method do
      :delete ->
        finish_pending(state, id, :ok)

      "tools/list" ->
        finish_pending(state, id, HTTPMessage.tools(result, state.http.max_tools))

      _method ->
        finish_pending(state, id, {:ok, result})
    end
  end

  defp invalidate_session(state) do
    state = state |> fail_all(:session_invalidated) |> stop_controls()
    %{state | session: nil, generation: state.generation + 1}
  end

  defp cancel_request(state, request_id, trace) do
    if state.http.protocol_version != Modern.version() and
         map_size(state.controls) < state.http.max_control_workers do
      id = make_ref()
      deadline = HTTP.now() + state.http.control_timeout

      config =
        state.http |> HTTP.request_config(state.execution_binding) |> Map.put(:trace, trace)

      session = state.session

      {worker, monitor} =
        HTTP.spawn_request(self(), state.generation, id, deadline, fn ->
          HTTP.notification(
            config,
            "notifications/cancelled",
            %{"requestId" => request_id},
            session,
            deadline
          )
        end)

      %{state | controls: Map.put(state.controls, id, %{worker: worker, monitor: monitor})}
    else
      state
    end
  end

  defp remove_control(state, id) do
    {control, controls} = Map.pop(state.controls, id)
    Process.exit(control.worker, :kill)
    Process.demonitor(control.monitor, [:flush])
    %{state | controls: controls}
  end

  defp stop_controls(state),
    do: Enum.reduce(Map.keys(state.controls), state, &remove_control(&2, &1))

  @impl true
  def format_status(status), do: ExAgent.Runtime.format_status(status, :redacted)

  defp receive_frames(state, chunk) do
    chunk = IO.iodata_to_binary(chunk)

    case split_lines(state.buffer, chunk, state.max_frame_bytes, []) do
      {:ok, lines, buffer} -> {lines, %{state | buffer: buffer}, nil}
      {:error, reason, lines} -> {lines, %{state | buffer: ""}, reason}
    end
  rescue
    ArgumentError -> {[], %{state | buffer: ""}, :invalid_transport_data}
  end

  defp split_lines(buffer, chunk, limit, lines) do
    case :binary.match(chunk, "\n") do
      {index, 1} when byte_size(buffer) + index <= limit ->
        {line, <<"\n", rest::binary>>} = :erlang.split_binary(chunk, index)
        split_lines("", rest, limit, [buffer <> line | lines])

      :nomatch when byte_size(buffer) + byte_size(chunk) <= limit ->
        # A small trailing sub-binary must not retain a much larger input chunk.
        carry = if buffer == "", do: :binary.copy(chunk), else: buffer <> chunk
        {:ok, Enum.reverse(lines), carry}

      _ ->
        {:error, {:frame_too_large, limit}, Enum.reverse(lines)}
    end
  end
end
