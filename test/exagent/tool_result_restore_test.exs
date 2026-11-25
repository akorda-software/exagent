defmodule ExAgent.ToolResultRestoreTest do
  use ExUnit.Case, async: false
  alias ExAgent.Coordination.{Composition, Flow}
  alias ExAgent.{Message, Permissions, SequenceApprovalFixture, Store, Tool}
  alias ExAgent.Message.Part
  alias ExAgent.Tool.OutputLimit
  alias ExAgent.Tool.ResultStore.ETS
  alias ExAgent.Tool.ResultStore.Postgres

  setup do
    start_supervised!({Store.ETS, name: __MODULE__})
    %{store: Store.scoped({Store.ETS, __MODULE__}, "offload")}
  end

  for {module, version} <- [{ExAgent, 3}, {Composition, 10}, {Flow, 11}] do
    @tag :tool_images
    @tag engine: module
    test "Frame#{version} restores typed images and never repeats the source", %{
      engine: engine,
      store: store
    } do
      cache = start_supervised!(ETS)

      parts = [
        %{
          "type" => "image",
          "media_type" => "image/png",
          "data" => ExAgent.Test.Image.png_base64()
        }
      ]

      config = [value: {:content, parts}, result_mode: :multimodal]
      {agent, opts} = definition(engine, cache, store, config)
      assert {:ok, %{status: :paused}} = engine.run(agent, "go", opts)
      assert_received :source_call
      assert_received {:reference, nil, %Part.ToolReturn{content: %Tool.Content{parts: ^parts}}}
      assert {:ok, record} = Store.load_record(store, :agent, "run")
      [approval] = Map.keys(record["execution"]["progress"]["approvals"])
      assert {:ok, %{record: approved}} = SequenceApprovalFixture.decide(store, record, approval)
      {fresh, opts} = definition(engine, cache, store, config)

      assert {:ok, %{status: :succeeded}} =
               engine.resume(fresh, SequenceApprovalFixture.reference(approved), opts)

      assert_received {:restored_image, %Tool.Content{parts: ^parts}}
      refute_received :source_call
    end

    @tag :tool_images
    @tag engine: module
    test "Frame#{version} confirms the omission notice when a text store is configured", %{
      engine: engine,
      store: store
    } do
      cache = start_supervised!(ETS)

      data =
        Base.encode64(
          Base.decode64!(ExAgent.Test.Image.png_base64()) <> String.duplicate("durable image", 64)
        )

      parts = [%{"type" => "image", "media_type" => "image/png", "data" => data}]

      {agent, opts} =
        definition(engine, cache, store, value: {:content, parts}, result_mode: :multimodal)

      assert {:ok, %{status: :paused}} = engine.run(agent, "go", opts)
      assert_received {:reference, nil, %Part.ToolReturn{content: notice} = part}
      assert notice =~ "1 image"
      assert :sys.get_state(cache).count == 0
      assert {:ok, record} = Store.load_record(store, :agent, "run")
      refute Jason.encode!(record) =~ data
      assert {:ok, hash} = ExAgent.Continuation.Outcome.hash(part)

      assert Enum.any?(record["execution"]["effects"], fn {_, effect} ->
               match?(
                 %{"raw_hash" => ^hash, "result_hash" => ^hash},
                 get_in(effect, ["outcome", "data"])
               )
             end)
    end

    @tag engine: module, frame: version
    test "Frame#{version} preserves the reference across resume with empty storage", %{
      engine: engine,
      frame: frame,
      store: store
    } do
      cache = start_supervised!(ETS)
      {definition, opts} = definition(engine, cache, store)
      assert {:ok, %{status: :paused}} = engine.run(definition, "go", opts)
      assert_received :source_call
      assert_received {:reference, ref, part}
      assert {:ok, record} = Store.load_record(store, :agent, "run")
      journal = Jason.encode!(record)
      assert record["execution"]["progress"]["runtime"]["frame_version"] == frame
      assert journal =~ ref
      refute journal =~ "ONLY_IN_THE_STORE"

      [evidence] =
        for {_, effect} <- record["execution"]["effects"],
            effect["intent"]["kind"] == "tool",
            effect["outcome"]["status"] == "succeeded",
            do: effect["outcome"]["data"]

      assert {:ok, hash} = ExAgent.Continuation.Outcome.hash(part)
      assert %{"phase" => "final", "raw_hash" => ^hash, "result_hash" => ^hash} = evidence
      [approval] = Map.keys(record["execution"]["progress"]["approvals"])
      assert {:ok, %{record: approved}} = SequenceApprovalFixture.decide(store, record, approval)

      stop_supervised!(ETS)
      fresh = start_supervised!(ETS)
      {restored, opts} = definition(engine, fresh, store)

      assert {:ok, %{status: :succeeded}} =
               engine.resume(restored, SequenceApprovalFixture.reference(approved), opts)

      assert_received {:answer, :tool_error, "Result expired." <> _}
      refute_received :source_call
    end

    @tag :postgres
    @tag engine: module
    test "Frame#{version} reads PostgreSQL from a fresh resumer without repeating the source", %{
      engine: engine,
      store: store
    } do
      repo = ExAgent.TestRepo
      Enum.each(Postgres.migration_sql(:up, version: 1), &repo.query!(&1, []))
      scope = "resume-#{Base.encode16(:crypto.strong_rand_bytes(12))}"

      on_exit(fn ->
        repo.query!("DELETE FROM exagent_tool_results WHERE scope = $1", [
          :crypto.hash(:sha256, scope)
        ])
      end)

      build = fn ->
        handle = Postgres.new(repo, scope: scope)
        cap = OutputLimit.new(max_bytes: 256, offload: {Postgres, handle})

        definition(engine, nil, store,
          capabilities: [cap],
          read_args: %{"offset" => 800, "limit" => 17}
        )
      end

      {agent, opts} = build.()

      assert {:ok, %{status: :paused}} =
               Task.async(fn -> engine.run(agent, "go", opts) end) |> Task.await()

      assert_received :source_call
      assert_received {:reference, ref, _}
      assert {:ok, record} = Store.load_record(store, :agent, "run")
      assert Jason.encode!(record) =~ ref
      refute Jason.encode!(record) =~ "ONLY_IN_THE_STORE"
      [approval] = Map.keys(record["execution"]["progress"]["approvals"])
      assert {:ok, %{record: approved}} = SequenceApprovalFixture.decide(store, record, approval)

      {restored, opts} = build.()

      assert {:ok, %{status: :succeeded}} =
               Task.async(fn ->
                 engine.resume(restored, SequenceApprovalFixture.reference(approved), opts)
               end)
               |> Task.await()

      assert_received {:answer, :succeeded,
                       %{"text" => "ONLY_IN_THE_STORE", "next_offset" => 817}}

      refute_received :source_call
    end
  end

  defp definition(engine, cache, store, opts \\ []) do
    owner = self()

    source =
      Tool.new(
        name: "logs",
        result_mode: Keyword.get(opts, :result_mode, :json),
        parameters_json_schema: %{"type" => "object"},
        call: fn _, _ ->
          send(owner, :source_call)
          pad = String.duplicate("1234", 200)
          Keyword.get(opts, :value, pad <> "ONLY_IN_THE_STORE" <> pad)
        end
      )

    model = %ExAgent.Models.Test{
      script: [
        {:tool_calls, [%Part.ToolCall{tool_name: "logs", tool_call_id: "source", args: %{}}]},
        fn messages, _ ->
          %Part.ToolReturn{content: preview} = part = List.last(Message.parts(messages))
          ref = OutputLimit.reference(preview)
          send(owner, {:reference, ref, part})

          args =
            Map.put(Keyword.get(opts, :read_args, %{}), "ref", ref || String.duplicate("0", 32))

          {:tool_calls,
           [%Part.ToolCall{tool_name: "read_result", tool_call_id: "read", args: args}]}
        end,
        fn messages, _ ->
          %Part.ToolReturn{status: status, content: text} = List.last(Message.parts(messages))

          if opts[:result_mode] == :multimodal do
            source =
              Enum.find(Message.parts(messages), &match?(%Part.ToolReturn{tool_name: "logs"}, &1))

            send(owner, {:restored_image, source.content})
          end

          send(owner, {:answer, status, text})
          "done"
        end
      ]
    }

    agent =
      ExAgent.new(
        model: model,
        tools: [source],
        rate_limiter: opts[:rate_limiter],
        capabilities:
          Keyword.get(opts, :capabilities, [
            OutputLimit.new(max_bytes: 256, offload: {ETS, cache})
          ])
      )

    permissions = Permissions.new!(rules: [{"read_result", :ask}])
    policy = %{"id" => "policy", "version" => "1"}

    config = %{
      store: store,
      id: "run",
      policy: policy,
      durability: :ephemeral,
      expires_at: nil,
      lease_ms: 60_000
    }

    codec = %{
      dump: fn m -> {:ok, %{"index" => m.index}} end,
      load: fn m, %{"index" => i} -> {:ok, %{m | index: i}} end
    }

    definition = %{"id" => "leaf", "version" => "1"}
    model_ref = %{"id" => "test", "version" => "1"}

    if engine == ExAgent do
      config =
        Map.merge(config, %{definition: definition, model_ref: model_ref, model_codec: codec})

      {agent, [continuation: config, permissions: permissions]}
    else
      step = %{
        id: "A",
        agent: agent,
        definition: definition,
        policy: policy,
        model_ref: model_ref,
        output_ref: %{"id" => "output", "version" => "1"},
        model_codec: codec
      }

      kind = if engine == Flow, do: :parallel, else: :sequence

      {engine.new(kind: kind, id: "workflow", version: "1", steps: [step]),
       [continuation: config, step_options: %{"A" => [permissions: permissions]}]}
    end
  end

  for engine <- [Composition, Flow] do
    @tag engine: engine
    test "#{inspect(engine)} certifies the escaped preview inside the raw outcome slot", %{
      engine: engine,
      store: store
    } do
      cache = start_supervised!(ETS)
      value = %{"text" => String.duplicate("\"", 3000)}
      cap = OutputLimit.new(max_bytes: 5900, offload: {ETS, cache})
      {definition, opts} = definition(engine, cache, store, value: value, capabilities: [cap])
      opts = put_in(opts, [:step_options, "A", :max_payload_bytes], 8192)
      assert {:ok, %{status: :paused}} = engine.run(definition, "go", opts)
      assert_received {:reference, ref, part}
      assert is_binary(ref)
      assert byte_size(ExAgent.Continuation.Outcome.encode(part)) <= 8192
      assert {:ok, record} = Store.load_record(store, :agent, "run")
      {:ok, hash} = ExAgent.Continuation.Outcome.hash(part)

      assert Enum.any?(record["execution"]["effects"], fn {_, effect} ->
               get_in(effect, ["outcome", "data", "raw_hash"]) == hash
             end)
    end

    @tag engine: engine
    test "#{inspect(engine)} rejects an edited request before waiting for its second RPM slot", %{
      engine: engine,
      store: store
    } do
      cache = start_supervised!(ETS)
      name = __MODULE__.Quota
      start_supervised!({ExAgent.RateLimiter, name: name, limits: %{"test" => [rpm: 1]}})

      edit =
        ExAgent.Compaction.capability(ExAgent.Compaction.ClearToolResults,
          threshold_tokens: 0,
          keep_recent: 0
        )

      {definition, opts} =
        definition(engine, cache, store, rate_limiter: name, capabilities: [edit])

      opts =
        put_in(opts, [:step_options, "A", :deadline], System.monotonic_time(:millisecond) + 5_000)

      assert {:error,
              %{
                reason: {:unsupported, :composition_request_projection},
                partial: %{request_count: 1}
              }} = engine.run(definition, "go", opts)
    end
  end
end
