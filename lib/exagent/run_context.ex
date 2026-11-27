defmodule ExAgent.RunContext do
  @moduledoc stability: :stable
  @moduledoc candidate_fields: [:call_ref],
             internal_fields: [:events, :restored_working_data],
             candidate_variants: [:initial_idempotency_key]
  @moduledoc """
  The context object threaded through dynamic instructions, tool calls and
  output validators during a single run.

  **Stability — Stable.**

  It carries the user-supplied `deps`, the model, the full message history, the
  accumulated token `usage`, per-tool retry counters and the current
  step/position info. The `:deps` value is application-defined; document its
  expected shape with `@spec` in your tools.

  `execution_scope` is an opaque, ephemeral handle for `ExAgent.run_child/4`.
  Pass the tool's context to that function so the child shares its ancestors'
  limits and accounting.
  Run/parent/root identities and `model_request_id` correlate work without
  treating model request counts as local loop steps. Never serialize the handle.
  Within a tool call the candidate `call_ref` identifies the logical call across
  attempts. On this candidate path `idempotency_key` is available from the first
  dispatch and equals that reference by default. An authorized retry can carry a historical
  key. Pass the key to services that accept it and use it for reconciliation.
  `agent_name` is the running agent's `:name` (`nil` when unnamed).
  `deadline` is the run's absolute deadline in monotonic milliseconds
  (`System.monotonic_time(:millisecond)`), or `nil` without one.
  `observability` and `trace_context` are likewise ephemeral; framework delegation
  explicitly carries them across task boundaries and restores prior context.
  `events` is a private handle of the run's event sink used by `emit/4` and
  `ExAgent.run_child/4`; never read or serialize it.
  """

  alias ExAgent.{ExecutionScope, Fixture, Message, Model}

  defstruct deps: nil,
            agent_name: nil,
            run_id: nil,
            execution_scope: nil,
            continuation: nil,
            deadline: nil,
            root_run_id: nil,
            parent_run_id: nil,
            observability: nil,
            trace_context: nil,
            model_request_id: nil,
            model: nil,
            prompt: nil,
            messages: [],
            usage: %ExAgent.Message.Usage{input_tokens: 0, output_tokens: 0},
            retries: %{},
            restored_working_data: %{},
            run_step: 0,
            # tool-call-local fields (set when invoking a tool)
            tool_name: nil,
            tool_call_id: nil,
            call_ref: nil,
            idempotency_key: nil,
            retry: 0,
            max_retries: 1,
            metadata: %{},
            events: nil

  @typedoc "Ephemeral handle used by the runtime when a tool starts a child run."
  @opaque execution_scope :: ExAgent.ExecutionScope.t()

  @type t :: %__MODULE__{
          deps: term(),
          agent_name: String.t() | nil,
          run_id: String.t() | nil,
          execution_scope: execution_scope() | nil,
          deadline: integer() | nil,
          root_run_id: String.t() | nil,
          parent_run_id: String.t() | nil,
          observability: ExAgent.Observability.OpenTelemetry.t() | nil,
          trace_context: term(),
          model_request_id: String.t() | nil,
          model: Model.model(),
          prompt: String.t() | nil,
          messages: [Message.t()],
          usage: Message.Usage.t(),
          retries: %{String.t() => non_neg_integer()},
          run_step: non_neg_integer(),
          tool_name: String.t() | nil,
          tool_call_id: String.t() | nil,
          call_ref: String.t() | nil,
          idempotency_key: String.t() | nil,
          retry: non_neg_integer(),
          max_retries: non_neg_integer(),
          metadata: map(),
          events: map() | nil
        }

  @max_emissions 256
  @max_data_bytes 65_536

  @doc "Build a fresh context for a run."
  @spec new(keyword()) :: t()
  def new(opts \\ []) do
    ExAgent.Options.struct!(__MODULE__, opts, "RunContext")
  end

  @doc """
  Return the cassette inherited by this run, or `nil` when none is attached.

  In a tool, pass a view from `ExAgent.Fixture.with_label/2` as the
  `:fixture` option to `ExAgent.run_child/4` to distinguish sibling runs.
  The host that opened the cassette owns its lifetime.
  """
  @spec fixture(t()) :: Fixture.t() | nil
  def fixture(%__MODULE__{execution_scope: %ExecutionScope{fixture: fixture}}), do: fixture
  def fixture(%__MODULE__{}), do: nil

  @doc """
  Emits application data from a tool call to the run's stream.

  Call it from a tool (or a `before_tool_call/3` hook) with the tool's
  context. The element `{:tool_data, %{step, call_ref, tool,
  part_id, name, data, transient}}` reaches `ExAgent.run_stream/3` and, as an
  `ExAgent.Event`, a Server's subscribers. `name` is a label of 1 to 128
  bytes of UTF-8 and `data` a JSON object (atom keys become strings) of at
  most 64 KiB encoded. Options:

    * `:id` — the `part_id` (1 to 128 bytes of UTF-8) by which a UI
      reconciles successive emissions of the same part. Without it each
      emission gets a fresh id.
    * `:transient` — `true` to keep the element out of the Server's event
      buffer (`ExAgent.Server.events_since/2`). Default `false`.

  Delivery is synchronous: a slow consumer spends the tool's timeout. Data
  never enters the history, results or persisted records and never changes
  the call's outcome. Without a stream it returns `:ok`. It returns
  `{:error, :invalid_tool_data}` for an invalid name, data or option,
  `{:error, :tool_data_limit}` after 256 emissions in one call and
  `{:error, :not_in_tool_call}` outside a tool call.
  """
  @spec emit(t(), String.t(), map(), keyword()) ::
          :ok | {:error, :invalid_tool_data | :tool_data_limit | :not_in_tool_call}
  def emit(ctx, name, data, opts \\ [])

  def emit(
        %__MODULE__{tool_call_id: id, events: %{call: id, emitted: counter} = events} = ctx,
        name,
        data,
        opts
      )
      when is_binary(id) do
    with true <- label?(name),
         {:ok, part_id, transient} <- emit_options(opts),
         true <- is_map(data) and not is_struct(data),
         {:ok, data} <- ExAgent.Tool.JSON.normalize(data),
         true <- byte_size(Jason.encode!(data)) <= @max_data_bytes do
      cond do
        :atomics.add_get(counter, 1, 1) > @max_emissions ->
          {:error, :tool_data_limit}

        is_nil(events.sink) ->
          :ok

        true ->
          ExAgent.Run.deliver(
            events.sink,
            ExAgent.RunEvent.new(:tool_data,
              run_id: ctx.run_id,
              root_run_id: ctx.root_run_id,
              parent_run_id: ctx.parent_run_id,
              attempt_id: events.attempt_id,
              step: ctx.run_step,
              data: %{
                call_ref: events.call_ref,
                tool: events.tool,
                part_id: part_id || ExAgent.Run.new_id("data"),
                name: name,
                data: data,
                transient: transient
              }
            )
          )
      end
    else
      _ -> {:error, :invalid_tool_data}
    end
  end

  def emit(%__MODULE__{}, _name, _data, _opts), do: {:error, :not_in_tool_call}

  defp emit_options(opts) do
    with true <- Keyword.keyword?(opts),
         {:ok, opts} <- Keyword.validate(opts, id: nil, transient: false),
         true <- is_nil(opts[:id]) or label?(opts[:id]),
         true <- is_boolean(opts[:transient]) do
      {:ok, opts[:id], opts[:transient]}
    else
      _ -> :error
    end
  end

  defp label?(value),
    do: is_binary(value) and byte_size(value) in 1..128 and String.valid?(value)
end
