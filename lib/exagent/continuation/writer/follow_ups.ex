defmodule ExAgent.Continuation.Writer.FollowUps do
  @moduledoc false

  alias ExAgent.Message
  alias ExAgent.Continuation.{Budget, JobAdmission}
  alias ExAgent.Continuation.Writer.{Checkpoints, Owner}
  alias ExAgent.Message.Part

  def job_notice_turn?(run) do
    # The canonical request also identifies the turn after restore or handoff.
    case Enum.at(ExAgent.Run.Handoff.messages(run), ExAgent.Run.Handoff.origin_index(run)) do
      %Message.Request{parts: parts} -> Enum.any?(parts, &is_struct(&1, Part.JobNotice))
      _ -> false
    end
  end

  def reject_request(pid, run, reason) do
    # Instructions and request hooks may already have run before the quota
    # gate. An empty journal alone cannot certify their replay safety.
    case JobAdmission.refusal(reason) do
      nil ->
        :ok

      refusal ->
        Owner.call(
          pid,
          {:job_refuse_request, run.attempt_id, run.run_id, refusal,
           retryable_job_preparation?(run)}
        )
    end
  end

  defp retryable_job_preparation?(run) do
    is_nil(run.on_progress) and is_nil(run.on_event) and
      not Enum.any?(run.agent.instructions, &is_function(&1, 1)) and
      not Enum.any?(run.capabilities, fn cap ->
        module = if is_atom(cap), do: cap, else: cap.__struct__

        function_exported?(module, :instructions, 2) or
          function_exported?(module, :before_model_request, 3)
      end)
  end

  def owner(
        %{
          config: %{store: store, id: id, on_snapshot_fence: notify},
          record: %{
            "execution" => %{"state" => "claimed", "run_id" => run, "attempt_id" => attempt}
          }
        } = s
      )
      when is_function(notify, 2) do
    {:reply, {:ok, {store, id, run, attempt, s.job_notice_turn?}}, s}
  end

  def owner(s), do: {:reply, {:error, :follow_up_requires_conversation}, s}

  def refuse_request(s, attempt, run_id, refusal, certified_preparation?) do
    execution = s.record["execution"]

    if s.config[:job_result] == true and execution["attempt_id"] == attempt and
         execution["run_id"] == run_id and JobAdmission.job?(s.record) do
      cond do
        certified_preparation? and JobAdmission.initial?(s.record) and
            JobAdmission.refusal?(refusal) ->
          budget = Budget.refund(execution["progress"], Checkpoints.elapsed(s))["active_budget"]
          payload = Checkpoints.worker(s, %{"refusal" => refusal, "active_budget" => budget})
          {reply, s} = Checkpoints.write(s, "job_refuse_request", payload)
          {:reply, Checkpoints.ok(reply), s}

        JobAdmission.hold?(refusal) ->
          payload = Checkpoints.worker(s, %{"refusal" => refusal})

          # Keep the receipt capacity reserved for recovery and terminal writes.
          if Checkpoints.command_capacity(s, "job_hold_request", payload) == :ok do
            {reply, s} = Checkpoints.write(s, "job_hold_request", payload)
            {:reply, Checkpoints.ok(reply), s}
          else
            {:reply, :ok, s}
          end

        true ->
          {:reply, :ok, s}
      end
    else
      {:reply, :ok, s}
    end
  end
end
