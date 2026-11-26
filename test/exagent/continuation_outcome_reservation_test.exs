defmodule ExAgent.ContinuationOutcomeReservationTest do
  use ExUnit.Case, async: true

  alias ExAgent.Store
  alias ExAgent.Continuation.{Checkpoint, OutcomeReservation, Record, Transition}
  alias ExAgent.Message.Usage
  alias ExAgent.Models.Test, as: TestModel
  alias ExAgent.Test.ContinuationTraceFixture
  import ExAgent.Test.ContinuationFixtures, only: [worker: 2]

  @key {"published", :agent, "agent"}
  @fixture Path.expand("../fixtures/published-2.3.0/agent.json", __DIR__)

  setup do
    {:ok, pending} = Record.decode(File.read!(@fixture), @key)

    ready =
      Enum.reduce(pending["execution"]["progress"]["approvals"], pending, fn {id, approval}, r ->
        decide = %{
          "approval_id" => id,
          "payload_hash" => approval["payload_hash"],
          "decision" => "approve"
        }

        transition(r, command(r, "decide", decide, id))
      end)

    claim = %{
      "owner_id" => "owner",
      "attempt_id" => "attempt",
      "lease_until" => ready["updated_at"] + 100
    }

    %{record: transition(ready, command(ready, "claim", claim, "claim"))}
  end

  test "a tool's reserved outcome fits exactly and one byte over is rejected", %{record: record} do
    begin_a = tool(record, "a")
    assert_boundary(record, begin_a, 30_683)
  end

  test "two simultaneous tools need room for both returns and both ledger contributions", %{
    record: record
  } do
    running = transition(record, tool(record, "a"))
    assert_boundary(running, tool(running, "b"), 45_214)
  end

  test "the writer releases temporary reservation memory before waiting for the model" do
    start_supervised!({Store.ETS, name: __MODULE__})
    store = Store.scoped({Store.ETS, __MODULE__}, "reservation")
    parent = self()

    config =
      Map.put(ContinuationTraceFixture.config(store), :on_writer, fn writer ->
        send(parent, {:writer_started, writer})
        :ok
      end)

    request = fn ->
      send(parent, {:model_waiting, self()})

      receive do
        :release -> "done"
      end
    end

    agent = ExAgent.new(model: %TestModel{script: [request]})
    input = String.duplicate(<<1>>, 4_096)
    run = Task.async(fn -> ExAgent.run(agent, input, continuation: config) end)

    assert_receive {:writer_started, writer}, 5_000
    assert_receive {:model_waiting, model}, 5_000
    {:memory, held} = Process.info(writer, :memory)
    assert :erlang.garbage_collect(writer)
    {:memory, compacted} = Process.info(writer, :memory)
    send(model, :release)
    assert {:ok, %{output: "done"}} = Task.await(run)
    assert held - compacted < 128 * 1024
  end

  test "an admitted model with unknown usage reserves the response and every ledger copy", %{
    record: record
  } do
    frame = record["execution"]["progress"]["runtime"]
    request = frame["model_request_id"]
    unknown = Usage.to_map(Usage.qualify(nil))
    [op] = frame["scope"]["operations"]

    pending = %{
      op
      | "complete" => false,
        "usage" => unknown,
        "terminal_usage" => unknown,
        "ancestors" => %{frame["run_id"] => unknown}
    }

    record =
      put_in(record, ["execution", "progress", "runtime", "scope", "operations"], [pending])

    intent = %{
      "kind" => "model",
      "call_id" => request,
      "payload" => %{"run_id" => frame["run_id"]}
    }

    begin_model =
      command(
        record,
        "begin_effect",
        worker(record, %{"effect_id" => "model", "intent" => intent}),
        "model"
      )

    assert_boundary(record, begin_model, 53_762)
  end

  test "the closing transition must fit the persisted record even when the token fits", %{
    record: record
  } do
    [model_id] = Map.keys(record["execution"]["effects"])
    path = ["execution", "effects", model_id, "intent", "payload", "padding"]
    record = put_in(record, path, "")
    begin_a = tool(record, "a")
    projected = transition(record, begin_a)

    bytes =
      Record.max_bytes() - Record.cleanup_reserve_bytes(projected) -
        byte_size(Jason.encode!(projected))

    full = put_in(record, path, String.duplicate("x", bytes))
    assert transition(full, begin_a)["revision"] == full["revision"] + 1
    assert {:error, :record_limit} = check(full, begin_a, Record.max_bytes())
  end

  test "an existing receipt with the sizing nonce still leaves room for a new receipt", %{
    record: record
  } do
    begin_a = tool(record, "a") |> Map.put("operation_id", "operation-AAAAAAAAAAAAAAAAAAAAAA")
    assert :ok = check(record, begin_a, Record.max_bytes())
  end

  test "an unknown outcome blocks admission of another effect", %{record: record} do
    running = transition(record, tool(record, "a"))

    payload =
      worker(running, %{
        "effect_id" => "tool-a",
        "outcome" => %{"status" => "unknown", "data" => %{}},
        "snapshot" => running["snapshot"],
        "progress" => running["execution"]["progress"]
      })

    uncertain = transition(running, command(running, "outcome", payload, "unknown"))
    assert uncertain["execution"]["state"] == "uncertain"
    assert {:error, :stale_owner} = check(uncertain, tool(uncertain, "b"), Record.max_bytes())
  end

  test "v1 retry tokens retain the original JSON and external term bytes" do
    for {expected, wire, operation} <- [
          {:absent, "absent", "create_cancelled"},
          {17, 17, "reset_snapshot"},
          {23, 23, "begin_effect"}
        ] do
      command = %{
        "record_id" => "lifetime",
        "operation_id" => "opaque-id",
        "operation" => operation,
        "actor_id" => "actor",
        "payload" => %{"nested" => [nil, 1.0]}
      }

      old = %{
        "token_version" => 1,
        "namespace" => "tenant",
        "id" => "conversation",
        "expected_revision" => wire,
        "command" => command
      }

      token = Checkpoint.token("tenant", "conversation", expected, command)
      assert Jason.encode!(token) === Jason.encode!(old)
      assert :erlang.term_to_binary(token) === :erlang.term_to_binary(old)
    end
  end

  defp assert_boundary(record, command, expected) do
    # Exact token sizes measured with the pre-extraction Writer and this published frame.
    assert :ok = check(record, command, expected)
    limit = expected - 1

    assert {:error,
            {:retention_limit_exceeded, %{boundary: :checkpoint, bytes: ^expected, limit: ^limit}}} =
             check(record, command, limit)
  end

  defp check(record, command, limit),
    do: OutcomeReservation.check(record, command, @key, limit, record["updated_at"])

  defp tool(record, id) do
    intent = %{
      "kind" => "tool",
      "call_id" => id <> "-call",
      "payload" => %{"tool_name" => "effect-" <> id}
    }

    command(
      record,
      "begin_effect",
      worker(record, %{"effect_id" => "tool-" <> id, "intent" => intent}),
      "begin-" <> id
    )
  end

  defp command(record, operation, payload, id),
    do: %{
      "record_id" => record["record_id"],
      "operation" => operation,
      "operation_id" => id,
      "actor_id" => "exagent-runtime",
      "payload" => payload
    }

  defp transition(record, command) do
    {:ok, %{record: next, replayed: false}} =
      Transition.apply(record, @key, record["revision"], command, record["updated_at"])

    next
  end
end
