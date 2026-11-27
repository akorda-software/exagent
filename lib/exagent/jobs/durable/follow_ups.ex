defmodule ExAgent.Jobs.Durable.FollowUps do
  @moduledoc stability: :candidate
  @moduledoc """
  Durable jobs that open a turn in the conversation that scheduled them.

  **Stability — Candidate.**

  The conversation Store owns the pending row. Its `retry_at` is the earliest
  delivery time. `ExAgent.Continuation.Recovery` drives delivery, and the
  durable turn start consumes the pending job atomically.
  """

  alias ExAgent.{Conversations, Jobs, Options, Store}
  alias ExAgent.Continuation.Record
  alias ExAgent.Jobs.Job
  alias ExAgent.Message.Part.JobNotice
  alias ExAgent.Retention.Subject
  alias ExAgent.Store.FollowUps

  @name "schedule_follow_up"

  @doc "List pending jobs in due order for an authorized conversation."
  @spec list(Store.scoped(), String.t()) :: {:ok, [Job.t()]} | {:error, term()}
  def list(store, id) do
    store = FollowUps.scope!(store, "Jobs.Durable.FollowUps.list")
    {store, _, id} = Subject.validate!(store, :agent, id, "Jobs.Durable.FollowUps.list")

    with {:ok, rows} <- FollowUps.access(store, {:list, id}) do
      {:ok,
       Enum.map(rows, fn row ->
         %Job{
           id: row.id,
           name: @name,
           status: :pending,
           backend: :durable,
           retry_at: DateTime.from_unix!(row.retry_at, :millisecond),
           notification: "pending"
         }
       end)}
    end
  end

  @doc """
  Cancel all pending jobs for an authorized conversation, even with no owner
  running. Return the number removed. Use `ExAgent.Server.abort/2` with
  `cancel_follow_ups: true` to also cancel current work.
  """
  @spec cancel_all(Store.scoped(), String.t()) :: {:ok, non_neg_integer()} | {:error, term()}
  def cancel_all(store, id) do
    store = FollowUps.scope!(store, "Jobs.Durable.FollowUps.cancel_all")
    {store, _, id} = Subject.validate!(store, :agent, id, "Jobs.Durable.FollowUps.cancel_all")
    FollowUps.access(store, {:cancel_all, id})
  end

  @doc false
  def options!(nil), do: nil

  def options!(opts) do
    label = "Continuation.Recovery.follow_ups"
    opts = Options.validate!(opts, label, [:conversations, run_options: nil], [:conversations])

    Options.check!(
      is_atom(opts[:conversations]) and opts[:conversations] not in [nil, true, false, :undefined],
      label,
      :conversations,
      "a Conversations manager name"
    )

    Options.check!(
      is_nil(opts[:run_options]) or is_function(opts[:run_options], 1),
      label,
      :run_options,
      "nil or a unary function"
    )

    opts
  end

  @doc false
  def sweep(state, cursor) do
    case FollowUps.access(state.store, {:due, cursor, state.page_size}) do
      {:ok, page} ->
        counts =
          Enum.reduce(page.items, %{submitted: 0, deferred: 0, rejected: 0}, fn row, counts ->
            Map.update!(counts, deliver(state, row), &(&1 + 1))
          end)

        {counts, page.cursor}

      {:error, reason} ->
        {{:error, ExAgent.Retention.reason(reason)}, cursor}
    end
  end

  defp deliver(state, row) do
    namespace = state.store.namespace

    target = %{
      namespace: namespace,
      id: row.conversation,
      follow_up_id: row.id,
      retry_at: row.retry_at
    }

    with {:ok, actor_id} <- state.authorize.(state.actor, :deliver_follow_up, target),
         true <- Record.text?(actor_id) do
      run_options = state.follow_ups[:run_options]
      opts = if run_options, do: run_options.(target), else: []

      notice = %JobNotice{
        job_id: row.id,
        tool_name: @name,
        status: :succeeded,
        follow_up: row.topic
      }

      result =
        Conversations.call(
          state.follow_ups[:conversations],
          {namespace, row.conversation},
          &Jobs.deliver_notice(&1, notice, {:follow_up, state.store, opts}),
          create: false
        )

      case result do
        :ok -> :submitted
        {:error, reason} when reason in [:invalid_prompt, :wrong_follow_up_store] -> :rejected
        {:error, _} -> :deferred
      end
    else
      _ -> :rejected
    end
  rescue
    _ -> :rejected
  catch
    _, _ -> :rejected
  end
end
