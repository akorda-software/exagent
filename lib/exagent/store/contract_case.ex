defmodule ExAgent.Store.ContractCase do
  @moduledoc stability: :candidate
  @moduledoc """
  ExUnit snapshot contract tests for an `ExAgent.Store` adapter.

  **Stability — Candidate.**

  Use this module in a dedicated `ExUnit.Case` after any module tags.
  Return `{:ok, store: {MyStore, config}}` from a module-level `setup` with
  an empty, unscoped test Store.
  Own the test resources in setup and release them with ExUnit supervision
  or `on_exit/1`. The descriptor must work from tasks spawned by the test.

  The tests cover agent snapshot round-trips, deletion, inventory and namespace
  isolation. They check revision rejection and competing writes when
  `ExAgent.Store.capabilities/1` reports `snapshot_cas: true`. They exercise Session
  when the save and load callbacks are exported, and deletion when available.
  Setup rejects an atomic continuation declaration without the required callbacks.
  Header pagination runs when the descriptor supports `ExAgent.Store.list_agent_headers/2`.
  An explicit `{:error, :unsupported_store_capability}` means headers are unavailable.

  Verify adapter-specific expiry with backend tests. Atomic C7 is qualified
  by the suites for the bundled Stores.
  """

  alias ExAgent.{Message, Options, Store}
  alias ExAgent.Message.Part.{Text, User}
  alias ExAgent.Server.Snapshot
  alias ExAgent.Session.Snapshot, as: SessionSnapshot

  @doc "Register the Store tests in a module that uses `ExUnit.Case`."
  defmacro __using__(opts) do
    Options.validate!(opts, "Store.ContractCase", [])

    quote do
      describe "ExAgent.Store contract" do
        setup context do
          case context do
            %{store: {module, _config} = store} when is_atom(module) ->
              ExAgent.Store.ContractCase.check_declaration!(store)

            _ ->
              raise ArgumentError,
                    "Store.ContractCase expects an unscoped {module, config} in setup's :store"
          end
        end

        test "round-trips an agent snapshot and confirms its deletion", %{store: store} do
          id = "checkpoint/é"

          snapshot =
            Snapshot.new(
              agent_id: id,
              history: [
                Message.new_request([%User{content: "Question"}]),
                Message.new_response([%Text{content: "Answer"}], finish_reason: :stop)
              ],
              usage: %Message.Usage{input_tokens: 5, output_tokens: 3},
              metadata: %{"tags" => ["é", true, nil]},
              output_guarded: true,
              accepted_rows: [[1, "Answer"]],
              provider_state: %{"cursor" => "example"}
            )

          assert {:error, :not_found} = Store.load_agent_snapshot(store, id)
          assert {:ok, []} = Store.list_agent_snapshots(store)
          assert :ok = Store.save_agent_snapshot(store, snapshot)
          assert {:ok, ^snapshot} = Store.load_agent_snapshot(store, id)
          assert {:ok, [^snapshot]} = Store.list_agent_snapshots(store)

          assert :ok = Store.delete_agent_snapshot(store, id)
          assert {:error, :not_found} = Store.load_agent_snapshot(store, id)
          assert {:ok, []} = Store.list_agent_snapshots(store)
        end

        test "advances revisions and enforces advertised snapshot CAS", %{store: store} do
          id = "revisions"
          first = Snapshot.new(agent_id: id, revision: 1)
          next = %{first | revision: 2, metadata: %{"confirmed" => true}}

          assert :ok = Store.save_agent_snapshot(store, first)
          assert :ok = Store.save_agent_snapshot(store, next)
          assert {:ok, ^next} = Store.load_agent_snapshot(store, id)

          if Store.capabilities(store)[:snapshot_cas] == true do
            assert :ok = Store.save_agent_snapshot(store, next)

            for candidate <- [first, %{first | revision: 2}, %{next | revision: 4}] do
              assert {:error, :superseded} = Store.save_agent_snapshot(store, candidate)
              assert {:ok, ^next} = Store.load_agent_snapshot(store, id)
            end
          end
        end

        test "isolates the same agent ID across namespaces and unscoped keys", %{store: store} do
          id = "shared/雪"
          left = Store.scoped(store, "tenant_%/α")
          right = Store.scoped(store, "tenant_%/β")
          legacy = Snapshot.new(agent_id: id, metadata: %{"owner" => "unscoped"})
          left_snapshot = %{legacy | metadata: %{"owner" => "left"}}
          right_snapshot = %{legacy | metadata: %{"owner" => "right"}}

          assert :ok = Store.save_agent_snapshot(store, legacy)
          assert {:error, :not_found} = Store.load_agent_snapshot(left, id)
          assert {:ok, []} = Store.list_agent_snapshots(left)

          assert :ok = Store.save_agent_snapshot(left, left_snapshot)
          assert {:error, :not_found} = Store.load_agent_snapshot(right, id)
          assert {:ok, []} = Store.list_agent_snapshots(right)
          assert :ok = Store.save_agent_snapshot(right, right_snapshot)

          for {target, snapshot} <- [
                {store, legacy},
                {left, left_snapshot},
                {right, right_snapshot}
              ] do
            assert {:ok, ^snapshot} = Store.load_agent_snapshot(target, id)
            assert {:ok, [^snapshot]} = Store.list_agent_snapshots(target)
          end

          assert :ok = Store.delete_agent_snapshot(left, id)
          assert {:error, :not_found} = Store.load_agent_snapshot(left, id)
          assert {:ok, []} = Store.list_agent_snapshots(left)
          assert {:ok, ^legacy} = Store.load_agent_snapshot(store, id)
          assert {:ok, ^right_snapshot} = Store.load_agent_snapshot(right, id)
        end

        test "preserves concurrent independent writes and arbitrates advertised CAS", %{
          store: store
        } do
          scope = Store.scoped(store, "concurrent-writers")
          first = Snapshot.new(agent_id: "first", revision: 1)
          second = Snapshot.new(agent_id: "second", revision: 1)

          assert [:ok, :ok] = store_contract_concurrent_saves(scope, [first, second])
          assert {:ok, ^first} = Store.load_agent_snapshot(scope, "first")
          assert {:ok, ^second} = Store.load_agent_snapshot(scope, "second")

          if Store.capabilities(scope)[:snapshot_cas] == true do
            assert_store_contract_cas_winner(scope, %{first | revision: 2})
            assert_store_contract_cas_winner(scope, %{first | agent_id: "new-key"})
          end
        end

        test "keeps the agent inventory independent of optional Session writes", %{
          store: {module, _config} = store
        } do
          id = "shared-kind"
          scope = Store.scoped(store, "session-owner")
          other = Store.scoped(store, "session-neighbor")
          agent = Snapshot.new(agent_id: id)
          assert :ok = Store.save_agent_snapshot(scope, agent)

          if function_exported?(module, :save_session_snapshot, 2) and
               function_exported?(module, :load_session_snapshot, 2) do
            first = store_contract_session(id)
            next = %{first | revision: 2, shared_state: %{"stage" => "updated"}}

            assert {:error, :not_found} = Store.load_session_snapshot(scope, id)
            assert :ok = Store.save_session_snapshot(scope, first)
            assert {:ok, ^first} = Store.load_session_snapshot(scope, id)
            assert {:error, :not_found} = Store.load_session_snapshot(store, id)
            assert {:error, :not_found} = Store.load_session_snapshot(other, id)
            assert :ok = Store.save_session_snapshot(other, first)

            assert :ok = Store.save_session_snapshot(scope, next)
            assert {:ok, ^next} = Store.load_session_snapshot(scope, id)

            if Store.capabilities(scope)[:snapshot_cas] == true do
              assert :ok = Store.save_session_snapshot(scope, next)

              for candidate <- [first, %{first | revision: 2}] do
                assert {:error, :superseded} = Store.save_session_snapshot(scope, candidate)
                assert {:ok, ^next} = Store.load_session_snapshot(scope, id)
              end
            end

            if function_exported?(module, :delete_session_snapshot, 2) do
              assert :ok = Store.delete_session_snapshot(scope, id)
              assert {:error, :not_found} = Store.load_session_snapshot(scope, id)
            end

            assert {:ok, ^first} = Store.load_session_snapshot(other, id)
          end

          assert {:ok, ^agent} = Store.load_agent_snapshot(scope, id)
          assert {:ok, [^agent]} = Store.list_agent_snapshots(scope)
        end

        test "pages supported headers and resumes after the cursor row is deleted", %{
          store: store
        } do
          scope = Store.scoped(store, "headers_%/α")
          empty = Store.list_agent_headers(scope)
          assert :ok = Store.save_agent_snapshot(scope, Snapshot.new(agent_id: "", revision: 1))

          case Store.list_agent_headers(scope) do
            {:error, :unsupported_store_capability} = unsupported ->
              assert ^unsupported = empty
              assert ^unsupported = Store.list_agent_headers(store)

            result ->
              assert {:ok, %{items: [], cursor: nil}} = empty
              assert {:ok, %{items: [%{agent_id: "", revision: 1}], cursor: nil}} = result
              assert_store_contract_header_pages(store, scope)
          end
        end
      end

      defp store_contract_concurrent_saves(store, snapshots) do
        parent = self()
        start = make_ref()

        tasks =
          for snapshot <- snapshots do
            Task.async(fn ->
              send(parent, {:ready, start})

              receive do
                ^start -> Store.save_agent_snapshot(store, snapshot)
              end
            end)
          end

        for _ <- tasks, do: assert_receive({:ready, ^start}, 5_000)
        for task <- tasks, do: send(task.pid, start)
        Task.await_many(tasks)
      end

      defp assert_store_contract_cas_winner(store, snapshot) do
        candidates = [
          %{snapshot | metadata: %{"writer" => "left"}},
          %{snapshot | metadata: %{"writer" => "right"}}
        ]

        replies = store_contract_concurrent_saves(store, candidates)
        assert Enum.frequencies(replies) == %{{:error, :superseded} => 1, ok: 1}

        [winner] = for {candidate, :ok} <- Enum.zip(candidates, replies), do: candidate
        assert {:ok, ^winner} = Store.load_agent_snapshot(store, snapshot.agent_id)
      end

      defp store_contract_session(id) do
        %SessionSnapshot{
          session_id: id,
          participants: [%{id: "member", kind: :human}],
          policy_mod: "Elixir.ExAgent.Session.TurnPolicy.RoundRobin",
          policy_state: %{},
          shared_state: %{"stage" => "initial"},
          status: :created,
          saved_at: DateTime.utc_now(),
          revision: 1
        }
      end

      defp assert_store_contract_header_pages({module, _config} = store, scope) do
        other = Store.scoped(store, "headers_%/β")
        revisions = [{"", 2}, {"é", 3}, {"A", 4}, {"z", 5}, {"雪", 6}]

        for {id, revision} <- revisions do
          assert :ok =
                   Store.save_agent_snapshot(
                     scope,
                     Snapshot.new(agent_id: id, revision: revision)
                   )
        end

        assert :ok = Store.save_agent_snapshot(other, Snapshot.new(agent_id: "neighbor"))

        for id <- ["é", "Z"] do
          assert :ok = Store.save_agent_snapshot(store, Snapshot.new(agent_id: id))
        end

        if function_exported?(module, :save_session_snapshot, 2) do
          assert :ok = Store.save_session_snapshot(scope, store_contract_session("session"))
        end

        assert {:ok, %{items: [%{agent_id: "Z"}, %{agent_id: "é"}], cursor: nil}} =
                 Store.list_agent_headers(store)

        assert {:ok, %{items: [first, anchor, third, fourth, fifth] = headers, cursor: nil}} =
                 Store.list_agent_headers(scope)

        assert Enum.sort(Enum.map(headers, &{&1.agent_id, &1.revision})) == Enum.sort(revisions)
        for header <- headers, do: assert(%DateTime{} = header.updated_at)

        assert {:ok, %{items: [^first, ^anchor], cursor: cursor}} =
                 Store.list_agent_headers(scope, limit: 2)

        assert is_binary(cursor)
        assert {:error, :invalid_scan} = Store.list_agent_headers(other, after: cursor)
        assert {:error, :invalid_scan} = Store.list_agent_headers(store, after: cursor)
        assert {:error, :invalid_scan} = Store.list_agent_headers(scope, after: cursor <> "!")

        assert :ok = Store.delete_agent_snapshot(scope, anchor.agent_id)

        assert {:ok, %{items: [^third], cursor: next_cursor}} =
                 Store.list_agent_headers(scope, after: cursor, limit: 1)

        assert is_binary(next_cursor)

        assert {:ok, %{items: [^fourth, ^fifth], cursor: nil}} =
                 Store.list_agent_headers(scope, after: next_cursor, limit: 2)
      end
    end
  end

  @doc false
  def check_declaration!({module, config} = store) do
    Code.ensure_loaded!(module)

    if Store.capabilities(store).continuation != :atomic and
         function_exported?(module, :capabilities, 1) and
         match?(%{continuation: :atomic}, module.capabilities(config)) do
      raise ArgumentError,
            "#{inspect(module)} declares continuation: :atomic. " <>
              "Supply load_record/2, transition/4 and scan_records/3 and a valid durability."
    end

    :ok
  end
end
