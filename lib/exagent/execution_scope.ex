defmodule ExAgent.ExecutionScope do
  alias ExAgent.ExecutionScope.Totals
  @moduledoc false
  use GenServer

  alias ExAgent.{CostGuard, Fixture, Model, Permissions, UsageCoverage, UsageLimits, Retention}
  alias ExAgent.Continuation.{Capabilities, Lease}
  alias ExAgent.Message.Usage
  alias ExAgent.Tool.Identity

  @empty_usage Usage.sum([])
  @empty_accounting UsageCoverage.project(@empty_usage)

  # In addition to format_status/1, protect callback arguments rendered by
  # OTP stacktraces while an active request still owns a model or callback.
  defmodule State do
    @moduledoc false
    @derive {Inspect, only: [:durable]}
    @enforce_keys [:owner, :root, :nodes, :revision]
    defstruct owner: nil,
              root: nil,
              nodes: %{},
              revision: nil,
              operations: %{},
              tool_receipts: %{},
              batches: MapSet.new(),
              batch_counts: %{},
              retry_batches: %{},
              durable: false,
              continuation_lease: nil
  end

  @enforce_keys [:pid, :token, :run_id, :root_run_id]
  defstruct [
    :pid,
    :token,
    :run_id,
    :root_run_id,
    :parent_run_id,
    :deadline,
    :fixture,
    :admission
  ]

  @type t :: %__MODULE__{
          pid: pid(),
          token: reference(),
          run_id: String.t(),
          root_run_id: String.t(),
          parent_run_id: String.t() | nil,
          deadline: integer() | nil
        }

  @doc false
  def start(run_id, model, opts) do
    with :ok <- validate_options(opts),
         {:ok, model_id} <- admitted_identity(model),
         {:ok, pid} <- GenServer.start(__MODULE__, {self(), run_id, model_id, opts}) do
      call(pid, :root)
    end
  end

  # A host composition owns restrictions and totals, never a model operation.
  # The marker is trusted runtime state, not an option or authority from JSON.
  @doc false
  def start_structural(run_id, opts) do
    with :ok <- validate_structural_options(opts),
         {:ok, pid} <- GenServer.start(__MODULE__, {:structural, self(), run_id, opts}) do
      call(pid, :root)
    end
  end

  @doc false
  def validate_structural_options(opts) do
    with :ok <- validate_options(opts),
         false <- is_function(opts[:estimate_cost], 1) do
      :ok
    else
      true -> {:error, :structural_scope_requires_model_aware_estimator}
      error -> error
    end
  end

  @doc false
  def join(%__MODULE__{} = parent, run_id, model, opts) do
    with :ok <- validate_options(opts),
         {:ok, model_id} <- admitted_identity(model) do
      call(parent.pid, {:join, parent.token, run_id, model_id, opts})
    end
  end

  @doc false
  def join_for(%__MODULE__{} = parent, run_id, model, opts, owner) when is_pid(owner) do
    with :ok <- validate_options(opts),
         {:ok, model_id} <- admitted_identity(model) do
      call(parent.pid, {:join_for, parent.token, run_id, model_id, opts, owner})
    end
  end

  @doc false
  def check(scope), do: call(scope.pid, {:check, scope.token})

  @doc false
  def working_get(scope, key), do: call(scope.pid, {:working_get, scope.token, key})

  @doc false
  def working_put(scope, key, pos, value),
    do: call(scope.pid, {:working_put, scope.token, key, pos, value})

  @doc false
  def working_take(scope, key), do: call(scope.pid, {:working_take, scope.token, key})

  # Trusted runtime marker, never an option or a field of a run context: a
  # continuation Writer journals this tree's effects. Set when the Writer opens
  # and never cleared, so run_child/4 can refuse an unjournaled child even when
  # the caller rewrites its context. Not persisted.
  @doc false
  def mark_durable(%__MODULE__{pid: pid}), do: call(pid, :mark_durable)
  def mark_durable(_), do: {:error, :invalid_parent_execution_scope}

  @doc false
  def bind_continuation_lease(scope, lease),
    do: call(scope.pid, {:bind_continuation_lease, scope.token, lease})

  @doc false
  def limit_deadline(scope, deadline), do: %{scope | deadline: minimum(scope.deadline, deadline)}

  @doc false
  def inherit_model_admission(%__MODULE__{admission: nil}, agent), do: agent

  def inherit_model_admission(%__MODULE__{admission: {limiter, budget}}, agent),
    do: %{
      agent
      | rate_limiter: limiter || agent.rate_limiter,
        spend_budget: budget || agent.spend_budget
    }

  @doc false
  def spend_budget(scope, fallback \\ nil)
  def spend_budget(%__MODULE__{admission: {_, budget}}, fallback), do: budget || fallback
  def spend_budget(_scope, fallback), do: fallback

  @doc false
  def check_lease(nil), do: :ok
  def check_lease(scope), do: call(scope.pid, {:check_lease, scope.token})

  @doc false
  def durable?(%__MODULE__{pid: pid}), do: call(pid, :durable?) == true

  # Not ledger rollback: any operation or descendant forbids removal.
  @doc false
  def discard_empty_child(%__MODULE__{} = parent, %__MODULE__{pid: pid} = child)
      when parent.pid == pid,
      do: call(pid, {:discard_empty_child, parent.token, child.token})

  @doc false
  def check_request(scope), do: call(scope.pid, {:request_check, scope.token})

  @doc false
  def restrict_usage(_scope, nil), do: :ok

  def restrict_usage(scope, %UsageLimits{} = limits),
    do: call(scope.pid, {:restrict_usage, scope.token, limits})

  @doc false
  def independent_model_options(scope, opts) do
    with :ok <- call(scope.pid, {:check_independent_model, scope.token}) do
      opts = if scope.fixture, do: Keyword.put(opts, :fixture, scope.fixture), else: opts
      {:ok, Keyword.put(opts, :deadline, minimum(opts[:deadline], scope.deadline))}
    end
  end

  @doc false
  def watch_worker(scope) do
    with :ok <- check(scope), do: {:ok, watch(scope.pid, self(), nil)}
  end

  @doc false
  def admit_request(scope, id, model) do
    with {:ok, descriptors} <- call(scope.pid, {:pricing, scope.token}),
         :ok <- accounting_preflight(descriptors, model),
         :ok <- call(scope.pid, {:admit_request, scope.token, id, model, descriptors}) do
      :ok
    end
  end

  @doc false
  def check_reserved_request(scope, id),
    do: call(scope.pid, {:check_reserved_request, scope.token, id})

  @doc false
  def check_normalized_tokens(nil), do: :ok

  def check_normalized_tokens(scope),
    do: call(scope.pid, {:normalized_tokens, scope.token})

  @doc false
  def tool_request_id(ref) when is_binary(ref), do: "model-" <> ref

  @doc false
  def admit_tools(scope, id, count), do: call(scope.pid, {:admit_tools, scope.token, id, count})

  @doc false
  def admit_retry_tool(scope, id, request),
    do: call(scope.pid, {:admit_retry_tool, scope.token, id, request})

  @doc false
  def check_reserved_tools(scope, id),
    do: call(scope.pid, {:check_reserved_tools, scope.token, id})

  @doc "Replaces the cumulative usage snapshot of one model request."
  def record_usage(scope, id, usage, complete? \\ false) do
    {usage, retention_error} = Retention.retain_usage(usage)

    with :ok <- validate_usage(usage),
         {:ok, model, descriptors, previous, previous_costs} <-
           call(scope.pid, {:operation, scope.token, id, usage, complete?}) do
      terminal_usage = usage
      usage = UsageCoverage.merge_reports(previous, usage) |> Usage.qualify()
      usage = if terminal_usage == nil, do: Usage.partial(usage), else: usage
      {usage, merged_retention_error} = Retention.usage(usage)

      estimates =
        if terminal_usage == nil,
          do: {:ok, previous_costs},
          else: estimate(descriptors, model, usage, terminal_usage)

      {costs, error} =
        case estimates do
          {:ok, costs} -> {costs, nil}
          {:error, reason, costs} -> {costs, reason}
        end

      costs = preserve_cost_subtotals(descriptors, usage, costs, previous_costs)

      result =
        if retention_error || merged_retention_error || error,
          do: {:error, retention_error || merged_retention_error || error},
          else: accounting_check(descriptors, usage, costs, terminal_usage != nil)

      # Bound the result before sending it to the ledger, whose terminal reply
      # is retained and returned verbatim on duplicate accounting notifications.
      result =
        case result do
          {:error, reason} -> {:error, Retention.reason(reason)}
          :ok -> :ok
        end

      usage =
        case result do
          {:error, {:retention_limit_exceeded, %{boundary: boundary, bytes: bytes, limit: limit}}} ->
            %{
              usage
              | payload_omitted: usage.payload_omitted || Retention.marker(boundary, bytes, limit)
            }

          _ ->
            usage
        end

      call(scope.pid, {:record, scope.token, id, usage, costs, complete?, terminal_usage, result})
    else
      {:recorded, result} -> result
      error -> error
    end
  end

  @doc false
  def finish_request(scope, id), do: call(scope.pid, {:finish_request, scope.token, id})

  @doc "Accounts legacy tool-contributed usage once, without inventing its model's price."
  def contribute(scope, id, %Usage{} = usage) do
    {usage, error} = Retention.retain_usage(usage)
    result = call(scope.pid, {:contribute, scope.token, id, usage})
    if error, do: {:error, error}, else: result
  end

  def contribute(_scope, _id, nil), do: :ok

  @doc false
  def observe_tool(scope, id, input), do: call(scope.pid, {:observe_tool, scope.token, id, input})

  @doc false
  def retain_uncertain_tool_usage(scope, id),
    do: call(scope.pid, {:retain_uncertain_tool_usage, scope.token, id})

  @doc false
  def snapshot(scope), do: call(scope.pid, {:snapshot, scope.token})

  @doc false
  def wrap_up_reason(scope, margins), do: call(scope.pid, {:wrap_up_reason, scope.token, margins})

  @doc false
  def export_tree(scope), do: call(scope.pid, {:export_tree, scope.token})

  @doc false
  def export_node(scope), do: call(scope.pid, {:export_node, scope.token})

  @doc false
  def authority(scope), do: call(scope.pid, {:authority, scope.token})

  @doc false
  def restore_tree(scope, data), do: call(scope.pid, {:restore_tree, scope.token, data})

  @doc false
  def restore_composition_tree(scope, frame),
    do: call(scope.pid, {:restore_composition_tree, scope.token, frame})

  @doc false
  def decision(scope, tool), do: elem(decision(scope, tool, %{}), 0)

  @doc false
  def decision(scope, tool, args) do
    with {:ok, policies} <- call(scope.pid, {:policies, scope.token}) do
      matches =
        Enum.map(policies, fn
          {nil, _} -> {:allow, nil}
          {permissions, _} -> Permissions.match_rule(permissions, tool.name, args)
        end)

      Permissions.intersect(matches, tool.requires_approval)
    else
      _ -> {:deny, nil}
    end
  end

  @doc false
  def permits_edit?(scope, name, original, edited) do
    with {:ok, policies} <- call(scope.pid, {:policies, scope.token}) do
      Enum.all?(policies, fn
        {nil, _} -> true
        {permissions, _} -> Permissions.permits_edit?(permissions, name, original, edited)
      end)
    else
      _ -> false
    end
  end

  # Read the already-priced operation without invoking estimators again. This
  # projection contains no model/configuration and is not an accounting mutation.
  @doc false
  def request_snapshot(scope, id), do: call(scope.pid, {:request_snapshot, scope.token, id})

  @doc false
  def accounted?(scope, run_id), do: call(scope.pid, {:accounted, scope.token, run_id}) == true

  @doc false
  def finish_run(scope), do: call(scope.pid, {:finish_run, scope.token})

  @doc false
  def stop(scope) do
    try do
      GenServer.stop(scope.pid, :normal)
    catch
      :exit, _ -> :ok
    end
  end

  @doc false
  def authorize(scope, tool, tool_call, request_id) do
    with {:ok, policies} <- call(scope.pid, {:policies, scope.token}) do
      decisions = tool_decisions(policies, tool, tool_call.args)

      if Enum.any?(decisions, fn {action, _} -> action not in [:allow, :ask] end) do
        :deny
      else
        # A reviewer the callback runs with ExAgent.run/3 uses this run's fixture.
        with {:ok, args} <-
               ExAgent.Fixture.with_ambient(scope.fixture, fn ->
                 resolve_approvals(decisions, tool_call)
               end),
             :ok <- check_reserved_tools(scope, request_id) do
          if args === tool_call.args, do: :allow, else: {:allow, args}
        end
      end
    else
      _ -> :deny
    end
  end

  defp tool_decisions(policies, tool, args) do
    decisions =
      Enum.map(policies, fn {permissions, approve} ->
        {if(permissions, do: Permissions.decide(permissions, tool.name, args), else: :allow),
         approve}
      end)

    if tool.requires_approval and Enum.all?(decisions, &(elem(&1, 0) == :allow)) do
      approve = policies |> Enum.reverse() |> Enum.find_value(&elem(&1, 1))
      [{:ask, approve}]
    else
      decisions
    end
  end

  # Policies resolve in order: an edit is what the next reviewer sees, and the
  # first denial wins with its message.
  defp resolve_approvals(decisions, %{tool_name: name} = tool_call) do
    Enum.reduce_while(decisions, {:ok, tool_call.args}, fn {action, approve}, {:ok, args} ->
      case Permissions.resolve(action, %{tool_call | args: args}, approve) do
        :allow -> {:cont, {:ok, args}}
        {:allow, edited} -> {:cont, {:ok, edited}}
        denial -> {:halt, denial}
      end
    end)
  rescue
    reason -> {:error, {:tool_approval_failed, name, reason}}
  catch
    kind, reason -> {:error, {:tool_approval_failed, name, {kind, reason}}}
  end

  @doc false
  def remaining_timeout(%__MODULE__{deadline: deadline}, timeout),
    do: remaining_timeout(deadline, timeout)

  def remaining_timeout(nil, timeout), do: timeout

  def remaining_timeout(deadline, timeout) when is_integer(deadline) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)
    if is_integer(timeout), do: min(timeout, remaining), else: remaining
  end

  defp call(pid, message) do
    try do
      GenServer.call(pid, message)
    catch
      :exit, _ -> {:error, :execution_scope_closed}
    end
  end

  @impl true
  def init({:structural, owner, run_id, opts}) do
    {:ok, state} = init({owner, run_id, nil, opts})
    {:ok, put_in(state.nodes[state.root].structural, true)}
  end

  def init({owner, run_id, model_id, opts}) do
    node = node(owner, run_id, model_id, opts, nil)

    {:ok,
     %State{owner: owner, root: node.token, nodes: %{node.token => node}, revision: make_ref()}}
  end

  @impl true
  def format_status(status), do: ExAgent.Runtime.format_status(status, :redacted)

  @impl true
  def handle_call(:root, _, state), do: {:reply, {:ok, handle(state, state.root)}, state}

  # A private node table is allocated on the first write. The execution scope
  # owns it so a killed task or caller cannot leak working data.
  def handle_call({:working_get, token, key}, _, state) do
    value =
      case state.nodes[token] do
        %{working_table: table} -> :ets.lookup_element(table, key, 3, nil)
        _ -> nil
      end

    {:reply, {:ok, value}, state}
  end

  def handle_call({:working_put, token, key, position, value}, _, state) do
    case active_node(state, token) do
      {:ok, node} ->
        table =
          Map.get_lazy(node, :working_table, fn -> :ets.new(:exagent_working, [:private]) end)

        reply =
          if :ets.lookup_element(table, key, 2, nil) < position do
            :ets.insert(table, {key, position, value})
            :ok
          else
            {:error, :conflict}
          end

        {:reply, reply, put_in(state.nodes[token], Map.put(node, :working_table, table))}

      error ->
        {:reply, error, state}
    end
  end

  def handle_call({:working_take, token, key}, _, state) do
    with %{working_table: table} <- state.nodes[token],
         [{^key, _, value}] <- :ets.take(table, key) do
      {:reply, value, state}
    else
      _ -> {:reply, nil, state}
    end
  end

  def handle_call(:mark_durable, _, state) do
    if Enum.any?(state.nodes, fn {_, node} -> node.active and node.depth_left != :infinity end),
      do: {:reply, Capabilities.reject(:max_depth), state},
      else: {:reply, :ok, %{state | durable: true}}
  end

  def handle_call(:durable?, _, state), do: {:reply, state.durable, state}

  def handle_call({:bind_continuation_lease, token, lease}, _, %{continuation_lease: nil} = state) do
    if Map.has_key?(state.nodes, token) do
      nodes =
        Map.new(state.nodes, fn {key, node} -> {key, limit_deadline(node, lease.deadline)} end)

      {:reply, :ok, %{state | durable: true, continuation_lease: lease, nodes: nodes}}
    else
      {:reply, {:error, :invalid_execution_scope}, state}
    end
  end

  def handle_call({:bind_continuation_lease, _, _}, _, state),
    do: {:reply, {:error, :invalid_execution_scope}, state}

  def handle_call({:check_lease, token}, _, state) do
    reply = with {:ok, _} <- active_node(state, token), do: :ok
    {:reply, reply, state}
  end

  def handle_call({:join_for, parent, run_id, model, opts, owner}, _, state),
    do: handle_call({:join, parent, run_id, model, opts}, {owner, nil}, state)

  def handle_call({:discard_empty_child, parent, token}, _, state) do
    with %{parent_run_id: parent_id, requests: 0, tools: 0} <- state.nodes[token],
         %{run_id: ^parent_id} <- state.nodes[parent],
         false <-
           Enum.any?(state.nodes, fn {id, node} -> id != token and token in node.ancestors end),
         false <- Enum.any?(state.operations, fn {_, op} -> token in op.ancestors end),
         false <- Enum.any?(state.retry_batches, fn {_, batch} -> batch.token == token end) do
      state = close_node(state, token)
      {:reply, :ok, %{state | nodes: Map.delete(state.nodes, token)}}
    else
      _ -> {:reply, {:error, :scope_child_not_empty}, state}
    end
  end

  def handle_call({:join, parent_token, run_id, model_id, opts}, {owner, _}, state) do
    with {:ok, parent} <- active_node(state, parent_token),
         :ok <- admit_child_depth(parent, state.durable, opts),
         false <- Enum.any?(state.nodes, fn {_, node} -> node.run_id == run_id end) do
      child = node(owner, run_id, model_id, opts, parent)
      child = %{child | guardian: watch(self(), owner, state.owner)}
      state = put_in(state.nodes[child.token], child)
      {:reply, {:ok, handle(state, child.token)}, state}
    else
      true -> {:reply, {:error, :duplicate_run_id}, state}
      {:error, _} = error -> {:reply, error, state}
    end
  end

  def handle_call({:check, token}, _, state) do
    reply =
      with {:ok, node} <- active_node(state, token),
           do:
             check_ancestors(state, node, fn ancestor ->
               {usage, _} = totals(state, ancestor)
               Retention.usage_error(usage)
             end)

    {:reply, reply, state}
  end

  def handle_call({:request_check, token}, _, state),
    do: {:reply, admission_check(state, token), state}

  def handle_call({:normalized_tokens, token}, _, state) do
    reply =
      with {:ok, node} <- effect_node(state, token) do
        check_ancestors(state, node, fn ancestor ->
          check_limits(ancestor, fn limits ->
            dimension = Enum.find(UsageLimits.dimensions(limits), &(&1 != "cost"))

            if limits.accounting == :strict and dimension,
              do: {:error, {:accounting_unavailable, dimension, :normalized_only}},
              else: :ok
          end)
        end)
      end

    {:reply, reply, state}
  end

  def handle_call({:restrict_usage, token, limits}, {owner, _}, state) do
    case active_node(state, token) do
      {:ok, %{owner: ^owner} = node} ->
        if state.durable and (node.structural or not is_nil(node.parent_run_id)) do
          {:reply, ExAgent.Continuation.Capabilities.reject(:handoff), state}
        else
          limits = Enum.uniq([limits | node[:handoff_limits] || []])
          {:reply, :ok, put_in(state.nodes[token][:handoff_limits], limits)}
        end

      {:error, _} = error ->
        {:reply, error, state}

      _ ->
        {:reply, {:error, :invalid_execution_scope}, state}
    end
  end

  def handle_call({:check_independent_model, token}, _, state) do
    reply =
      with {:ok, node} <- effect_node(state, token) do
        check_ancestors(state, node, fn ancestor ->
          if bounded_requests?(ancestor) ||
               Enum.any?(limit_policies(ancestor), &UsageLimits.metric_limits?/1) ||
               ancestor.max_concurrent,
             do: {:error, :continuation_child_descriptor_required},
             else: :ok
        end)
      end

    {:reply, reply, state}
  end

  def handle_call({:pricing, token}, _, state) do
    reply =
      with {:ok, node} <- effect_node(state, token) do
        {:ok,
         Enum.map(node.ancestors, fn token ->
           ancestor = state.nodes[token]

           %{
             token: token,
             estimator: ancestor.estimator,
             model_id: ancestor.estimator_model_id,
             limits: ancestor.limits,
             handoff_limits: ancestor[:handoff_limits],
             bounded: Enum.any?(ancestor.ancestors, &bounded_requests?(state.nodes[&1]))
           }
         end)}
      end

    {:reply, reply, state}
  end

  def handle_call({:admit_request, token, id, model, descriptors}, _, state) do
    with :ok <- admission_check(state, token),
         false <- Map.has_key?(state.operations, id),
         :ok <- concurrency_check(state, token) do
      node = state.nodes[token]

      operation = %{
        kind: :model,
        token: token,
        ancestors: node.ancestors,
        model: model,
        descriptors: descriptors,
        usage: nil,
        costs: %{},
        complete: false,
        finalized: false,
        terminal_usage: nil,
        record_result: :ok,
        active: true
      }

      state = put_operation(state, id, operation)

      state =
        Enum.reduce(node.ancestors, state, fn ancestor, state ->
          update_in(state.nodes[ancestor], fn node ->
            %{node | requests: node.requests + 1, open: MapSet.put(node.open, id)}
          end)
        end)

      {:reply, :ok, state}
    else
      true -> {:reply, {:error, :duplicate_operation_id}, state}
      {:error, _} = error -> {:reply, error, state}
    end
  end

  def handle_call({:check_reserved_request, token, id}, _, state) do
    result =
      with {:ok, node} <- active_node(state, token),
           %{token: ^token, kind: :model, active: true} <- Map.get(state.operations, id) do
        # This request has reserved a slot but cannot have reported usage yet.
        resource_check(state, node, id)
      else
        {:error, _} = error -> error
        _ -> {:error, :unknown_operation}
      end

    {:reply, result, state}
  end

  def handle_call({:admit_tools, token, id, count}, _, state) do
    with {:ok, node} <- effect_node(state, token),
         true <- is_integer(count) and count >= 0,
         false <- MapSet.member?(state.batches, id),
         :ok <- resource_check(state, node),
         :ok <-
           check_ancestors(state, node, fn ancestor ->
             check_limits(ancestor, &UsageLimits.check_tool_calls(&1, ancestor.tools, count))
           end) do
      state =
        Enum.reduce(node.ancestors, state, fn ancestor, state ->
          update_in(state.nodes[ancestor].tools, &(&1 + count))
        end)

      {:reply, :ok,
       %{
         state
         | batches: MapSet.put(state.batches, id),
           batch_counts: Map.put(state.batch_counts, id, count)
       }}
    else
      {:error, _} = error -> {:reply, error, state}
      _ -> {:reply, {:error, :invalid_tool_batch_admission}, state}
    end
  end

  def handle_call({:check_reserved_tools, token, id}, _, state) do
    result =
      with {:ok, node} <- active_node(state, token),
           true <- MapSet.member?(state.batches, id),
           %{token: ^token} <- Map.get(state.operations, id),
           :ok <- resource_check(state, node) do
        check_ancestors(state, node, fn ancestor ->
          check_limits(ancestor, fn limits ->
            with :ok <- UsageLimits.check_tool_calls(limits, ancestor.tools, 0) do
              if limits.request_limit && ancestor.requests > limits.request_limit,
                do: {:error, {:usage_limit_exceeded, :requests, ancestor.requests}},
                else: :ok
            end
          end)
        end)
      else
        {:error, _} = error -> error
        _ -> {:error, :invalid_tool_batch_admission}
      end

    {:reply, result, state}
  end

  def handle_call({:admit_retry_tool, token, id, request}, _, state) do
    with {:ok, node} <- effect_node(state, token),
         true <- ExAgent.Continuation.Record.text?(id) and MapSet.member?(state.batches, request),
         %{token: ^token} <- state.operations[request],
         :ok <- resource_check(state, node) do
      case state.retry_batches[id] do
        %{token: ^token, request_id: ^request} ->
          {:reply, :ok, state}

        nil ->
          case check_ancestors(state, node, fn ancestor ->
                 check_limits(ancestor, &UsageLimits.check_tool_calls(&1, ancestor.tools, 1))
               end) do
            :ok ->
              state =
                Enum.reduce(node.ancestors, state, fn ancestor, acc ->
                  update_in(acc.nodes[ancestor].tools, &(&1 + 1))
                end)

              {:reply, :ok, put_in(state.retry_batches[id], %{token: token, request_id: request})}

            error ->
              {:reply, error, state}
          end

        _ ->
          {:reply, {:error, :invalid_retry_admission}, state}
      end
    else
      {:error, _} = error -> {:reply, error, state}
      _ -> {:reply, {:error, :invalid_retry_admission}, state}
    end
  end

  def handle_call({:operation, token, id, usage, complete?}, _, state) do
    reply =
      case Map.get(state.operations, id) do
        %{token: ^token, finalized: true} = operation ->
          if complete? and usage == operation.terminal_usage,
            do: {:recorded, operation.record_result},
            else: {:error, :request_already_finalized}

        %{token: ^token} = operation ->
          {:ok, operation.model, operation.descriptors, operation.usage, operation.costs}

        _ ->
          {:error, :unknown_operation}
      end

    {:reply, reply, state}
  end

  def handle_call({:record, token, id, usage, costs, complete?, terminal_usage, result}, _, state) do
    case Map.get(state.operations, id) do
      %{token: ^token, finalized: true} = operation ->
        if complete? and terminal_usage == operation.terminal_usage,
          do: {:reply, operation.record_result, state},
          else: {:reply, {:error, :request_already_finalized}, state}

      %{token: ^token} = operation ->
        operation = %{
          operation
          | usage: usage || operation.usage,
            costs: if(usage, do: costs, else: operation.costs),
            complete: complete? and Usage.complete?(usage),
            finalized: complete?,
            terminal_usage: terminal_usage,
            record_result: result
        }

        {:reply, result, put_operation(state, id, operation)}

      _ ->
        {:reply, {:error, :unknown_operation}, state}
    end
  end

  def handle_call({:finish_request, token, id}, _, state) do
    case Map.get(state.operations, id) do
      %{token: ^token, finalized: true, active: false, priced_usages: _} ->
        {:reply, :ok, state}

      %{token: ^token} = operation ->
        {:reply, :ok, close_request(state, id, operation)}

      _ ->
        {:reply, {:error, :unknown_operation}, state}
    end
  end

  def handle_call({:retain_uncertain_tool_usage, token, id}, from, state) do
    if Map.has_key?(state.operations, {:tool_usage, token, id}),
      do: {:reply, :ok, state},
      else: handle_call({:contribute, token, id, Usage.qualify(nil)}, from, state)
  end

  def handle_call({:contribute, token, id, usage}, _, state) do
    with %{active: true} = node <- Map.get(state.nodes, token),
         :ok <- executable_node(node),
         :ok <- validate_usage(usage),
         false <- accounted_tool_request?(state, node, id) do
      key = {:tool_usage, token, id}

      operation = %{
        kind: :external,
        token: token,
        ancestors: node.ancestors,
        usage: usage,
        costs: %{},
        complete: complete_usage?(usage),
        active: false
      }

      # A legacy tool contribution can replace its previous report.
      state =
        if Map.has_key?(state.operations, key),
          do: state |> put_operation(key, operation) |> rebuild_totals(),
          else: settle_operation(state, key, operation)

      {:reply, :ok, state}
    else
      true -> {:reply, :ok, state}
      {:error, _} = error -> {:reply, error, state}
      _ -> {:reply, {:error, :execution_scope_closed}, state}
    end
  end

  def handle_call({:observe_tool, token, id, input}, _, state) do
    alias ExAgent.Continuation.ToolEvidence
    key = {:tool_usage, token, id}
    fingerprint = :crypto.hash(:sha256, :erlang.term_to_binary(input))

    case state.tool_receipts[key] do
      {^fingerprint, observation, result} ->
        {:reply, {:ok, observation, result}, state}

      {_, _, _} ->
        {:reply, {:error, :tool_accounting_conflict}, state}

      nil ->
        with %{active: true} = node <- state.nodes[token],
             :ok <- executable_node(node),
             false <- Map.has_key?(state.operations, key) do
          {observation, usage, error} = ToolEvidence.observe(input)

          operation =
            if usage,
              do: %{
                kind: :external,
                token: token,
                ancestors: node.ancestors,
                usage: usage,
                costs: %{},
                complete: complete_usage?(usage),
                active: false
              }

          observation =
            if operation do
              ancestors =
                Map.new(node.ancestors, fn ancestor ->
                  {state.nodes[ancestor].run_id, Usage.to_map(priced_usage(operation, ancestor))}
                end)

              Map.put(observation, "application", %{
                "status" => "contributed",
                "complete" => operation.complete,
                "ancestors" => ancestors
              })
            else
              observation
            end

          candidate = if operation, do: settle_operation(state, key, operation), else: state

          with true <- ToolEvidence.observation?(observation),
               {:ok, _} <- ExAgent.Continuation.ScopeLedger.export(candidate, &priced_usage/2) do
            result = if error, do: {:error, error}, else: :ok
            next = put_in(candidate.tool_receipts[key], {fingerprint, observation, result})

            next =
              if error,
                do: Enum.reduce(node.ancestors, next, &put_in(&2.nodes[&1].rejected, true)),
                else: next

            {:reply, {:ok, observation, result}, next}
          else
            _ -> {:reply, {:error, :invalid_tool_accounting}, state}
          end
        else
          true -> {:reply, {:error, :tool_accounting_conflict}, state}
          _ -> {:reply, {:error, :execution_scope_closed}, state}
        end
    end
  end

  def handle_call({:snapshot, token}, _, state) do
    case Map.fetch(state.nodes, token) do
      {:ok, node} ->
        {usage, complete?} = totals(state, node)

        accounting =
          cond do
            node.rejected -> UsageCoverage.incomplete(usage)
            complete? and usage === @empty_usage -> @empty_accounting
            true -> UsageCoverage.project(usage, complete?)
          end

        snapshot =
          Map.merge(accounting, %{
            request_count: node.requests,
            tool_calls: node.tools,
            root_run_id: node.root_run_id,
            parent_run_id: node.parent_run_id
          })

        {:reply, {:ok, snapshot}, state}

      :error ->
        {:reply, {:error, :invalid_execution_scope}, state}
    end
  end

  def handle_call({:wrap_up_reason, token, margins}, _, state) do
    reply =
      with {:ok, node} <- active_node(state, token) do
        reason =
          Enum.find_value(node.ancestors, fn token ->
            node = state.nodes[token]
            {usage, complete} = totals(state, node)

            total = %{
              usage: usage,
              complete: complete,
              request_count: node.requests,
              tool_calls: node.tools
            }

            Enum.find_value(limit_policies(state.nodes[token]), fn limits ->
              ExAgent.UsageLimits.WrapUp.near_limit(limits, total, margins)
            end)
          end)

        {:ok, reason}
      end

    {:reply, reply, state}
  end

  def handle_call({:export_tree, token}, _, state) do
    reply =
      if token == state.root,
        do: ExAgent.Continuation.ScopeLedger.export(state, &priced_usage/2),
        else: {:error, :invalid_execution_scope}

    {:reply, reply, state}
  end

  def handle_call({:export_node, token}, _, state) do
    case Map.fetch(state.nodes, token) do
      {:ok, node} ->
        operations =
          for {id, %{token: ^token} = operation} <- state.operations do
            %{
              "id" => operation_key(id),
              "usage" => Usage.to_map(priced_usage(operation, token)),
              "complete" => operation.complete
            }
          end

        batches =
          Map.filter(state.batch_counts, fn {id, _} ->
            match?(%{token: ^token}, state.operations[id])
          end)

        {:reply,
         {:ok,
          %{
            "scope_version" => 1,
            "run_id" => node.run_id,
            "requests" => Enum.count(operations, &match?(["model", _], &1["id"])),
            "tools" =>
              Enum.sum(Map.values(batches)) +
                Enum.count(state.retry_batches, fn {_, batch} -> batch.token == token end),
            "operations" => operations,
            "batches" => batches
          }}, state}

      :error ->
        {:reply, {:error, :invalid_execution_scope}, state}
    end
  end

  def handle_call({:restore_composition_tree, token, frame}, {owner, _}, state) do
    case composition_candidate(state, owner, token, frame) do
      {:ok, candidate} -> {:reply, :ok, rebuild_totals(candidate)}
      _ -> {:reply, {:error, :invalid_scope_checkpoint}, state}
    end
  end

  def handle_call({:restore_tree, token, data}, _, state) do
    if token == state.root and map_size(state.operations) == 0 and
         map_size(state.batch_counts) == 0 do
      case ExAgent.Continuation.ScopeLedger.restore(state, data) do
        {:ok, restored} -> {:reply, :ok, rebuild_totals(restored)}
        error -> {:reply, error, state}
      end
    else
      {:reply, {:error, :invalid_scope_checkpoint}, state}
    end
  end

  def handle_call({:request_snapshot, token, id}, _, state) do
    reply =
      case Map.get(state.operations, id) do
        %{token: ^token} = operation ->
          {:ok, UsageCoverage.project(priced_usage(operation, token), operation.complete)}

        _ ->
          {:error, :unknown_operation}
      end

    {:reply, reply, state}
  end

  def handle_call({:accounted, token, run_id}, _, state) do
    found =
      Enum.any?(state.nodes, fn {_, node} -> node.run_id == run_id and token in node.ancestors end)

    {:reply, found, state}
  end

  def handle_call({:policies, token}, _, state) do
    reply =
      with {:ok, node} <- active_node(state, token) do
        {:ok,
         Enum.flat_map(node.ancestors, fn token ->
           n = state.nodes[token]

           [{n.permissions, n.approve}, {n.permission_floor, nil}] ++
             Enum.map(n.permission_floors, &{&1, nil})
         end)}
      end

    {:reply, reply, state}
  end

  def handle_call({:authority, token}, _, state) do
    reply =
      with {:ok, node} <- active_node(state, token),
           do: {:ok, ExAgent.Continuation.Authority.capture(node)}

    {:reply, reply, state}
  end

  def handle_call({:finish_run, token}, _, state) do
    cancel_descendants(state, token, token)
    {:reply, :ok, close_node(state, token)}
  end

  @impl true
  def handle_info({:DOWN, monitor, :process, owner, _}, state) do
    if owner == state.owner do
      cancel_descendants(state, state.root)
      {:stop, :normal, state}
    else
      tokens = for {token, node} <- state.nodes, node.monitor == monitor, do: token

      state =
        Enum.reduce(tokens, state, fn token, state ->
          cancel_descendants(state, token)
          close_node(state, token)
        end)

      {:noreply, state}
    end
  end

  @impl true
  def terminate(_, state), do: cancel_descendants(state, state.root)

  # Build a candidate without monitors, guardians, model callbacks or handles for
  # historical leaves. ScopeLedger still requires the exact tree and owns import.
  defp structural_candidate(state, owner, token, %{"frame_version" => version} = frame)
       when version in [10, 11] do
    active = for {id, n} <- frame["children"], n["status"] in ~w(running suspended), do: id

    with true <- owner == state.owner and token == state.root,
         {:ok, %{structural: true} = root} <- active_node(state, token),
         true <-
           state.operations == %{} and state.tool_receipts == %{} and
             state.batch_counts == %{} and state.retry_batches == %{} and
             MapSet.size(state.batches) == 0,
         :ok <- ExAgent.Continuation.Frame.validate(frame),
         true <- frame["run_id"] == root.run_id,
         true <-
           Enum.sort(Enum.map(state.nodes, fn {_, n} -> n.run_id end)) ==
             Enum.sort([root.run_id | active]),
         true <-
           Enum.all?(state.nodes, fn {t, n} ->
             n.active and n.requests == 0 and n.tools == 0 and
               (t == token or
                  (not n.structural and
                     n.parent_run_id == frame["children"][n.run_id]["parent_run_id"]))
           end) do
      ids = Enum.sort_by(Map.keys(frame["children"]), &composition_depth(frame, &1))

      # Converting UTC to a monotonic deadline and back can round up by a
      # millisecond. Retain the saved ceiling for each live ancestor so
      # new descendants inherit it, along with any tighter host deadline.
      live =
        Map.new(state.nodes, fn {token, node} ->
          saved = frame["authority"][node.run_id]["deadline_at"]
          {token, %{node | logical_deadline_at: minimum(node.logical_deadline_at, saved)}}
        end)

      nodes =
        Enum.reduce(ids, live, fn id, nodes ->
          child = frame["children"][id]

          if id in active do
            nodes
          else
            true =
              child["status"] == "completed" or
                (version == 11 and child["status"] in ~w(failed cancelled))

            {parent_token, parent} =
              Enum.find(nodes, fn {_, n} ->
                n.run_id == child["parent_run_id"]
              end)

            closed_token = make_ref()

            closed = %{
              parent
              | token: closed_token,
                run_id: id,
                parent_run_id: parent.run_id,
                ancestors: parent.ancestors ++ [closed_token],
                active: false,
                structural: false,
                owner: nil,
                monitor: nil,
                guardian: nil,
                estimator: nil,
                estimator_model_id: nil,
                approve: nil,
                permissions: nil,
                permission_floor: nil,
                permission_floors: [],
                deadline: nil,
                logical_deadline_at: frame["authority"][id]["deadline_at"]
            }

            true = parent_token in parent.ancestors
            Map.put(nodes, closed_token, closed)
          end
        end)

      ExAgent.Continuation.ScopeLedger.restore(%{state | nodes: nodes}, frame["scope"])
    else
      _ -> {:error, :invalid_scope_checkpoint}
    end
  rescue
    _ -> {:error, :invalid_scope_checkpoint}
  end

  defp composition_depth(frame, id) do
    if id == frame["run_id"],
      do: 0,
      else: 1 + composition_depth(frame, frame["children"][id]["parent_run_id"])
  end

  defp composition_candidate(state, owner, token, %{"frame_version" => version} = frame)
       when version in [10, 11],
       do: structural_candidate(state, owner, token, frame)

  defp composition_candidate(_, _, _, _), do: {:error, :invalid_scope_checkpoint}

  defp admit_child_depth(%{depth_left: 0, depth_limit: limit}, _, _),
    do: {:error, {:max_depth_exceeded, limit}}

  defp admit_child_depth(_, true, opts) do
    if Keyword.has_key?(opts, :max_depth), do: Capabilities.reject(:max_depth), else: :ok
  end

  defp admit_child_depth(_, false, _), do: :ok

  defp child_depth(nil, _), do: {:infinity, nil}

  defp child_depth(parent, limit) do
    if limit && (parent.depth_left == :infinity or limit < parent.depth_left),
      do: {limit - 1, limit},
      else: {decrement_depth(parent.depth_left), parent.depth_limit}
  end

  defp decrement_depth(:infinity), do: :infinity
  defp decrement_depth(depth), do: depth - 1

  defp node(owner, run_id, model_id, opts, parent) do
    token = make_ref()
    inherited = if parent, do: parent.estimator, else: nil
    estimator = Keyword.get(opts, :estimate_cost, inherited)

    estimator_model_id =
      if parent && not Keyword.has_key?(opts, :estimate_cost),
        do: parent.estimator_model_id,
        else: model_id

    deadline = minimum(Keyword.get(opts, :deadline), if(parent, do: parent.deadline))
    {depth_left, depth_limit} = child_depth(parent, opts[:max_depth])

    %{
      token: token,
      run_id: run_id,
      settled: %Totals{},
      open: MapSet.new(),
      rejected: false,
      fixture:
        if(parent,
          do:
            Fixture.child_scope(
              parent.fixture,
              opts[:fixture_child_view],
              run_id,
              opts[:fixture_step_path]
            ),
          else: Fixture.in_scope(opts[:fixture], run_id, opts[:fixture_step_path])
        ),
      rate_limiter: (parent && parent.rate_limiter) || opts[:rate_limiter],
      spend_budget: (parent && parent.spend_budget) || opts[:spend_budget],
      parent_run_id: if(parent, do: parent.run_id),
      root_run_id: if(parent, do: parent.root_run_id, else: run_id),
      owner: owner,
      monitor: Process.monitor(owner),
      guardian: nil,
      active: true,
      structural: false,
      ancestors: if(parent, do: parent.ancestors, else: []) ++ [token],
      depth_left: depth_left,
      depth_limit: depth_limit,
      limits: Keyword.get(opts, :usage_limits) || %UsageLimits{},
      estimator: estimator,
      estimator_model_id: estimator_model_id,
      permissions: Keyword.get(opts, :permissions),
      permission_floor: Keyword.get(opts, :permission_floor),
      permission_floors: Keyword.get(opts, :permission_floors, []),
      approve: Keyword.get(opts, :approve),
      deadline: deadline,
      logical_deadline_at: logical_deadline(opts, parent),
      max_concurrent: Keyword.get(opts, :max_concurrent_requests),
      requests: 0,
      tools: 0
    }
  end

  defp handle(state, token) do
    node = state.nodes[token]

    %__MODULE__{
      pid: self(),
      token: token,
      run_id: node.run_id,
      root_run_id: node.root_run_id,
      parent_run_id: node.parent_run_id,
      deadline: node.deadline,
      fixture: node.fixture,
      admission:
        if(node.rate_limiter || node.spend_budget, do: {node.rate_limiter, node.spend_budget})
    }
  end

  defp active_node(state, token) do
    case Map.get(state.nodes, token) do
      %{active: true} = node ->
        cond do
          Enum.any?(node.ancestors, &(not state.nodes[&1].active)) ->
            {:error, :execution_scope_closed}

          node.deadline != nil and System.monotonic_time(:millisecond) >= node.deadline ->
            {:error, :deadline_exceeded}

          true ->
            with :ok <- Lease.check(state.continuation_lease), do: {:ok, node}
        end

      _ ->
        {:error, :execution_scope_closed}
    end
  end

  defp admission_check(state, token) do
    with {:ok, node} <- effect_node(state, token) do
      check_ancestors(state, node, fn ancestor ->
        {usage, _} = totals(state, ancestor)

        with :ok <- Retention.usage_error(usage) do
          check_limits(ancestor, fn limits ->
            with :ok <-
                   if(ancestor.requests == 0,
                     do: :ok,
                     else: UsageLimits.check_accounting(limits, usage)
                   ) do
              UsageLimits.check_ledger_request(limits, usage, ancestor.requests)
            end
          end)
        end
      end)
    end
  end

  defp effect_node(state, token) do
    with {:ok, node} <- active_node(state, token),
         :ok <- executable_node(node),
         do: {:ok, node}
  end

  defp executable_node(%{structural: true}), do: {:error, :structural_scope_effect}
  defp executable_node(_), do: :ok

  defp resource_check(state, node, exclude \\ nil) do
    check_ancestors(state, node, fn ancestor ->
      {usage, _} = totals(state, ancestor, exclude)

      with :ok <- Retention.usage_error(usage) do
        check_limits(ancestor, fn limits ->
          with :ok <- UsageLimits.check_accounting(limits, usage) do
            UsageLimits.check_ledger_request(%{limits | request_limit: nil}, usage, 0)
          end
        end)
      end
    end)
  end

  defp limit_policies(node), do: [node.limits | node[:handoff_limits] || []]
  defp bounded_requests?(node), do: Enum.any?(limit_policies(node), &(&1.request_limit != nil))

  defp check_limits(node, check) do
    Enum.reduce_while(limit_policies(node), :ok, fn limits, :ok ->
      case check.(limits) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp check_ancestors(state, node, fun) do
    Enum.reduce_while(node.ancestors, :ok, fn token, :ok ->
      case fun.(state.nodes[token]) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp concurrency_check(state, token) do
    node = state.nodes[token]

    check_ancestors(state, node, fn ancestor ->
      if ancestor.max_concurrent &&
           Enum.count(ancestor.open, &state.operations[&1].active) >= ancestor.max_concurrent,
         do: {:error, {:concurrency_limit_exceeded, ancestor.max_concurrent}},
         else: :ok
    end)
  end

  defp put_operation(state, id, operation) do
    %{state | operations: Map.put(state.operations, id, operation), revision: make_ref()}
  end

  defp settle_operation(state, id, operation) do
    state |> put_operation(id, operation) |> index_settled(id, operation)
  end

  defp index_settled(state, id, operation) do
    Enum.reduce(operation.ancestors, state, fn ancestor, acc ->
      update_in(acc.nodes[ancestor], fn node ->
        sum = Totals.add(node.settled, priced_usage(operation, ancestor), operation.complete)
        %{node | settled: sum, open: MapSet.delete(node.open, id)}
      end)
    end)
  end

  defp rebuild_totals(state) do
    nodes =
      Map.new(state.nodes, fn {id, node} ->
        {id, %{node | settled: %Totals{}, open: MapSet.new()}}
      end)

    Enum.reduce(state.operations, %{state | nodes: nodes, revision: make_ref()}, fn
      {id, %{kind: :model, model: _} = op}, acc ->
        Enum.reduce(
          op.ancestors,
          acc,
          &update_in(&2.nodes[&1].open, fn ids -> MapSet.put(ids, id) end)
        )

      {id, op}, acc ->
        index_settled(acc, id, op)
    end)
  end

  defp totals(state, %{token: token} = node, exclude \\ nil) do
    sum =
      Enum.reduce(node.open, node.settled, fn id, acc ->
        if id == exclude do
          acc
        else
          op = Map.fetch!(state.operations, id)
          Totals.add(acc, priced_usage(op, token), op.complete)
        end
      end)

    {usage, complete} =
      case sum do
        :ordered ->
          ordered_fold(state, token, exclude, :usage)

        %Totals{units: :ordered, count: n} when n > 1 ->
          cents = ordered_fold(state, token, exclude, :cost)
          cost = sum.usage.accounting["cost"]

          corrected = %{
            cost
            | "subtotal_cents" => cents,
              "cents" => if(cost["availability"] == "available", do: cents)
          }

          usage = sum.usage
          {put_in(usage.accounting["cost"], corrected), sum.complete}

        %Totals{} ->
          {sum.usage || @empty_usage, sum.complete}
      end

    if usage === @empty_usage do
      {usage, complete}
    else
      {usage, _} = Retention.usage(usage)
      {usage, complete}
    end
  end

  # Keep one value per scope process, with no references to operations or
  # models. A reserved request uses the same physical deletion as the old
  # fold, including the HAMT to small-map boundary at 32 remaining keys.
  defp ordered_fold(state, token, exclude, field) do
    key = {state.revision, token, exclude, field}

    case Process.get({__MODULE__, :ordered_totals}) do
      {^key, value} ->
        value

      _ ->
        ops = if exclude, do: Map.delete(state.operations, exclude), else: state.operations
        value = fold_operations(ops, token, field)

        Process.put({__MODULE__, :ordered_totals}, {key, value})
        value
    end
  end

  defp fold_operations(ops, token, :usage) do
    own = for {_, op} <- ops, token in op.ancestors, do: op
    {Usage.sum(Enum.map(own, &priced_usage(&1, token))), Enum.all?(own, & &1.complete)}
  end

  defp fold_operations(ops, token, :cost) do
    Enum.reduce(ops, :first, fn {_, op}, acc ->
      if token in op.ancestors do
        value = (priced_usage(op, token) |> Usage.qualify()).accounting["cost"]["subtotal_cents"]

        cond do
          acc == :first -> value
          is_nil(acc) and is_nil(value) -> nil
          true -> UsageLimits.Money.add_cents(acc || 0, value || 0)
        end
      else
        acc
      end
    end)
  end

  defp estimate(descriptors, model, usage, report) do
    # A token-free update can carry a new upstream price. Numeric placeholders
    # marked unavailable are not new measurements. Repricing only the carried
    # counts could erase a previously observed subtotal.
    reported = Usage.known_measurements(report)

    price_tokens? =
      (Map.has_key?(reported, :input_tokens) or Map.has_key?(reported, :output_tokens)) and
        Usage.priceable?(usage)

    {costs, error} =
      Enum.reduce(descriptors, {%{}, nil}, fn descriptor, {costs, error} ->
        estimate =
          cond do
            descriptor.estimator == nil ->
              case usage.accounting["cost"] do
                %{"availability" => coverage, "subtotal_cents" => cents}
                when coverage in ["available", "partial"] and is_number(cents) ->
                  {:ok, cents}

                %{"availability" => "partial"} ->
                  :unpriced_partial

                _ ->
                  :unknown
              end

            not price_tokens? ->
              :unknown

            is_function(descriptor.estimator, 1) and descriptor.model_id != identity(model) ->
              :unknown

            true ->
              CostGuard.estimate(descriptor.estimator, model, usage)
          end

        source = cost_source(descriptor.estimator, usage)

        {qualified, current_error} =
          case estimate do
            {:ok, quote} ->
              usage
              |> with_quote(quote, source, cost_evidence?(descriptor, usage))
              |> Retention.usage()

            :unknown ->
              {Usage.with_cost(usage, nil, source), nil}

            :unpriced_partial ->
              {usage, nil}

            {:error, reason} ->
              {Usage.with_cost(usage, nil, source),
               if(Enum.any?(limit_policies(descriptor), &(&1.accounting == :strict)), do: reason)}
          end

        current_error =
          current_error ||
            case check_limits(descriptor, &UsageLimits.check_accounting(&1, qualified)) do
              :ok -> nil
              {:error, reason} -> reason
            end

        cost = qualified.accounting["cost"]
        subtotal = cost["subtotal_cents"]
        quote = if cost["availability"] == "partial", do: {:partial, subtotal}, else: subtotal
        {Map.put(costs, descriptor.token, quote), error || current_error}
      end)

    cond do
      error == nil -> {:ok, costs}
      true -> {:error, error, costs}
    end
  end

  defp accounting_preflight(descriptors, model) do
    Enum.reduce_while(descriptors, :ok, fn descriptor, :ok ->
      case check_limits(descriptor, &accounting_preflight(&1, descriptor, model)) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp accounting_preflight(limits, descriptor, model) do
    cond do
      not UsageLimits.metric_limits?(limits) ->
        :ok

      limits.accounting == :estimated and not descriptor.bounded ->
        {:error, :estimated_accounting_requires_request_limit}

      limits.accounting == :strict and
          Model.profile(model).accounting_quality in [:normalized, :estimated] ->
        only =
          if Model.profile(model).accounting_quality == :estimated,
            do: :estimated_only,
            else: :normalized_only

        {:error, {:accounting_unavailable, hd(UsageLimits.dimensions(limits)), only}}

      limits.accounting == :strict and limits.max_budget_cents != nil and
          descriptor.estimator == nil ->
        {:error, :cost_estimator_required}

      limits.accounting == :strict and limits.max_budget_cents != nil and
        is_function(descriptor.estimator, 1) and descriptor.model_id != identity(model) ->
        {:error, :cost_estimator_required}

      true ->
        :ok
    end
  end

  defp priced_usage(%{restored_usage: usage}, _token), do: usage

  # External effects bring their own qualified usage. The chat model's
  # estimator and the reserved-request quotes do not price this operation.
  defp priced_usage(%{kind: :external, usage: usage}, _token), do: Usage.qualify(usage)

  defp priced_usage(%{priced_usages: usages}, token), do: Map.fetch!(usages, token)

  defp priced_usage(operation, token) do
    descriptor = Enum.find(Map.get(operation, :descriptors, []), &(&1.token == token))
    source = cost_source(descriptor && descriptor.estimator, operation.usage)

    usage =
      if Map.get(operation, :finalized, true),
        do: operation.usage,
        else: Usage.partial(operation.usage)

    cost_complete? =
      Map.get(operation, :finalized, true) and
        Map.get(operation, :terminal_usage, operation.usage) != nil and
        cost_evidence?(descriptor, operation.usage)

    usage
    |> with_quote(Map.get(operation.costs, token), source, cost_complete?)
    |> Retention.usage()
    |> elem(0)
  end

  # Built-in inference tools can report their usage on the return as well as
  # through a scoped model request. Sum the scoped admission only once.
  defp accounted_tool_request?(state, node, {request, call}) do
    with ref when is_binary(ref) <- Identity.call_ref(node.run_id, request, call) do
      match?(%{kind: :model}, state.operations[tool_request_id(ref)])
    else
      _ -> false
    end
  end

  defp accounted_tool_request?(_, _, _), do: false

  defp operation_key(id) when is_binary(id), do: ["model", id]
  defp operation_key({:tool_usage, _, {request, call}}), do: ["tool", request, call]

  defp operation_key({:tool_usage, _, {request, call, attempt}}),
    do: ["tool", request, call, attempt]

  defp accounting_check(descriptors, usage, costs, complete?) do
    Enum.reduce_while(descriptors, :ok, fn descriptor, :ok ->
      qualified =
        with_quote(
          usage,
          Map.get(costs, descriptor.token),
          cost_source(descriptor.estimator, usage),
          complete? and cost_evidence?(descriptor, usage)
        )

      case check_limits(descriptor, &UsageLimits.check_accounting(&1, qualified)) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  # A sparse cumulative report cannot erase a previously priced subtotal. A
  # fresh explicit estimate (including zero/unknown/error) still takes precedence.
  defp preserve_cost_subtotals(descriptors, usage, costs, previous) do
    Enum.reduce(descriptors, costs, fn descriptor, acc ->
      if is_nil(acc[descriptor.token]) and not cost_evidence?(descriptor, usage),
        do: Map.put(acc, descriptor.token, previous[descriptor.token]),
        else: acc
    end)
  end

  defp cost_evidence?(%{estimator: estimator}, usage) when is_function(estimator),
    do: Usage.complete?(usage)

  defp cost_evidence?(_, usage), do: is_number(Usage.estimated_cost(usage))

  defp with_quote(usage, {:partial, nil}, source, _complete?),
    do: Usage.with_unpriced_cost(usage, source)

  defp with_quote(usage, {:partial, subtotal}, source, _complete?),
    do: Usage.with_cost(usage, subtotal, source, false)

  defp with_quote(usage, cents, source, complete?),
    do: Usage.with_cost(usage, cents, source, complete?)

  defp cost_source(nil, usage), do: Usage.qualify(usage).accounting["cost"]["source"]
  defp cost_source(_, _), do: "estimator"

  defp close_request(state, id, operation) do
    usage = if operation.finalized, do: operation.usage, else: Usage.partial(operation.usage)
    operation = %{operation | active: false, finalized: true, usage: usage}
    prices = Map.new(operation.ancestors, &{&1, priced_usage(operation, &1)})

    # The terminal receipt and each ancestor's quote survive the live cursor.
    closed =
      operation |> Map.drop([:model, :descriptors, :costs]) |> Map.put(:priced_usages, prices)

    settle_operation(state, id, closed)
  end

  defp close_node(state, token) do
    case Map.get(state.nodes, token) do
      %{active: true} = node ->
        Process.demonitor(node.monitor, [:flush])
        if table = node[:working_table], do: :ets.delete(table)
        if node.guardian, do: send(node.guardian, :finished)

        closed = %{
          node
          | active: false,
            estimator: nil,
            estimator_model_id: nil,
            approve: nil,
            permissions: nil,
            permission_floor: nil,
            permission_floors: [],
            fixture: nil,
            rate_limiter: nil,
            spend_budget: nil,
            owner: nil,
            monitor: nil,
            guardian: nil
        }

        state = put_in(state.nodes[token], Map.drop(closed, [:working_table, :handoff_limits]))

        Enum.reduce(node.open, state, fn id, state ->
          operation = Map.fetch!(state.operations, id)
          if operation.token == token, do: close_request(state, id, operation), else: state
        end)

      _ ->
        state
    end
  end

  defp cancel_descendants(state, token, except \\ nil) do
    Enum.each(state.nodes, fn {_, node} ->
      if node.active and node.token != except and token in node.ancestors and
           node.owner != state.owner,
         do: Process.exit(node.owner, :kill)
    end)
  end

  defp watch(_scope, owner, root_owner) when owner == root_owner, do: nil

  defp watch(scope, owner, _) do
    spawn(fn ->
      scope_monitor = Process.monitor(scope)
      owner_monitor = Process.monitor(owner)

      receive do
        :finished -> :ok
        {:DOWN, ^scope_monitor, :process, ^scope, _} -> Process.exit(owner, :kill)
        {:DOWN, ^owner_monitor, :process, ^owner, _} -> :ok
      end
    end)
  end

  @doc false
  def validate_options(opts) do
    max_depth = Keyword.get(opts, :max_depth, 1)

    with :ok <- UsageLimits.validate(Keyword.get(opts, :usage_limits)),
         true <- is_integer(max_depth) and max_depth > 0,
         true <- is_nil(opts[:deadline]) or is_integer(opts[:deadline]),
         true <- valid_policy?(opts[:permissions]),
         true <- valid_policy?(opts[:permission_floor]),
         true <- valid_policy_list?(Keyword.get(opts, :permission_floors, [])),
         true <-
           is_nil(opts[:max_concurrent_requests]) or
             (is_integer(opts[:max_concurrent_requests]) and opts[:max_concurrent_requests] > 0),
         true <-
           is_nil(opts[:estimate_cost]) or is_function(opts[:estimate_cost], 1) or
             is_function(opts[:estimate_cost], 2) do
      :ok
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_execution_scope_options}
    end
  end

  defp valid_policy?(value), do: is_nil(value) or is_struct(value, Permissions)

  defp valid_policy_list?([]), do: true
  defp valid_policy_list?([policy | rest]), do: valid_policy?(policy) and valid_policy_list?(rest)
  defp valid_policy_list?(_), do: false

  defp identity(model), do: {Model.system(model), Model.model_name(model)}

  defp admitted_identity(model) do
    case Model.validate_for_run(model) do
      :ok ->
        # A continuation writer can open a child scope on behalf of its caller.
        try do
          {:ok, identity(model)}
        catch
          _, _ ->
            {:error, {:model_request_failed, ExAgent.RequestError.wrap(:invalid_model_identity)}}
        end

      {:error, reason} ->
        {:error, {:model_request_failed, reason}}
    end
  end

  defp logical_deadline(opts, parent) do
    # Only a leaf distinguishes its host logical deadline from the Writer's
    # attempt/lease deadline. A root must capture the deadline actually applied.
    deadline =
      if parent, do: Keyword.get(opts, :logical_deadline, opts[:deadline]), else: opts[:deadline]

    utc =
      if deadline,
        do:
          max(
            0,
            System.system_time(:millisecond) + deadline - System.monotonic_time(:millisecond)
          )

    minimum(utc, if(parent, do: parent.logical_deadline_at))
  end

  defp validate_usage(nil), do: :ok

  defp validate_usage(%Usage{} = usage), do: Usage.validate(usage)

  defp validate_usage(_), do: {:error, :invalid_model_usage}

  defp complete_usage?(%Usage{input_tokens: input, output_tokens: output}),
    do: is_integer(input) and is_integer(output)

  defp complete_usage?(_), do: false

  defp minimum(nil, value), do: value
  defp minimum(value, nil), do: value
  defp minimum(a, b), do: min(a, b)
end
