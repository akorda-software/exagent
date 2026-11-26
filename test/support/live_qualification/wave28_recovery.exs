defmodule G3.Wave28.Recovery do
  import ExUnit.Assertions
  import ExUnit.Callbacks, only: [on_exit: 1, start_supervised!: 1, start_supervised!: 2]

  alias ExAgent.{Continuation, Jobs.Durable, Models, TestRepo, UsageLimits}
  alias ExAgent.Test.DurableJobCluster, as: Cluster

  @lifeline [:oban, :plugin, :stop]
  @model "openai:gpt-6-luna"
  @request [:req_llm, :request, :start]
  @receive [:finch, :recv, :start]
  @prefix "exagent_job_recovery_test"

  defmodule Worker do
    use ExAgent.Jobs.Durable, queue: :exagent_recovery
    @impl true
    defdelegate resolve(namespace, ref), to: G3.Wave28.Recovery
    @impl true
    defdelegate recovery(namespace, ref), to: G3.Wave28.Recovery
  end

  def qualify(config, observations) do
    assert config.spec == @model and config.max_tokens == 1024 and
             config.opts == [reasoning_effort: "low"]

    Cluster.migrate!()

    namespace = ExAgent.Run.new_id("g3-lifeline")
    observer = Keyword.merge(Cluster.oban_opts(:owner), name: __MODULE__.Observer, queues: false)
    start_supervised!({Oban, observer}, id: :observer)
    handle = Durable.new(Worker, namespace, oban: __MODULE__.Observer)
    id = Durable.new_id(60_000)
    ref = %{"id" => "g3-live-job", "version" => "1"}
    on_exit(fn -> Cluster.cleanup(namespace, id) end)

    peer = start_peer()
    assert :ok = :peer.call(peer, :code, :add_paths, [:code.get_path()])
    assert :ok = :peer.call(peer, Cluster, :start_owner, [TestRepo.config()[:port]])

    for file <- ~w(source.exs wave28.exs wave28_recovery.exs) do
      :peer.call(peer, Code, :require_file, [Path.join(__DIR__, file)])
    end

    assert :ok = :peer.call(peer, __MODULE__, :observe_peer, [namespace])
    assert :ok = :peer.call(peer, __MODULE__, :submit, [namespace, id, ref])

    assert [["provider_start", request_id, "owner"], ["https_sent", nil, "owner"]] =
             await_value(fn ->
               case Cluster.effects(namespace) do
                 [_, ["https_sent", nil, "owner"]] = rows -> rows
                 _ -> nil
               end
             end)

    {:ok, model} = ReqLLM.model(@model)
    G3.Wave28.started_on_peer(observations, request_id, model)

    assert {:ok, %{status: :executing, effects: [%{kind: :model, state: :running}]}} =
             Continuation.get(Durable.store(handle), id)

    assert [[delivery, "executing", _]] = Cluster.deliveries(namespace)
    assert :ok = :peer.stop(peer)
    assert [[^delivery, "executing", _]] = Cluster.deliveries(namespace)

    handler = {__MODULE__, make_ref()}
    :ok = :telemetry.attach(handler, @lifeline, &__MODULE__.lifeline/4, self())
    on_exit(fn -> :telemetry.detach(handler) end)
    start_supervised!({Oban, Cluster.oban_opts(:survivor)})
    assert_receive {:lifeline_rescued, ^delivery}, 15_000

    await_value(fn -> match?([[^delivery, "completed", _]], Cluster.deliveries(namespace)) end)
    assert {:ok, %{status: :cancelled}} = Durable.status(handle, id)

    assert {:ok, %{status: :cancelled, effects: [%{kind: :model, state: :uncertain}]}} =
             Continuation.get(Durable.store(handle), id)

    assert [["provider_start", ^request_id, "owner"], ["https_sent", nil, "owner"]] =
             Cluster.effects(namespace)

    %{
      delivery: delivery,
      rescue: :same_oban_row,
      request_boundary: :https_body_sent_before_receive,
      outcome: :cancelled,
      model_effect: :uncertain
    }
  end

  defp start_peer do
    opts = %{
      name: :peer.random_name(~c"g3_live_owner"),
      host: ~c"localhost",
      longnames: false,
      connection: :standard_io,
      args: [~c"+S", ~c"2:2", ~c"-kernel", ~c"inet_dist_use_interface", ~c"{127,0,0,1}"],
      wait_boot: 15_000
    }

    assert {:ok, peer, _node} =
             ExUnit.Callbacks.start_supervised(%{
               id: make_ref(),
               start: {:peer, :start_link, [opts]},
               restart: :temporary
             })

    peer
  end

  def observe_peer(namespace) do
    :persistent_term.put({__MODULE__, :owner}, {namespace, :atomics.new(1, [])})

    :ok =
      :telemetry.attach_many(
        __MODULE__,
        [@request, @receive],
        &__MODULE__.peer_event/4,
        namespace
      )
  end

  def submit(namespace, id, ref) do
    {:ok, ^id} =
      Durable.start(
        Cluster.handle(Worker, namespace),
        id,
        ref,
        "Write thirty short numbered lines naming different types of fruit.",
        lease_ms: 900,
        request_limit: 1
      )

    :ok
  end

  def resolve(namespace, ref) do
    transport = fn request ->
      case :persistent_term.get({__MODULE__, :owner}, nil) do
        {^namespace, count} ->
          if :atomics.add_get(count, 1, 1) == 1,
            do: Req.Finch.run(request),
            else: refused_dispatch(request, namespace)

        _survivor ->
          refused_dispatch(request, namespace)
      end
    end

    model =
      Models.ReqLLM.new(
        model: @model,
        api_key: System.fetch_env!("OPENAI_API_KEY"),
        reasoning_effort: "low",
        total_timeout: 40_000,
        http_options: [adapter: transport]
      )

    agent =
      ExAgent.new(
        model: model,
        model_settings: [max_tokens: 1024],
        usage_limits: %UsageLimits{request_limit: 1, tool_calls_limit: 0},
        output_retries: 0
      )

    {:ok, agent,
     %{definition: ref, policy: ref, model_ref: ref, model_codec: Models.ReqLLM.codec()}, []}
  end

  def recovery(_namespace, _ref) do
    [model: :cancel, actor: :g3, authorize: fn :g3, _, _ -> {:ok, "g3-recovery"} end]
  end

  def peer_event(@request, _, %{model: %{id: "gpt-6-luna"}, request_id: id}, namespace),
    do: record(namespace, "provider_start", id)

  def peer_event(
        @receive,
        _,
        %{request: %Finch.Request{scheme: :https, host: "api.openai.com", path: "/v1/responses"}},
        namespace
      ) do
    record(namespace, "https_sent", nil)

    # Finch emits recv:start after sending the request and before reading the
    # response. Leave that boundary under control of the peer kill.
    receive do
      :release_probe -> :ok
    after
      30_000 -> :ok
    end
  end

  def peer_event(_, _, _, _), do: :ok

  def lifeline(_, _, %{plugin: Oban.Lifeline, rescued_jobs: jobs}, owner) do
    for job <- jobs, do: send(owner, {:lifeline_rescued, job.id})
    :ok
  end

  def lifeline(_, _, _, _), do: :ok

  defp refused_dispatch(request, namespace) do
    record(namespace, "unexpected_dispatch", nil)
    {request, %Req.TransportError{reason: :closed}}
  end

  defp record(namespace, cause, key) do
    TestRepo.query!(
      "INSERT INTO #{@prefix}.effects (namespace, cause, key, role) VALUES ($1, $2, $3, 'owner')",
      [namespace, cause, key],
      log: false
    )

    :ok
  end

  defp await_value(fun, deadline \\ System.monotonic_time(:millisecond) + 15_000) do
    if value = fun.() do
      value
    else
      assert System.monotonic_time(:millisecond) < deadline, "no matching recovery receipt"
      Process.sleep(30)
      await_value(fun, deadline)
    end
  end
end
