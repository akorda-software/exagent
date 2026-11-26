defmodule ExAgent.Test.Review do
  @moduledoc false
  # Reviewer decisions for runtime tests that address one stored approval.
  #
  # `decide/4` builds the `%ApprovalRequest{}` that `Continuation.pending/2`
  # presents for `opts[:approval_id]`, but binds the caller's `:record_id`,
  # `:revision`, `:payload_hash` and `:operation_id`, so a test can retry an
  # exact operation or present a stale view. Cancel and expire use the
  # logical-ID form. Replies carry the diagnostic record and receipt.

  alias ExAgent.{Continuation, Store}
  alias ExAgent.Continuation.ApprovalRequest

  @host [:actor, :authorize, :tool]

  def decide(store, id, decision, opts) when decision in [:cancel, :expire] do
    Continuation.decide(
      store,
      id,
      decision,
      Keyword.drop(opts, [:approval_id, :payload_hash, :diagnostics]) ++ [diagnostics: true]
    )
  end

  def decide(store, id, decision, opts) do
    with {:ok, request} <- request(store, id, opts) do
      Continuation.decide(
        store,
        request,
        decision,
        Keyword.take(opts, @host) ++ [diagnostics: true]
      )
    end
  end

  # The same through a Server, which checks the request's agent and namespace.
  def server_decide(server, decision, opts) when decision in [:cancel, :expire] do
    ExAgent.Server.decide(
      server,
      :run,
      decision,
      Keyword.drop(opts, [:approval_id, :payload_hash, :diagnostics]) ++ [diagnostics: true]
    )
  end

  def server_decide(server, decision, opts) do
    {:ok, health} = ExAgent.Server.health(server)
    {:ok, %{record: record}} = ExAgent.Server.continuation(server, diagnostics: true)
    request = build(record, health.agent_id, health.namespace, opts)

    ExAgent.Server.decide(
      server,
      request,
      decision,
      Keyword.take(opts, @host) ++ [diagnostics: true]
    )
  end

  def request(store, id, opts) do
    with {:ok, record} <- Store.load_record(store, :agent, id),
         do: {:ok, build(record, id, store.namespace, opts)}
  end

  defp build(record, id, namespace, opts) do
    approval_id = Keyword.fetch!(opts, :approval_id)
    approval = get_in(record, ["execution", "progress", "approvals", approval_id]) || %{}

    %ApprovalRequest{
      id: id,
      namespace: namespace,
      record_id: Keyword.get(opts, :record_id, record["record_id"]),
      revision: Keyword.get(opts, :revision, record["revision"]),
      approval_id: approval_id,
      payload_hash: Keyword.get(opts, :payload_hash, approval["payload_hash"]),
      operation_id: Keyword.fetch!(opts, :operation_id),
      run_id: approval["run_id"],
      call_id: approval["call_id"],
      tool_name: approval["tool_name"],
      args: approval["args"],
      definition: approval["definition"],
      decisions:
        if(record["record_version"] == 2,
          do: [:approve, :deny],
          else: [:approve, :edit, :deny]
        )
    }
  end

  # Approve every open approval of a run, in inbox order, with fresh operations.
  def approve_all(store, id, opts) do
    {:ok, items} = Continuation.pending(store, id)

    Enum.reduce(items, nil, fn
      %ApprovalRequest{} = request, _ ->
        {:ok, reply} =
          Continuation.decide(
            store,
            request,
            :approve,
            Keyword.take(opts, @host) ++ [diagnostics: true]
          )

        reply

      _, reply ->
        reply
    end)
  end
end
