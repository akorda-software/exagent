defmodule ExAgent.Tool do
  @moduledoc stability: :stable
  @moduledoc candidate_fields: [
               :reservation_cents,
               :max_heap_bytes,
               :mcp_input
             ],
             internal_fields: [
               :code_mode,
               :delegation,
               :execution_binding,
               :mcp_legacy_result,
               :mcp_pinned,
               :prepared_result_validator,
               :prepared_validator
             ]
  @moduledoc """
  A tool the model may call.

  **Stability — Stable.**

  `ExAgent.Tool` bundles everything: the serialisable `ToolDefinition`
  (name, description, JSON-Schema parameters) **and** the actual callable that
  runs when the model invokes it. Use `definition/1` to project the shape a
  provider sends to the model.

  Tools are normally built via the `deftool` macro (see `ExAgent.Tools`),
  which derives the JSON-Schema from the function's `@spec`. They can also be
  built by hand with `new/1`.

  `:max_retries` is a non-negative integer (default 1). Set it to zero to
  exhaust the tool's retry budget on the first retryable failure.

  `:result_schema` validates a successful JSON result after result hooks
  and before shortening or offloading it. A mismatch becomes a confirmed
  `:tool_error` with a fixed notice. The rejected value and schema diagnostics
  stay out of the model request. Use `result_mode: :multimodal` with a nil
  result schema for typed image results.

  MCP and Sandbox carry private adapter identity into persisted continuation
  fingerprints. Configure it through `ExAgent.MCP.Client.start_link/1` or
  `ExAgent.Sandbox.tools/2`. `definition/1` projects the provider-facing tool.

  ## Execution controls

  The `:reservation_cents` and `:max_heap_bytes` controls are candidate, as is
  the `:mcp_input` field that MCP July clients set.

  `:effect` defaults to `:write`. Declare `:read` for a tool that only
  queries data. An authorized continuation recovery can repeat an uncertain
  read. A context-aware write can declare `reconcile: fn key -> ... end` to
  look up its original result through `ExAgent.Continuation.reconcile_tool/4`.
  The callback defaults to `nil`; arities one and two are accepted. The
  lookup must be read-only and receives the original `RunContext.idempotency_key`.
  Effect controls are part of the continuation fingerprint and private to the host.

  Set `:reservation_cents` to quote a positive per-invocation price to
  the shared spend account. This host control applies before dispatch and
  uses the active tool definition after a resume. Report a complete or partial
  price with `ExAgent.Message.Usage.with_estimated_cost/2` in a tool result.
  Unknown prices keep the quote held for reconciliation. Tools that already
  reserve the same charge internally, such as `ExAgent.Media.tools/1`,
  need no separate quote.

  Set `:requires_deferral` to `true` for a callable that needs to return
  `{:defer, meta}`. Frame3 agents and their durable delegates can execute it.
  Volatile runs and durable workflow leaves reject the call before recording
  an intent. Declare it for timer tools so PostgreSQL can require its timer
  index before dispatch. These tools require unified migration 1 on PostgreSQL.
  The flag defaults to `false` and is part of the continuation fingerprint.
  The provider sees only the ordinary definition.

  Calls from one model response run concurrently by default, bounded by the
  agent's `:tool_timeout`. Optional fields refine that per tool:

    * `timeout` — milliseconds for this tool's calls instead of the agent's
      `:tool_timeout` (still capped by the run deadline). It counts from the
      call's dispatch. The admission before it (preparation hooks, argument
      validation, permissions and a synchronous `:approve`) has a separate
      budget of the same length: a call stopped there is `:not_executed` and
      fails the run with `{:tool_admission_timeout, name}`. A call that exceeds
      the timeout after its dispatch is killed and reported `:unknown`, which
      fails the run, as with `:tool_timeout`. A call can take up to twice its
      timeout end to end.
    * `concurrency` — `:parallel` (default) or `:exclusive`. An exclusive call
      runs alone: calls before it finish first and calls after it start only once
      it has finished. Use it for tools that mutate shared state (writing files,
      running migrations) while read-only tools keep running in parallel.
    * `max_heap_bytes` — the BEAM heap threshold for the tool task, including
      shared binaries. The default, `nil`, inherits the VM's policy. A task
      terminated by the VM reports an exit and retains any confirmed effect.
      The threshold is checked at garbage collection and applies to the task's
      heap. Allocations in other processes, ETS and native resources have their
      own lifecycles.

  Consecutive parallel calls run together even when their timeouts differ.
  Results always keep the model's call order. A call that pauses for approval
  does not hold back later calls in the same response: ordering applies to the
  calls executed in one attempt. These controls stay off the model wire and out
  of persisted continuation fingerprints, so a resumed run uses the current
  definition, even when its timeout exceeds the persisted `:tool_timeout`.

      tool = ExAgent.Tool.new(name: "apply_patch", call: &patch/2, concurrency: :exclusive)
      tools = Enum.map(MyApp.Tools.tools(), &%{&1 | timeout: 5_000})
  """

  @type kind :: :function | :output | :external

  @doc stability: :candidate, validated_options: {ExAgent.Tool.Execution, []}
  @doc """
  Execute one local function tool using the ordinary volatile run's admission,
  permissions and timeout. Inspect the receipt's status for the outcome.
  Options are `:deps`, `:permissions`, `:approve`, an absolute `:deadline`, a
  positive millisecond `:timeout` and (only for reads) a positive `:attempts`.
  Reads retry only failed or uncertain calls. The default is one attempt.
  If a retry never starts the tool, the receipt retains the last dispatched
  attempt's outcome and counts the refused run in `:attempts`.
  """
  @spec execute(t(), term(), keyword()) :: {:ok, ExAgent.Tool.Receipt.t()}
  defdelegate execute(tool, args, opts \\ []), to: ExAgent.Tool.Execution

  @doc stability: :candidate,
       validated_options:
         {{[max_concurrency: 4, failure_policy: :collect], ExAgent.Tool.Execution}, []}
  @doc """
  Execute up to 64 parallel entries with the options of `execute/3`,
  `:max_concurrency` (1..32, default 4) and `:failure_policy` (default
  `:collect`, or `:fail_fast` to stop admitting work after a failure).
  Each entry is `{tool, args}` or `{tool, args, compensate: {undo_tool, args_fun}}`.
  The compensation mapper receives the successful receipt. Exclusive tools
  are rejected as parallel entries.

  Returns `{:ok, report}` on complete success or `{:error, report}` on any
  other outcome. The report holds ordered `:receipts` and zero-based index
  lists `:confirmed`, `:failed`, `:unknown` and `:not_started`. After a
  failure, `:compensations` lists `{index, undo_receipt}` in reverse order
  of confirmation. Each declared compensation is considered once. The shared
  deadline also applies to the compensation mapper and undo tool. A mapper
  that runs out of time gets a `:not_executed` receipt with `:deadline_exceeded`.
  """
  @spec execute_many(list(), keyword()) :: {:ok | :error, map()}
  defdelegate execute_many(entries, opts \\ []), to: ExAgent.Tool.Composition, as: :many

  @doc stability: :candidate, validated_options: {ExAgent.Tool.Execution, []}
  @doc """
  Execute up to 32 steps in order, stopping at the first non-success.
  A step is `{tool, args_fun}` with an optional third compensation keyword
  list as in `execute_many/2`. The mapper takes the initial input and the
  ordered list of earlier receipts and returns tool arguments. Options are
  those of `execute/3`. Reports and compensation follow `execute_many/2`.
  Argument and compensation mappers run in separate tasks. Keep them pure
  and pass data explicitly. Use `:deadline` to bound the entire chain.
  """
  @spec chain(list(), term(), keyword()) :: {:ok | :error, map()}
  defdelegate chain(steps, input, opts \\ []), to: ExAgent.Tool.Composition

  @typedoc "A JSON-portable success value that is neither a tuple nor the atom `:error`."
  @type value :: nil | boolean() | number() | String.t() | atom() | list() | map()

  @typedoc candidate_variants: [:timer_deferral]
  @typedoc """
  What a tool callback returns. The contract is closed: any other shape is an
  invalid result, never a success.

  | Return | Status | The model sees | The run |
  |---|---|---|---|
  | `value`, `{:ok, value}`, `{:ok, value, %Usage{}}` | `:succeeded` | the value | continues; usage is added; the tool's retry count resets |
  | `{:content, parts}`, `{:content, parts, %Usage{}}` | `:succeeded` | text and inline images | requires `result_mode: :multimodal`; see `ExAgent.Tool.Content` |
  | a success value rejected by a declared result schema | `:tool_error` | a fixed notice | continues and preserves the confirmed effect and reported usage |
  | `{:tool_error, message}`, `{:tool_error, message, %Usage{}}` | `:tool_error` | `message`, as an error | continues; uses no `max_retries`; the retry count resets |
  | `{:retry, message}`, `raise ExAgent.ModelRetry` | `:validation_error` | `message`, as an error | continues while `max_retries` consecutive retries remain |
  | `{:error, reason}` | `:failed` | the fixed notice "The tool failed." | fails with `{:tool_execution_failed, name, reason}` |
  | `{:unknown, reason}`, an unconfirmed `{:error, reason}`, an exception, throw, exit or timeout | `:unknown` | the fixed notice "The tool did not return a confirmed result." | fails; the host reconciles the effect |
  | `{:unknown, reason, %Usage{}}` | `:unknown` | the same fixed notice | retains the usage report and still requires reconciliation |
  | any other tuple, a bare `:error`, a returned `%ExAgent.ModelRetry{}` (alone or in `{:error, _}`), a non-UTF-8 or non-binary message | `:unknown` | the same fixed notice | fails with `{:invalid_tool_result, name, :unsupported_return}` |
  | a value that is not JSON-portable, with no declared result schema | `:unknown` | the same fixed notice | fails with `{:invalid_tool_result, name, errors}` |
  | `{:defer, meta}`, `{:defer, meta, kind: :external \\| :input}` | `:deferred` | nothing until a result is supplied | pauses with a durable `:continuation`; otherwise `:unknown` and fails with `{:deferral_unsupported, name}` |
  | `{:defer, meta, kind: :timer, wake_at: utc_ms}` (candidate) | `:deferred` | nothing until a result is supplied or the timer elapses | pauses with a durable `:continuation` |
  | no return: the admission (hooks, validation, permissions, `:approve`) outlived the timeout | `:not_executed` | the fixed notice "The tool call was stopped before it ran." | fails with `{:tool_admission_timeout, name}` |

  Use `{:retry, message}` when the model's input can be corrected and repeating
  the call is safe, before any effect. Use `{:tool_error, message}` for a known,
  final outcome the model can act on ("not found", "conflict", a business
  rule); it is a confirmed result and is never re-executed on resume. Use
  `{:error, reason}` for a host or configuration failure the model cannot fix,
  and `{:unknown, reason}` when the effect may have happened. A fatal reason
  never enters the history or the provider request: read it from
  `ExAgent.RunError`.

  Return `{:defer, meta}` when the callable handed its work to the outside
  (a render job, a human form) and the result arrives later. `meta` is a JSON
  object of at most 64 KiB that the host sees in
  `ExAgent.Continuation.pending/2`, never the model. `kind: :external` (the
  default) means the outside work may have effects; `kind: :input` only waits
  for data. Use `{:defer, meta, kind: :timer, wake_at: utc_ms}` to wait for a
  supplied result until the Store clock reaches an absolute UTC millisecond
  timestamp. The two timer options may appear in either order. An elapsed
  timer supplies a local `:not_executed` result.
  Input and timer deferrals can be cancelled cleanly. The callable is never invoked again:
  the host records what happened with `ExAgent.Continuation.supply_result/4`
  and resumes. Frame3 agents and delegates use the root run's durable
  `:continuation`. Composition and Flow nodes do not support deferrals.
  """
  @type result ::
          value()
          | {:ok, value()}
          | {:ok, value(), ExAgent.Message.Usage.t()}
          | {:content, [map()]}
          | {:content, [map()], ExAgent.Message.Usage.t()}
          | {:tool_error, String.t()}
          | {:tool_error, String.t(), ExAgent.Message.Usage.t()}
          | {:retry, String.t()}
          | {:error, term()}
          | {:unknown, term()}
          | {:unknown, term(), ExAgent.Message.Usage.t()}
          | {:defer, map()}
          | {:defer, map(), [kind: :external | :input]}
          | {:defer, map(), [kind: :timer, wake_at: non_neg_integer()]}

  @type callback :: (ExAgent.RunContext.t(), map() -> result()) | (map() -> result())

  @type effect :: :read | :write

  @typedoc """
  A read-only lookup of a context-aware write's recorded result by its key.
  A confirmed outcome uses the status and JSON data of
  `ExAgent.Continuation.reconcile/5`. Use `:not_executed` only when the
  service certifies that the write did not run. Use `:unknown` when the
  service cannot establish its outcome.

  An arity-two lookup receives the key and the stored metadata of an external
  deferral. For a successful multimodal result, its data can be
  `ExAgent.Tool.Content`. The runtime only calls this form after the deferral
  has been recorded.
  """
  @type reconciler ::
          (String.t() -> {:confirmed, map()} | :not_executed | :unknown)
          | (String.t(), map() -> {:confirmed, map()} | :not_executed | :unknown)

  defstruct name: nil,
            description: nil,
            parameters_json_schema: %{},
            result_schema: nil,
            result_mode: :json,
            kind: :function,
            requires_approval: false,
            requires_deferral: false,
            takes_ctx: true,
            call: nil,
            effect: :write,
            reconcile: nil,
            reservation_cents: nil,
            max_retries: 1,
            delegation: nil,
            execution_binding: nil,
            code_mode: nil,
            mcp_legacy_result: nil,
            mcp_pinned: false,
            mcp_input: nil,
            prepared_validator: nil,
            prepared_result_validator: nil,
            timeout: nil,
            max_heap_bytes: nil,
            concurrency: :parallel

  @type t :: %__MODULE__{
          name: String.t(),
          description: String.t() | nil,
          parameters_json_schema: map() | boolean(),
          result_schema: map() | boolean() | nil,
          result_mode: :json | :multimodal,
          kind: kind(),
          requires_approval: boolean(),
          requires_deferral: boolean(),
          takes_ctx: boolean(),
          call: callback() | nil,
          effect: effect(),
          reconcile: reconciler() | nil,
          reservation_cents: ExAgent.UsageLimits.Budget.cents() | nil,
          max_retries: non_neg_integer(),
          timeout: pos_integer() | nil,
          max_heap_bytes: pos_integer() | nil,
          concurrency: :parallel | :exclusive
        }

  @type validation_error :: %{path: String.t(), keyword: String.t(), message: String.t()}

  @doc false
  def unconfirmed_error?(%ExAgent.CheckpointError{}), do: true

  def unconfirmed_error?({:jsonrpc_error, code}),
    do: code === ExAgent.MCP.Protocol.unconfirmed_effect_code()

  def unconfirmed_error?({:result_unconfirmed, _cause}), do: true
  def unconfirmed_error?({:delivery_unconfirmed, id}) when is_binary(id), do: true
  # A bare :delivery_unconfirmed from an application's tool or job is still
  # an uncertain effect, even though ExAgent's own calls attach the request id.
  def unconfirmed_error?(reason), do: reason in [:result_unconfirmed, :delivery_unconfirmed]

  @doc false
  def valid_execution_binding?(%{"adapter" => "sandbox"} = data),
    do: ExAgent.Sandbox.Binding.valid?(data)

  def valid_execution_binding?(data), do: ExAgent.MCP.Binding.valid?(data)

  @doc false
  def managed?(%__MODULE__{prepared_validator: {:managed, _}}), do: true
  def managed?(%__MODULE__{}), do: false

  @doc false
  # Provenance travels with the private validator cache. Tool and wire
  # definitions, callable identity and durable fingerprints keep their shape.
  def mark_managed(%__MODULE__{prepared_validator: {:managed, _}} = tool), do: tool

  def mark_managed(%__MODULE__{} = tool),
    do: %{tool | prepared_validator: {:managed, tool.prepared_validator}}

  @doc false
  def identity(%__MODULE__{} = tool),
    do: %{tool | prepared_validator: nil, prepared_result_validator: nil}

  @doc false
  def same_tool?(%__MODULE__{} = a, %__MODULE__{} = b), do: identity(a) === identity(b)

  @doc false
  # Reuse a prepared validator only for its exact schema. The private build
  # projection handles dialects and local references in Tool.Validator.
  @spec prepare(t()) ::
          {:ok, t()} | {:error, {:invalid_tool_schema, String.t() | nil, [validation_error()]}}
  def prepare(%__MODULE__{} = tool) do
    with {:ok, args} <- prepare_validator(tool.parameters_json_schema, tool.prepared_validator),
         {:ok, result} <- prepare_result_validator(tool) do
      {:ok, %{tool | prepared_validator: args, prepared_result_validator: result}}
    else
      {:error, errors} ->
        {:error, {:invalid_tool_schema, tool.name, errors}}
    end
  end

  defp prepare_result_validator(%__MODULE__{result_schema: nil}), do: {:ok, nil}

  defp prepare_result_validator(%__MODULE__{} = tool),
    do: prepare_validator(tool.result_schema, tool.prepared_result_validator)

  defp prepare_validator(schema, {:managed, cached}) do
    with {:ok, prepared} <- prepare_validator(schema, cached), do: {:ok, {:managed, prepared}}
  end

  defp prepare_validator(schema, {schema, _} = prepared), do: {:ok, prepared}

  defp prepare_validator(schema, _) do
    with {:ok, validator} <- ExAgent.Tool.Validator.prepare(schema),
         do: {:ok, {schema, validator}}
  end

  defp validator({:managed, prepared}), do: validator(prepared)
  defp validator({_, validator}), do: validator

  @doc """
  Validate arguments without invoking the callable or changing the original map.

  Atom and string object keys are compared as JSON strings; collisions and values
  outside the JSON data model are rejected. Values are never coerced and defaults
  are never inserted. Error paths are JSON pointers (the root is `""`).
  """
  @spec validate_args(t(), term()) :: {:ok, map()} | {:error, [validation_error()]}
  def validate_args(%__MODULE__{} = tool, args) when is_map(args) and not is_struct(args) do
    with {:ok, prepared} <- prepare(tool),
         {:ok, normal} <- ExAgent.Tool.JSON.normalize(args),
         {:ok, _} <-
           ExAgent.Tool.Validator.validate(normal, validator(prepared.prepared_validator)) do
      {:ok, args}
    else
      {:error, {:invalid_tool_schema, _name, errors}} -> {:error, errors}
      {:error, _} = error -> error
    end
  end

  def validate_args(%__MODULE__{}, _),
    do: ExAgent.Tool.JSON.error("", "type", "Tool arguments must be a JSON object")

  @doc """
  Check a successful result payload, preserving the original term.

  Pass the business value after unwrapping `{:ok, payload}` and applying any
  transformations. With a result schema, JSV checks the JSON emitted by Jason,
  including encodable structs and atoms. Duplicate object keys and encoding
  failures reject. A declared multimodal result is checked as typed content.
  Diagnostics are for the host and can include details of the rejected value.
  """
  @spec validate_result(t(), term()) :: {:ok, term()} | {:error, [validation_error()]}
  def validate_result(%__MODULE__{result_schema: nil} = tool, result),
    do: validate_result_payload(tool, result)

  def validate_result(%__MODULE__{} = tool, result) do
    with {:ok, _} <- checked_result_data(tool, result), do: {:ok, result}
  end

  @doc false
  def checked_result_data(%__MODULE__{} = tool, %ExAgent.Tool.Content{} = content),
    do: validate_result_payload(tool, content)

  def checked_result_data(%__MODULE__{} = tool, result) do
    with {:ok, {_, validator}} <- prepare_result_validator(tool),
         {:ok, data} <- ExAgent.Tool.JSON.result_data(result),
         do: ExAgent.Tool.Validator.validate(data, validator)
  end

  @doc false
  def validate_result_payload(
        %__MODULE__{result_mode: :multimodal, result_schema: nil},
        %ExAgent.Tool.Content{} = content
      ),
      do: ExAgent.Tool.Content.validate(content)

  def validate_result_payload(%__MODULE__{}, %ExAgent.Tool.Content{}),
    do: ExAgent.Tool.JSON.error("", "content", "Tool must declare result_mode: :multimodal")

  def validate_result_payload(%__MODULE__{}, result), do: ExAgent.Tool.JSON.encoded_result(result)

  @doc "Serialisable projection sent to the model: name + description + params."
  @spec definition(t()) :: map()
  def definition(%__MODULE__{} = tool) do
    %{
      name: tool.name,
      description: tool.description,
      parameters: tool.parameters_json_schema
    }
  end

  @new_options ~w(name description parameters_json_schema result_schema result_mode kind
                  requires_approval requires_deferral takes_ctx call effect reconcile reservation_cents
                  max_retries timeout concurrency max_heap_bytes)a

  @doc validated_options: {@new_options, []},
       candidate_options: [:reservation_cents, :max_heap_bytes]
  @doc """
  Build a tool by hand from a keyword list of its public fields. Unknown or duplicate
  options, a name that is neither nil nor a non-empty string and invalid
  execution controls raise `ArgumentError`. A tool given to an agent needs a
  name and a valid parameter schema; those are checked when a request offers it.
  Set `:result_schema` to validate successful JSON results. Use an object schema
  with an explicit `type: "object"` when exporting this tool with
  `ExAgent.MCP.Server`.
  """
  @spec new(keyword()) :: t()
  def new(opts) do
    tool = struct(__MODULE__, ExAgent.Options.validate!(opts, "Tool", @new_options))
    name? = is_nil(tool.name) or (is_binary(tool.name) and tool.name != "")
    ExAgent.Options.check!(name?, "Tool", :name, "a non-empty string")
    validate_execution!(tool)
  end

  @doc false
  def validate_invocation(%__MODULE__{} = tool) do
    with :ok <- validate_callable(tool) do
      case validate_execution(tool) do
        :ok -> :ok
        {:error, field} -> {:error, {:invalid_tool_control, tool.name, field}}
      end
    end
  end

  @doc false
  def validate_callable(%__MODULE__{takes_ctx: true, call: call}) when is_function(call, 2),
    do: :ok

  def validate_callable(%__MODULE__{takes_ctx: false, call: call}) when is_function(call, 1),
    do: :ok

  def validate_callable(tool), do: {:error, {:invalid_tool_callable, tool.name}}

  @doc false
  def validate_execution(%__MODULE__{result_mode: :multimodal, result_schema: schema})
      when not is_nil(schema), do: {:error, :result_schema}

  def validate_execution(%__MODULE__{result_mode: mode}) when mode not in [:json, :multimodal],
    do: {:error, :result_mode}

  def validate_execution(%__MODULE__{kind: kind})
      when kind not in [:function, :output, :external],
      do: {:error, :kind}

  def validate_execution(%__MODULE__{requires_approval: flag}) when not is_boolean(flag),
    do: {:error, :requires_approval}

  def validate_execution(%__MODULE__{requires_deferral: flag}) when not is_boolean(flag),
    do: {:error, :requires_deferral}

  def validate_execution(%__MODULE__{effect: effect}) when effect not in [:read, :write],
    do: {:error, :effect}

  def validate_execution(%__MODULE__{effect: effect, reconcile: reconcile, takes_ctx: takes_ctx})
      when not is_nil(reconcile) and
             (effect != :write or takes_ctx !== true or
                (not is_function(reconcile, 1) and not is_function(reconcile, 2))),
      do: {:error, :reconcile}

  def validate_execution(%__MODULE__{timeout: timeout})
      when not is_nil(timeout) and not (is_integer(timeout) and timeout > 0),
      do: {:error, :timeout}

  def validate_execution(%__MODULE__{concurrency: concurrency})
      when concurrency not in [:parallel, :exclusive],
      do: {:error, :concurrency}

  def validate_execution(%__MODULE__{max_retries: retries})
      when not is_integer(retries) or retries < 0,
      do: {:error, :max_retries}

  def validate_execution(%__MODULE__{} = tool) do
    cond do
      not is_nil(tool.reservation_cents) and
          (tool.kind == :output or tool.delegation != nil or tool.code_mode != nil or
             not ExAgent.UsageLimits.Money.reservation?(tool.reservation_cents)) ->
        {:error, :reservation_cents}

      not is_nil(tool.max_heap_bytes) and not valid_heap_limit?(tool.max_heap_bytes) ->
        {:error, :max_heap_bytes}

      true ->
        :ok
    end
  end

  @doc false
  def valid_heap_limit?(bytes) when is_integer(bytes) do
    word_bytes = :erlang.system_info(:wordsize)
    {:min_heap_size, minimum} = :erlang.system_info(:min_heap_size)
    # The process flag accepts a positive BEAM small integer in words.
    maximum = :erlang.bsl(1, word_bytes * 8 - 5) - 1
    div(bytes, word_bytes) in minimum..maximum
  end

  def valid_heap_limit?(_), do: false

  @doc false
  def validate_execution!(%__MODULE__{} = tool) do
    case validate_execution(tool) do
      :ok ->
        tool

      {:error, :timeout} ->
        ExAgent.Options.invalid!("Tool", :timeout, "nil or a positive integer")

      {:error, :result_mode} ->
        ExAgent.Options.invalid!("Tool", :result_mode, ":json or :multimodal")

      {:error, :result_schema} ->
        ExAgent.Options.invalid!("Tool", :result_schema, "nil with multimodal tool results")

      {:error, :kind} ->
        ExAgent.Options.invalid!(
          "Tool",
          :kind,
          ":function, :output or :external; use requires_approval: true for approval"
        )

      {:error, :requires_approval} ->
        ExAgent.Options.invalid!("Tool", :requires_approval, "a boolean")

      {:error, :requires_deferral} ->
        ExAgent.Options.invalid!("Tool", :requires_deferral, "a boolean")

      {:error, :effect} ->
        ExAgent.Options.invalid!("Tool", :effect, ":read or :write")

      {:error, :reconcile} ->
        ExAgent.Options.invalid!(
          "Tool",
          :reconcile,
          "nil or an arity-one or arity-two lookup for a write that takes context"
        )

      {:error, :reservation_cents} ->
        ExAgent.Options.invalid!(
          "Tool",
          :reservation_cents,
          "nil or a positive amount in cents within the adapter's range for a callable tool"
        )

      {:error, :concurrency} ->
        ExAgent.Options.invalid!("Tool", :concurrency, ":parallel or :exclusive")

      {:error, :max_retries} ->
        ExAgent.Options.invalid!("Tool", :max_retries, "a non-negative integer")

      {:error, :max_heap_bytes} ->
        ExAgent.Options.invalid!(
          "Tool",
          :max_heap_bytes,
          "nil or a byte count in the VM's allowed heap range"
        )
    end
  end
end
