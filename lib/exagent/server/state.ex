defmodule ExAgent.Server.State do
  @moduledoc false

  alias ExAgent.Event.Buffer
  alias ExAgent.Message.Usage
  alias ExAgent.Server.Admission

  # Crash reports print callback arguments, including this state, in the stacktrace.
  @derive {Inspect, only: [:agent_id, :namespace, :status, :revision]}
  defstruct agent: nil,
            model: nil,
            history: [],
            history_index: nil,
            guarded_history?: false,
            definition_output_guarded?: false,
            output_guarded?: false,
            usage: Usage.sum([]),
            status: :idle,
            last_failure: nil,
            current: nil,
            last_activity: nil,
            idle_timeout: :infinity,
            idle_timer: nil,
            attachments: %{},
            event_waiters: MapSet.new(),
            event_readers: %{},
            pending: :queue.new(),
            pending_cancellations: MapSet.new(),
            max_pending: 8,
            max_admission_receipts: Admission.default_limit(),
            admissions: Admission.blank(),
            pending_bytes: 0,
            max_input_bytes: 1_048_576,
            max_pending_bytes: 8_388_608,
            max_history_bytes: 8_388_608,
            pubsub: {ExAgent.PubSub.None, []},
            store: nil,
            topic: nil,
            agent_id: nil,
            namespace: nil,
            seq: 0,
            metadata: %{},
            snapshot_metadata: nil,
            emitter_id: nil,
            revision: 0,
            snapshot_fence: :absent,
            checkpoint_snapshot: nil,
            checkpoint_error: nil,
            continuation_config: nil,
            catalog: nil,
            continuation_reference: nil,
            continuation_request_id: nil,
            continuation_checkpoint: nil,
            continuation_checkpoint_error: nil,
            continuation_abort: nil,
            continuation_watch: nil,
            conversation_gate: nil,
            conversation_drain: [],
            # a cluster registry kept another owner while a run was active
            superseded_by: nil,
            stopped?: false,
            observability: nil,
            # bounded replay buffer of published events (nil when disabled)
            activity_run_id: nil,
            activities: [],
            event_buffer: nil,
            events: Buffer.empty(),
            event_count: 0,
            event_bytes: 0,
            # seq of the newest event no longer buffered
            event_floor: 0
end
