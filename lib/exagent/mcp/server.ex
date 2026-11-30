defmodule ExAgent.MCP.Server do
  @moduledoc stability: :stable
  @moduledoc """
  A host-owned MCP tools server for the Streamable HTTP Plug.

  **Stability — Stable.**

  Supervise one server per static catalogue. Legacy transports pass decoded JSON to
  `handle/4`. Each successful initialization creates a principal-bound session.
  Calls execute in linked workers so another request can ping, cancel or delete
  a session while a tool runs. Losing an HTTP connection does not replay or
  cancel a call. Restarting the server discards its sessions.
  A `2026-07-28` Plug dispatches independently of sessions and applies the tool
  deadline, payload limits and concurrency controls on its own replica.

  Export `ExAgent.Tool` function tools with `:tools`. Set a tool's
  `:result_schema` with explicit `"type": "object"` to return validated
  `structuredContent` alongside JSON text. Invalid `x-mcp-header` declarations
  in the input schema raise at startup. Supply `:capabilities` for before-
  and after-tool hooks (including `ExAgent.Tool.OutputLimit`), `ExAgent.Guardrail`
  tool stages and `:permissions` for admission by name and validated arguments. A tool-input tripwire
  returns `isError` without running the tool; a tool-output tripwire withholds a
  confirmed result behind a JSON-RPC error. Input and output guardrails raise. The authenticated actor becomes `RunContext.deps`.
  With `:elicitation` enabled, the authenticated MCP client may authorize a
  single legacy call on its live POST stream.
  To request approval on the stateless Plug, configure the candidate
  `:mrtr_approval` option with a scoped atomic `:store`, a stable endpoint
  `:id`, at least 32 secret bytes as `:key`, and optional `:ttl_ms` (300,000).
  Replicas share these settings. The Store's admission CAS allows a fresh
  approval receipt to authorize one dispatch. Use a durable Store across nodes.
  Each principal has 256 live receipts within an endpoint, and the endpoint
  has a ceiling of 1,024. At capacity the Plug returns HTTP 400 with JSON-RPC
  `-32040` and `data.scope` (`"principal"` or `"endpoint"`) plus
  `data.retryable: true`. Capacity expires with the receipts' signed states.
  Supply static text `:resources` and `:prompts` to publish their catalogues.
  Set `:catalog_policy` to a host callback that returns the names or resource
  URIs visible to the authenticated principal for each catalogue request.
  See `t:catalog_policy/0` for the callback contract. The default is `nil`,
  which exposes all configured entries. `:catalog_policy_timeout` (1,000 ms)
  bounds each check. Up to `:max_calls` checks may run alongside the tool pool.
  A host can set `:on_validation_error` to a function of the tool name and the
  full argument validation diagnostic. It runs in the tool worker. Diagnostics
  can include private values introduced by hooks.

  Options also include OTP `:name`, `:max_sessions` (128), `:session_ttl`
  (absolute lifetime, 300_000 ms), `:max_calls` (32 concurrent calls across
  sessions), `:max_calls_per_minute` (120 admissions per session window),
  `:timeout` (30_000 ms, shortened by a tool timeout),
  `:page_size` (64 tools) and `:max_payload_bytes` (1 MiB post-decode).
  Saturation rejects immediately. An exclusive tool requires an idle server.
  """
  use GenServer

  alias ExAgent.{CallTimeout, Options, Permissions, Retention, ServerCall, Tool, UsageLimits}
  alias ExAgent.MCP.{Modern, Protocol, Routing, Trace}
  alias ExAgent.MCP.Server.{Catalog, Exchange, InputApproval, Tools}
  alias ExAgent.Observability.OpenTelemetry, as: OTel
  alias ExAgent.Run.Config

  @options [
    :tools,
    :name,
    on_validation_error: nil,
    catalog_policy: nil,
    catalog_policy_timeout: 1_000,
    elicitation: false,
    mrtr_approval: nil,
    resources: [],
    prompts: [],
    capabilities: [],
    permissions: %Permissions{},
    max_sessions: 128,
    session_ttl: 300_000,
    max_calls: 32,
    max_calls_per_minute: 120,
    timeout: 30_000,
    page_size: 64,
    max_payload_bytes: 1_048_576
  ]

  @catalog_methods ~w(tools/list tools/call resources/list resources/read resources/templates/list prompts/list prompts/get)

  @typedoc """
  A per-request policy for an authenticated principal and one catalogue kind.
  Return `{:ok, selectors}` with tool names, resource URIs or prompt names.
  Each selector is a nonempty UTF-8 string. An empty list hides all entries.
  Unknown selectors are ignored. A failure rejects the request before lookup.
  The deadline is absolute monotonic milliseconds. Use it to bound policy IO.
  """
  @type catalog_policy ::
          (%{principal: term(), kind: :tools | :resources | :prompts, deadline: integer()} ->
             {:ok, [String.t()]} | {:error, term()})

  @type session :: binary() | nil
  @type reply ::
          {:ok, session(), map() | nil}
          | {:error,
             :session_required | :unknown_session | :capacity | :unavailable | :result_unconfirmed}

  @doc "Start the session and call owner. Invalid options raise before the process starts."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    opts = Options.validate!(opts, "MCP.Server", @options, [:tools])
    config = Map.new(opts)

    limits = [
      :max_sessions,
      :session_ttl,
      :max_calls,
      :max_calls_per_minute,
      :timeout,
      :catalog_policy_timeout,
      :page_size
    ]

    for key <- limits do
      n = Map.fetch!(config, key)

      Options.check!(
        is_integer(n) and n in 1..4_294_967_295,
        "MCP.Server",
        key,
        "an integer from 1 to 4294967295"
      )
    end

    Options.check!(
      Retention.limit?(config.max_payload_bytes),
      "MCP.Server",
      :max_payload_bytes,
      "an integer from 1 to 67108864"
    )

    Options.check!(
      is_struct(config.permissions, Permissions),
      "MCP.Server",
      :permissions,
      "an ExAgent.Permissions struct"
    )

    Options.check!(is_boolean(config.elicitation), "MCP.Server", :elicitation, "a boolean")
    mrtr = InputApproval.config!(config.mrtr_approval)

    Options.check!(
      is_nil(config.catalog_policy) or is_function(config.catalog_policy, 1),
      "MCP.Server",
      :catalog_policy,
      "a function of arity 1 or nil"
    )

    Options.check!(
      is_nil(config.on_validation_error) or is_function(config.on_validation_error, 2),
      "MCP.Server",
      :on_validation_error,
      "a two-argument host callback"
    )

    Config.capabilities!(config.capabilities)
    guardrails = ExAgent.Run.Capabilities.guardrails!(config.capabilities)

    # An endpoint has no model input or final output: only tool stages apply.
    Options.check!(
      Enum.all?(guardrails, &(&1.stage in [:tool_input, :tool_output])),
      "MCP.Server",
      :capabilities,
      "guardrails limited to the :tool_input and :tool_output stages"
    )

    {tools, specs} = Tools.prepare!(config.tools, config.permissions)

    catalogues =
      for kind <- [:resources, :prompts], into: %{} do
        {kind, Catalog.new!(kind, config[kind], config.max_payload_bytes)}
      end

    advertised =
      for {kind, catalogue} <- catalogues,
          config.catalog_policy != nil or map_size(catalogue.entries) > 0,
          into: %{"tools" => %{}},
          do: {Atom.to_string(kind), %{}}

    catalogues =
      Map.merge(catalogues, %{
        tools: Catalog.build!(:tools, specs, tools, config.max_payload_bytes),
        resourceTemplates: Catalog.new!(:resourceTemplates, [], config.max_payload_bytes)
      })

    state = %{
      config:
        config
        |> Map.take([
          :capabilities,
          :elicitation,
          :max_payload_bytes,
          :on_validation_error
        ])
        |> Map.merge(%{guardrails: guardrails, mrtr_approval: mrtr}),
      limits: Map.take(config, limits),
      catalog_policy: config.catalog_policy,
      catalog_checks: %{},
      catalogues: catalogues,
      advertised: advertised,
      sessions: %{},
      pending: %{}
    }

    GenServer.start_link(__MODULE__, state, Keyword.take(opts, [:name]))
  end

  @doc """
  Handle one decoded message. Pass `nil` for the first session ID and use the
  returned ID on subsequent calls. A nil response acknowledges a notification
  or a cancelled request. Supply the authenticated principal on every call.

  If the owner cannot receive the message, returns `{:error, :unavailable}`.
  Losing the owner after dispatch returns `{:error, :result_unconfirmed}`.
  Reconcile any possible effect before sending another command.
  """
  @spec handle(GenServer.server(), session(), term(), term()) :: reply()
  def handle(server, session, message, actor),
    do: handle_stream(server, session, message, actor, nil, nil)

  @doc false
  def handle_stream(server, session, message, actor, stream, trace \\ nil),
    do:
      ServerCall.call(
        server,
        {:message, session, actor, message, stream, trace},
        :infinity,
        :result_unconfirmed
      )

  @doc false
  def handle_stateless(server, %{"id" => id} = message, actor, parameter_headers, trace \\ nil) do
    case ServerCall.call(
           server,
           {:stateless, actor, message, parameter_headers, trace},
           :infinity,
           :result_unconfirmed
         ) do
      {:ok, nil, response} ->
        {:ok, response}

      {:error, :result_unconfirmed} ->
        {:ok, uncertain(nil, id, "Server stopped. Outcome unconfirmed.")}

      {:error, :unavailable} = error ->
        error
    end
  end

  @doc """
  Close a principal's session, stopping any active calls.

  The relative `:timeout` (5,000 ms by default) includes owner lookup.
  Absence or expiry before dispatch returns `{:error, :unavailable}`.
  Losing the acknowledgement after dispatch returns `{:error, :result_unconfirmed}`.
  """
  @spec close(GenServer.server(), binary(), term(), keyword()) ::
          :ok
          | {:error, :unknown_session | :session_required | :unavailable | :result_unconfirmed}
  def close(server, session, actor, opts \\ []) do
    timeout = CallTimeout.from_opts!(opts, "MCP.Server.close")
    ServerCall.call(server, {:close, session, actor}, timeout, :result_unconfirmed)
  end

  @doc false
  def check_session(server, sid, actor),
    do: ServerCall.read(server, {:check_session, sid, actor}, 5_000)

  @doc """
  Export a one-shot agent as a function tool accepting a string `prompt`.
  Its configured usage limits apply. An agent without a finite request limit
  receives a limit of eight model requests. `:timeout` bounds the entire call.
  `:permissions` applies to the agent's own tools. A single JSON Schema
  branch without output validators or a function supplies the default
  `:result_schema`. Pass it explicitly for a transformed result or union.
  The run receives the authenticated actor in its deps.
  """
  @spec agent_tool(ExAgent.t(), keyword()) :: Tool.t()
  def agent_tool(agent, opts) do
    opts =
      Options.validate!(
        opts,
        "MCP.Server.agent_tool",
        [:name, :description, :result_schema, :permissions, timeout: 30_000],
        [:name]
      )

    Config.definition!(agent)
    opts = Keyword.put_new_lazy(opts, :result_schema, fn -> agent_result_schema(agent) end)
    limits = agent.usage_limits || %UsageLimits{}
    agent = %{agent | usage_limits: %{limits | request_limit: limits.request_limit || 8}}
    permissions = Keyword.get(opts, :permissions, %Permissions{})

    Options.check!(
      is_struct(permissions, Permissions),
      "MCP.Server.agent_tool",
      :permissions,
      "an ExAgent.Permissions struct"
    )

    Tool.new(
      Keyword.take(opts, [:name, :description, :result_schema, :timeout]) ++
        [
          parameters_json_schema: %{
            type: "object",
            properties: %{prompt: %{type: "string"}},
            required: ["prompt"],
            additionalProperties: false
          },
          call: fn ctx, %{"prompt" => prompt} ->
            run_agent(ctx, agent, prompt, permissions)
          end
        ]
    )
    |> Tool.mark_managed()
  end

  defp agent_result_schema(%{output: output, output_validators: []}) do
    case List.wrap(output) do
      [%ExAgent.Output{module: schema, function: nil}] when is_non_struct_map(schema) -> schema
      [schema] when is_non_struct_map(schema) -> schema
      _ -> nil
    end
  end

  defp agent_result_schema(_agent), do: nil

  # An exported tool can also appear in a local agent's inventory. In that
  # case the parent scope owns accounting, approval and durable admission.
  defp run_agent(%{execution_scope: %ExAgent.ExecutionScope{}} = ctx, agent, prompt, permissions) do
    case ExAgent.run_child(ctx, agent, prompt, permissions: permissions) do
      {:ok, %{output: output}} -> {:ok, output}
      {:error, _} = failure -> failure
    end
  end

  defp run_agent(ctx, agent, prompt, permissions) do
    opts = [
      deps: ctx.deps,
      deadline: ctx.deadline,
      permissions: permissions
    ]

    result =
      case ctx.events do
        %{sink: sink} when is_function(sink, 1) ->
          ExAgent.run_internal(agent, prompt, ExAgent.Fixture.inherit([on_event: sink] ++ opts))

        _ ->
          ExAgent.run(agent, prompt, opts)
      end

    case result do
      {:ok, %{status: :succeeded, output: output}} ->
        {:ok, ExAgent.OutputSchema.Adapter.dump(output)}

      {:error, %ExAgent.RunError{reason: {:usage_limit_exceeded, _, _} = reason}} ->
        {:error, reason}

      {:error, _} ->
        {:unknown, :result_unconfirmed}
    end
  end

  @impl true
  def init(state) do
    Process.flag(:trap_exit, true)
    {:ok, state}
  end

  @impl true
  def format_status(%{state: state} = status) do
    ExAgent.Runtime.format_status(status, %{
      tools: map_size(state.catalogues.tools.entries),
      sessions: map_size(state.sessions),
      active_calls: map_size(state.pending),
      catalog_checks: map_size(state.catalog_checks)
    })
  end

  @impl true
  def handle_call({:check_session, sid, actor}, _, state) do
    result = with {:ok, _} <- session(state, sid, actor), do: :ok
    {:reply, result, state}
  end

  def handle_call({:close, sid, actor}, _, state) do
    case session(state, sid, actor) do
      {:ok, :new} -> {:reply, {:error, :session_required}, state}
      {:ok, _} -> {:reply, :ok, drop_session(state, sid, :closed)}
      error -> {:reply, error, state}
    end
  end

  def handle_call({:elicit, msg}, {pid, _} = from, state) do
    case Enum.find(state.pending, fn {_, p} -> p.task.pid == pid end) do
      {ref, %{approval: nil, stream: stream}} when is_reference(stream) ->
        send(stream, {stream, :message, msg})
        {:noreply, put_in(state.pending[ref].approval, {msg["id"], from})}

      _ ->
        {:reply, {:deny, "Approval unavailable."}, state}
    end
  end

  def handle_call({:stateless, actor, msg, headers, trace}, from, state) do
    %{"method" => method, "params" => params, "id" => id} = msg

    with :ok <- Retention.check(msg, state.config.max_payload_bytes, :input),
         true <- method == "tools/call" or map_size(headers) == 0 do
      request(method, params, :stateless, {nil, id}, actor, {from, nil, trace, headers}, state)
    else
      {:error, {:retention_limit_exceeded, _}} ->
        reply(nil, error(id, -32602, "Request too large"), state)

      false ->
        reply(nil, Modern.header_mismatch(id), state)
    end
  end

  def handle_call({:message, sid, actor, msg, stream, trace}, from, state) do
    with {:ok, phase} <- session(state, sid, actor),
         :ok <- Retention.check(msg, state.config.max_payload_bytes, :input) do
      dispatch(msg, phase, sid, actor, {from, stream, trace, %{}}, state)
    else
      {:error, {:retention_limit_exceeded, _}} ->
        reply(sid, error(nil, -32600, "Request too large"), state)

      error ->
        {:reply, error, state}
    end
  end

  defp session(_, nil, _), do: {:ok, :new}

  defp session(state, sid, actor) do
    case state.sessions[sid] do
      %{actor: ^actor, phase: phase, expires: expires} ->
        if now() < expires, do: {:ok, phase}, else: {:error, :unknown_session}

      _ ->
        {:error, :unknown_session}
    end
  end

  defp dispatch(%{"jsonrpc" => "2.0", "method" => method} = msg, phase, sid, actor, from, state)
       when is_binary(method) and not is_map_key(msg, "result") and not is_map_key(msg, "error") do
    params = Map.get(msg, "params", %{})
    id = msg["id"]

    cond do
      Map.has_key?(msg, "id") and not (is_integer(id) or is_binary(id)) ->
        reply(sid, error(nil, -32600, "Invalid request ID"), state)

      phase == :new and method != "initialize" ->
        {:reply, {:error, :session_required}, state}

      is_nil(id) ->
        notification(method, params, phase, sid, state)

      not is_map(params) ->
        reply(sid, error(id, -32602, "Invalid params"), state)

      pending?(state, sid, id) ->
        reply(sid, error(id, -32600, "Request ID in use"), state)

      true ->
        request(method, params, phase, {sid, id}, actor, from, state)
    end
  end

  defp dispatch(%{"jsonrpc" => "2.0", "id" => id} = msg, :ready, sid, _, _, state)
       when is_binary(id) and not is_map_key(msg, "method") and
              (is_map_key(msg, "result") or is_map_key(msg, "error")) do
    case Enum.find(state.pending, fn {_, p} -> p.sid == sid and match?({^id, _}, p.approval) end) do
      {ref, %{approval: {_, waiter}}} ->
        GenServer.reply(waiter, Exchange.decision(msg))
        reply(sid, nil, put_in(state.pending[ref].approval, nil))

      nil ->
        reply(sid, error(nil, -32600, "Unknown approval request"), state)
    end
  end

  defp dispatch(_, _, sid, _, _, state),
    do: reply(sid, error(nil, -32600, "Invalid Request"), state)

  defp request("initialize", params, :new, {nil, id}, actor, _, state) do
    cond do
      not Protocol.initialize_params?(params) ->
        reply(nil, error(id, -32602, "Invalid initialize params"), state)

      map_size(state.sessions) >= state.limits.max_sessions ->
        {:reply, {:error, :capacity}, state}

      true ->
        sid = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
        ttl = state.limits.session_ttl
        timer = Process.send_after(self(), {:expire, sid}, ttl)
        start = now()

        session = %{
          actor: actor,
          phase: :initializing,
          elicitation: Exchange.form?(params["capabilities"]["elicitation"]),
          expires: start + ttl,
          timer: timer,
          window_end: start + 60_000,
          calls: 0
        }

        result = %{
          "protocolVersion" => Protocol.http_protocol_version(),
          "capabilities" => state.advertised,
          "serverInfo" => %{"name" => "ExAgent", "version" => Protocol.client_version()}
        }

        reply(sid, success(id, result), put_in(state.sessions[sid], session))
    end
  end

  defp request("server/discover", _, :stateless, {nil, id}, _, _, state) do
    result = %{"supportedVersions" => [Modern.version()], "capabilities" => state.advertised}
    response = success(id, Modern.cacheable_result(result))

    if Retention.bytes(response) <= state.config.max_payload_bytes,
      do: reply(nil, response, state),
      else: reply(nil, error(id, -32602, "Response exceeds budget"), state)
  end

  defp request("ping", _, phase, {sid, id}, _, _, state) when phase != :stateless,
    do: reply(sid, success(id, %{}), state)

  defp request("initialize", _, :stateless, {nil, id}, _, _, state),
    do: reply(nil, error(id, -32601, "This endpoint uses MCP #{Modern.version()}"), state)

  defp request("initialize", _, _, {sid, id}, _, _, state),
    do: reply(sid, error(id, -32600, "Session already initialized"), state)

  defp request(_, _, :initializing, {sid, id}, _, _, state),
    do: reply(sid, error(id, -32002, "Server not initialized"), state)

  defp request(method, params, phase, {sid, id}, actor, {from, stream, trace, headers}, state)
       when phase in [:ready, :stateless] and method in @catalog_methods do
    [group, operation] = String.split(method, "/", parts: 2)

    if Map.has_key?(state.advertised, group) do
      request = %{
        kind: String.to_existing_atom(group),
        operation: operation,
        phase: phase,
        sid: sid,
        id: id,
        actor: actor,
        params: params,
        from: from,
        stream: stream,
        trace: trace,
        headers: headers
      }

      authorize_catalogue(request, state)
    else
      reply(sid, error(id, -32601, "Method not found"), state)
    end
  end

  defp request(_, _, _, {sid, id}, _, _, state),
    do: reply(sid, error(id, -32601, "Method not found"), state)

  defp authorize_catalogue(request, %{catalog_policy: nil} = state),
    do: serve_catalogue(request, :all, state)

  defp authorize_catalogue(request, state) do
    if map_size(state.catalog_checks) >= state.limits.max_calls do
      reply(request.sid, error(request.id, -32000, "Server busy"), state)
    else
      %{sid: sid, id: id, kind: kind, actor: actor, trace: trace} = request
      deadline = tool_deadline(state.sessions[sid], now() + state.limits.catalog_policy_timeout)
      known = state.catalogues[kind].selectors
      policy = state.catalog_policy

      task =
        Task.async(fn ->
          if now() < deadline do
            OTel.within(trace, fn -> Catalog.authorize(policy, actor, kind, known, deadline) end)
          else
            :error
          end
        end)

      timer = Process.send_after(self(), {:catalog_timeout, task.ref}, max(deadline - now(), 0))
      check = %{sid: sid, id: id, request: request, task: task, timer: timer, deadline: deadline}
      {:noreply, put_in(state.catalog_checks[task.ref], check)}
    end
  end

  defp serve_catalogue(%{operation: operation} = req, allowed, state)
       when operation in ["list", "templates/list"] do
    kind = if operation == "templates/list", do: :resourceTemplates, else: req.kind

    response =
      Catalog.list(
        state.catalogues[kind],
        allowed,
        req.params,
        req.id,
        req.actor,
        state.limits.page_size,
        state.config.max_payload_bytes,
        req.phase
      )

    reply(req.sid, response, state)
  end

  defp serve_catalogue(%{operation: "call"} = request, allowed, state),
    do: call_tool(request, allowed, state)

  defp serve_catalogue(req, allowed, state) do
    if rate_limited?(state, req.sid) do
      reply(req.sid, error(req.id, -32000, "Session call rate exceeded"), state)
    else
      response =
        Catalog.fetch(
          state.catalogues[req.kind],
          allowed,
          req.params,
          req.id,
          state.config.max_payload_bytes,
          req.phase
        )

      state =
        if Map.has_key?(response, "result") do
          if req.kind == :prompts, do: Trace.target(req.trace, "prompts/get", req.params["name"])
          charge(state, req.sid)
        else
          state
        end

      reply(req.sid, response, state)
    end
  end

  defp call_tool(%{params: %{"name" => name} = params} = req, allowed, state) do
    args = Map.get(params, "arguments", %{})
    entry = Catalog.lookup(state.catalogues.tools, allowed, name)
    meta = Map.get(params, "_meta", %{})
    %{phase: phase, sid: sid, id: id, headers: headers} = req

    cond do
      not Exchange.valid_token?(meta, state.config.max_payload_bytes) ->
        reply(sid, error(id, -32602, "Invalid progress token"), state)

      is_nil(entry) ->
        reply(sid, error(id, -32602, "Unknown tool or invalid arguments"), state)

      phase == :stateless and Routing.check_parameters(headers, args, entry.routing) != :ok ->
        reply(sid, Modern.header_mismatch(id), state)

      not is_map(args) ->
        reply(sid, error(id, -32602, "Unknown tool or invalid arguments"), state)

      busy?(state, entry.tool) ->
        reply(sid, error(id, -32000, "Server busy"), state)

      rate_limited?(state, sid) ->
        reply(sid, error(id, -32000, "Session call rate exceeded"), state)

      true ->
        start_tool(req, entry, args, meta, charge(state, sid))
    end
  end

  defp call_tool(%{sid: sid, id: id}, _, state),
    do: reply(sid, error(id, -32602, "Invalid tool call"), state)

  defp start_tool(req, entry, args, meta, state) do
    %{sid: sid, id: id, actor: actor, trace: trace, phase: phase, stream: stream, from: from} =
      req

    Trace.target(trace, "tools/call", entry.tool.name)
    timeout = min(entry.tool.timeout || state.limits.timeout, state.limits.timeout)
    deadline = tool_deadline(state.sessions[sid], now() + timeout)
    progress = if stream, do: Exchange.progress(meta["progressToken"])

    approval =
      if entry.may_ask? and phase == :ready do
        Exchange.approval(
          state.config.elicitation,
          state.sessions[sid].elicitation,
          stream,
          self()
        )
      else
        :ask
      end

    config =
      Map.merge(state.config, %{
        approval: approval,
        progress: progress,
        stateless?: phase == :stateless,
        mrtr_request: if(phase == :stateless, do: req.params)
      })

    stream = if progress || is_function(approval, 3), do: stream

    task =
      Task.async(fn ->
        OTel.within(trace, fn -> Tools.call(entry, id, args, actor, config, deadline) end)
      end)

    timer = Process.send_after(self(), {:timeout, task.ref}, max(deadline - now(), 0))

    pending = %{
      sid: sid,
      id: id,
      task: task,
      from: from,
      stream: stream,
      approval: nil,
      timer: timer,
      deadline: deadline,
      exclusive: entry.tool.concurrency == :exclusive
    }

    state = put_in(state.pending[task.ref], pending)
    if stream, do: {:reply, {:stream, progress}, state}, else: {:noreply, state}
  end

  defp tool_deadline(nil, deadline), do: deadline
  defp tool_deadline(%{expires: expires}, deadline), do: min(deadline, expires)

  defp rate_limited?(_, nil), do: false

  defp rate_limited?(state, sid) do
    session = state.sessions[sid]
    session.calls >= state.limits.max_calls_per_minute and now() < session.window_end
  end

  defp charge(state, nil), do: state
  defp charge(state, sid), do: update_in(state.sessions[sid], &charge_call/1)

  defp charge_call(session) do
    start = now()

    if start >= session.window_end,
      do: %{session | calls: 1, window_end: start + 60_000},
      else: %{session | calls: session.calls + 1}
  end

  defp notification("notifications/initialized", params, :initializing, sid, state)
       when is_map(params),
       do: reply(sid, nil, put_in(state.sessions[sid].phase, :ready))

  defp notification("notifications/cancelled", %{"requestId" => id}, :ready, sid, state) do
    case pending?(state, sid, id) do
      nil -> reply(sid, nil, state)
      {ref, %{request: _}} -> reply(sid, nil, stop_catalogue_check(state, ref, :cancelled))
      {ref, _} -> reply(sid, nil, stop_call(state, ref, nil))
    end
  end

  defp notification(_, _, _, sid, state), do: reply(sid, nil, state)

  defp pending?(state, sid, id) do
    match = fn {_, p} -> p.sid == sid and p.id === id end
    Enum.find(state.pending, match) || Enum.find(state.catalog_checks, match)
  end

  defp busy?(state, tool),
    do:
      map_size(state.pending) >= state.limits.max_calls or
        (tool.concurrency == :exclusive and map_size(state.pending) > 0) or
        Enum.any?(state.pending, fn {_, p} -> p.exclusive end)

  @impl true
  def handle_info({ref, result}, state) when is_map_key(state.catalog_checks, ref) do
    Process.demonitor(ref, [:flush])
    finish_catalogue_check(state, ref, result)
  end

  def handle_info({ref, result}, state) when is_reference(ref) do
    case state.pending[ref] do
      nil ->
        {:noreply, state}

      p ->
        Process.demonitor(ref, [:flush])

        response =
          case result do
            {:ok, value} ->
              success(p.id, value)

            {:unknown, message} ->
              uncertain(p.sid, p.id, message)

            {:reject, code, message, nil} ->
              error(p.id, code, message)

            {:reject, code, message, data} ->
              put_in(error(p.id, code, message), ["error", "data"], data)

            {:error, message} ->
              error(p.id, -32603, message)
          end

        {:noreply,
         finish(state, ref, if(now() < p.deadline, do: response, else: timeout_error(p)))}
    end
  end

  def handle_info({:DOWN, ref, :process, _, _}, state) when is_map_key(state.catalog_checks, ref),
    do: finish_catalogue_check(state, ref, :error)

  def handle_info({:DOWN, ref, :process, _, _}, state) when is_map_key(state.pending, ref) do
    {:noreply,
     finish(
       state,
       ref,
       uncertain(
         state.pending[ref].sid,
         state.pending[ref].id,
         "Tool worker stopped. Outcome unconfirmed."
       )
     )}
  end

  def handle_info({:timeout, ref}, state) when is_map_key(state.pending, ref),
    do: {:noreply, stop_call(state, ref, timeout_error(state.pending[ref]))}

  def handle_info({:catalog_timeout, ref}, state) when is_map_key(state.catalog_checks, ref),
    do: {:noreply, stop_catalogue_check(state, ref, :error)}

  def handle_info({:expire, sid}, state), do: {:noreply, drop_session(state, sid, :expired)}
  def handle_info(_, state), do: {:noreply, state}

  @impl true
  def terminate(_, state) do
    for requests <- [state.pending, state.catalog_checks], {_, p} <- requests do
      Task.shutdown(p.task, :brutal_kill)
    end

    :ok
  end

  defp drop_session(state, sid, reason) do
    {session, sessions} = Map.pop(state.sessions, sid)
    if session, do: Process.cancel_timer(session.timer)

    state =
      Enum.reduce(state.catalog_checks, %{state | sessions: sessions}, fn
        {ref, %{sid: ^sid}}, acc ->
          stop_catalogue_check(acc, ref, if(reason == :expired, do: :error, else: :cancelled))

        _, acc ->
          acc
      end)

    Enum.reduce(state.pending, state, fn
      {ref, %{sid: ^sid} = p}, acc ->
        stop_call(acc, ref, if(reason == :expired, do: timeout_error(p)))

      _, acc ->
        acc
    end)
  end

  defp stop_catalogue_check(state, ref, result) do
    Task.shutdown(state.catalog_checks[ref].task, :brutal_kill)
    {:noreply, state} = finish_catalogue_check(state, ref, result)
    state
  end

  defp finish_catalogue_check(state, ref, result) do
    {%{request: req, timer: timer, deadline: deadline}, checks} =
      Map.pop(state.catalog_checks, ref)

    Process.cancel_timer(timer)
    state = %{state | catalog_checks: checks}

    response =
      case {result, now() < deadline} do
        {{:ok, allowed}, true} ->
          serve_catalogue(req, allowed, state)

        {:cancelled, _} ->
          reply(req.sid, nil, state)

        _ ->
          reply(req.sid, error(req.id, -32603, "Catalogue authorization unavailable"), state)
      end

    case response do
      {:reply, value, state} ->
        GenServer.reply(req.from, value)
        {:noreply, state}

      {:noreply, _} = deferred ->
        deferred
    end
  end

  defp stop_call(state, ref, response) do
    Task.shutdown(state.pending[ref].task, :brutal_kill)
    finish(state, ref, response)
  end

  defp finish(state, ref, response) do
    {p, pending} = Map.pop(state.pending, ref)
    Process.cancel_timer(p.timer)

    if p.stream,
      do: send(p.stream, {p.stream, :done, response}),
      else: GenServer.reply(p.from, {:ok, p.sid, response})

    %{state | pending: pending}
  end

  defp timeout_error(%{approval: {_, _}} = p),
    do: error(p.id, -32603, "Approval expired before execution.")

  defp timeout_error(p),
    do: uncertain(p.sid, p.id, "Tool deadline exceeded. Outcome unconfirmed.")

  defp uncertain(nil, id, message), do: error(id, Modern.unconfirmed_effect_code(), message)
  defp uncertain(_, id, message), do: error(id, Protocol.unconfirmed_effect_code(), message)
  defp now, do: System.monotonic_time(:millisecond)
  defp reply(sid, response, state), do: {:reply, {:ok, sid, response}, state}
  defp success(id, result), do: %{"jsonrpc" => "2.0", "id" => id, "result" => result}
  @doc false
  def error(id, code, message),
    do: %{"jsonrpc" => "2.0", "id" => id, "error" => %{"code" => code, "message" => message}}
end
