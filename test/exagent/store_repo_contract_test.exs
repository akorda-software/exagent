defmodule ExAgent.StoreRepoContractTest do
  use ExUnit.Case, async: true
  alias ExAgent.{Memory, Store, Server.Snapshot}
  alias ExAgent.Message.Usage

  # Script only the Repo result; the real Postgres adapter constructs SQL, keys
  # and JSON before reaching this boundary. Each test owns its process dictionary.
  defmodule Repo do
    def query(sql, params, log: false, telemetry_event: nil), do: query(sql, params)

    def query("SET LOCAL statement_timeout = '5000ms'", []), do: {:ok, %{rows: []}}

    def query(sql, params) do
      send(self(), {:repo_query, sql, params})

      default =
        if String.starts_with?(sql, "INSERT"),
          do: {:ok, %{rows: [[hd(params)]]}},
          else: {:ok, %{rows: []}}

      case Process.get({__MODULE__, :reply}, default) do
        :raise -> raise "synthetic Repo exception"
        :throw -> throw(:synthetic_repo_throw)
        :exit -> exit(:synthetic_repo_exit)
        reply -> reply
      end
    end

    def transaction(fun, _opts) do
      {:ok, fun.()}
    catch
      {__MODULE__, :rollback, reason} -> {:error, reason}
    end

    def rollback(reason), do: throw({__MODULE__, :rollback, reason})
  end

  @store {Store.Postgres, {Repo, table: "synthetic_snapshots"}}

  test "snapshot inventory distinguishes emptiness, corrupt rows and a failed query" do
    for namespace <- [nil, "team"] do
      store = Store.scoped(@store, namespace)
      {:ok, key} = ExAgent.RuntimeIdentity.key(namespace, :agent, "id")
      bytes = Snapshot.serialize(Snapshot.new(agent_id: key))
      row = ["agent:" <> key, bytes]

      for {reply, expected} <- [
            {{:ok, %{rows: []}}, {:ok, []}},
            {{:ok, %{rows: [row, ["agent:" <> key, "{"]]}}, {:error, :invalid_snapshot}},
            {{:error, :unavailable}, {:error, :unavailable}}
          ] do
        Process.put({Repo, :reply}, reply)
        assert Store.list_agent_snapshots(store) == expected
        assert Store.Postgres.list_agent_snapshots(Repo) == expected
      end
    end
  end

  test "Postgres rejects unreadable snapshot bytes before issuing SQL" do
    agent = Snapshot.new(agent_id: "candidate")

    assert {:error, :invalid_history} =
             Store.save_agent_snapshot(@store, %{agent | message_history: "[3]"})

    session = %ExAgent.Session.Snapshot{
      session_id: "candidate",
      version: 1,
      participants: [],
      status: :created,
      policy_mod: "ExamplePolicy",
      policy_version: 0,
      policy_state: %{"__struct__" => "ExamplePolicy"}
    }

    assert {:error, :invalid_policy_version} = Store.save_session_snapshot(@store, session)
    refute_received {:repo_query, _, _}
  end

  test "both Postgres adapters reject ambiguous table selection before Repo IO" do
    snapshot = Snapshot.new(agent_id: "routing", history: [])

    for opts <- [
          [tabel: "archive"],
          [table: nil],
          [table: false],
          [table: "archive", table: "other"],
          [table: "archive", prefix: "extra"],
          %{"table" => "archive"}
        ] do
      config = {Repo, opts}

      assert {:error, {:exception, %ArgumentError{} = store_error}} =
               Store.save_agent_snapshot({Store.Postgres, config}, snapshot)

      memory_error =
        assert_raise ArgumentError, fn ->
          Memory.tool({Memory.Postgres, config}, scope: "routing")
        end

      for error <- [store_error, memory_error], do: refute(Exception.message(error) =~ "archive")
      refute_received {:repo_query, _, _}
    end
  end

  test "omitting the table inherits each adapter default and naming it selects that table" do
    snapshot = Snapshot.new(agent_id: "routing", history: [])

    for {config, snapshots, memory} <- [
          {Repo, "exagent_snapshots", "exagent_memory"},
          {{Repo, []}, "exagent_snapshots", "exagent_memory"},
          {{Repo, table: "archive"}, "archive", "archive"}
        ] do
      assert :ok = Store.save_agent_snapshot({Store.Postgres, config}, snapshot)
      assert_received {:repo_query, lock, ["agent:routing"]}
      assert lock == ~s(SELECT data FROM "#{snapshots}" WHERE key = $1 FOR UPDATE)
      assert_received {:repo_query, insert, ["agent:routing", _]}
      assert String.starts_with?(insert, ~s(INSERT INTO "#{snapshots}" ))

      tool = Memory.tool({Memory.Postgres, config}, scope: "routing")

      assert {:ok, "The directory /memories is empty."} =
               tool.call.(%ExAgent.RunContext{}, %{"command" => "view", "path" => "/memories"})

      assert_received {:repo_query, select, ["routing"]}
      assert select == ~s(SELECT version, data FROM "#{memory}" WHERE scope = $1)
    end
  end

  test "Postgres uses parameterized identity and actual portable bytes through the Repo boundary" do
    history = ExAgent.Test.TestingAuditRuntime.history()

    snapshot =
      Snapshot.new(
        agent_id: "customer-'quoted'",
        history: history,
        usage: %Usage{input_tokens: 8, output_tokens: 6, details: %{"cached_tokens" => 1}},
        metadata: %{"region" => "north"},
        revision: 7
      )

    assert :ok = Store.save_agent_snapshot(@store, snapshot)
    key = "agent:customer-'quoted'"
    assert_receive {:repo_query, lock, [^key]}
    assert lock == ~s(SELECT data FROM "synthetic_snapshots" WHERE key = $1 FOR UPDATE)

    assert_receive {:repo_query, sql, [^key, bytes]}

    assert sql ==
             ~s|INSERT INTO "synthetic_snapshots" (key, data) VALUES ($1, $2) | <>
               "ON CONFLICT (key) DO NOTHING RETURNING key"

    refute sql =~ "customer"
    raw = Jason.decode!(bytes)
    assert raw["agent_id"] == "customer-'quoted'"
    assert raw["revision"] == 7

    assert Map.drop(raw["usage"], ["accounting"]) == %{
             "input_tokens" => 8,
             "output_tokens" => 6,
             "details" => %{"cached_tokens" => 1}
           }

    assert raw["version"] == 4
    assert raw["usage"]["accounting"]["quality"] == "reported"

    assert raw["metadata"] == %{"region" => "north"}

    assert Enum.at(Jason.decode!(raw["message_history"]), 2)["parts"] == [
             %{
               "__type__" => "tool_return",
               "tool_name" => "lookup",
               "tool_call_id" => "lookup-17",
               "status" => "succeeded",
               "content" => %{"record" => 17, "values" => [2, 7], "note" => "café"}
             }
           ]

    Process.put({Repo, :reply}, {:ok, %{rows: [[bytes]]}})
    assert {:ok, loaded} = Store.load_agent_snapshot(@store, snapshot.agent_id)

    assert_receive {:repo_query, "SELECT data FROM \"synthetic_snapshots\" WHERE key = $1",
                    ["agent:customer-'quoted'"]}

    assert loaded == snapshot
    assert {:ok, ^history} = Snapshot.messages(loaded)
    refute_received {:repo_query, _, _}
  end

  test "strict serialization rejects opaque data before Repo IO and dispatcher contains the exception" do
    bad = %{Snapshot.new(agent_id: "opaque") | metadata: %{callback: fn -> :secret end}}

    assert_raise Protocol.UndefinedError, fn ->
      Store.Postgres.save_agent_snapshot({Repo, table: "synthetic_snapshots"}, bad)
    end

    refute_received {:repo_query, _, _}

    assert {:error, {:exception, %Protocol.UndefinedError{}}} =
             Store.save_agent_snapshot(@store, bad)

    refute_received {:repo_query, _, _}
  end

  test "save and load propagate Repo errors, raises, throws and exits without IO replay" do
    snapshot = Snapshot.new(agent_id: "failure", history: [])

    for operation <- [:save, :load],
        mode <- [{:error, :synthetic_unavailable}, :raise, :throw, :exit] do
      Process.put({Repo, :reply}, mode)

      result =
        case operation do
          :save -> Store.save_agent_snapshot(@store, snapshot)
          :load -> Store.load_agent_snapshot(@store, "failure")
        end

      case mode do
        {:error, reason} ->
          assert result == {:error, reason}

        :raise ->
          assert {:error, {:exception, %RuntimeError{message: "synthetic Repo exception"}}} =
                   result

        :throw ->
          assert result == {:error, {:throw, :synthetic_repo_throw}}

        :exit ->
          assert result == {:error, {:exit, :synthetic_repo_exit}}
      end

      assert_receive {:repo_query, _, _}
      refute_received {:repo_query, _, _}
    end
  end
end
