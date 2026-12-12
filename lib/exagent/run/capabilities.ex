defmodule ExAgent.Run.Capabilities do
  @moduledoc false
  # Capability v2 runtime: the definition-time package (inventory, settings,
  # 2.x guard) and the phase chains. `before_*` hooks run in list order,
  # `after_*` and `on_*_error` in reverse order. Every failure becomes
  # {:capability_failed, module, hook, reason}; the policy outside the chain
  # (identity, schema, authority, limits, retention) stays with the caller.

  alias ExAgent.{Message, ModelRequest, ModelSettings, Options, Tool}
  alias ExAgent.Message.{Part, Response, Usage}
  alias ExAgent.Models.ReqLLM.StrictSchema
  alias ExAgent.Run.StrictTools
  require Logger
  @observer_timeout 250

  def after_run(capabilities, {_status, terminal} = result) do
    for cap <- Enum.reverse(capabilities) do
      mod = impl(cap)

      if function_exported?(mod, :after_run, 2) do
        observe(mod, cap, terminal)
      end
    end

    result
  end

  defp observe(mod, cap, terminal) do
    callers = [self() | Process.get(:"$callers", [])]

    {pid, ref} =
      spawn_monitor(fn ->
        # Bound the observer's lifetime even if its terminal owner disappears.
        {:ok, timer} = :timer.kill_after(@observer_timeout)
        Process.put(:"$callers", callers)

        try do
          mod.after_run(cap, terminal)
        catch
          kind, _ -> exit({:observer_failed, kind})
        after
          :timer.cancel(timer)
        end
      end)

    receive do
      {:DOWN, ^ref, :process, ^pid, :normal} ->
        :ok

      {:DOWN, ^ref, :process, ^pid, {:observer_failed, kind}}
      when kind in [:error, :throw, :exit] ->
        observer_warning(mod, kind)

      {:DOWN, ^ref, :process, ^pid, _} ->
        observer_warning(mod, :terminated)
    after
      @observer_timeout ->
        Process.exit(pid, :kill)
        Process.demonitor(ref, [:flush])
        observer_warning(mod, :timeout)
    end
  end

  defp observer_warning(mod, kind),
    do: Logger.warning("ExAgent after_run observer #{inspect(mod)} failed (#{kind})")

  @definition "ExAgent.new"
  @content_statuses [:succeeded, :tool_error, :validation_error]
  @call_identity [:tool_call_id, :tool_name, :kind, :metadata]

  # -------------------------------------------------------------------------
  # Definition
  # -------------------------------------------------------------------------

  @doc false
  # The agent's own tools followed by each capability's tools/1, in order. An
  # identical tool (ignoring a prepared validator, derived from its schema) is
  # kept once; another struct with the same name raises.
  def inventory!(own, caps) when is_list(own) and is_list(caps) do
    (own ++ Enum.flat_map(caps, &capability_tools!/1))
    |> Enum.reduce({[], %{}}, fn
      %Tool{name: name} = tool, {acc, seen} ->
        case seen do
          %{^name => kept} ->
            unless Tool.same_tool?(kept, tool), do: duplicate!(name)
            {acc, seen}

          _ ->
            {[tool | acc], Map.put(seen, name, tool)}
        end

      other, {acc, seen} ->
        {[other | acc], seen}
    end)
    |> elem(0)
    |> Enum.reverse()
  end

  def inventory!(own, _caps), do: own

  @doc false
  # Run boundary: a map update can bypass new/1, so the inventory must still
  # hold every capability tool. Duplicate names there stay the run's
  # {:duplicate_tool_name, name} error, as for rehydrated tools.
  def check_inventory!(tools, caps) do
    by_name = Map.new(tools, &{&1.name, &1})

    for cap <- caps, tool <- capability_tools!(cap) do
      unless Map.has_key?(by_name, tool.name) and Tool.same_tool?(by_name[tool.name], tool) do
        Options.invalid!(
          @definition,
          :capabilities,
          "capability tools resolved in the agent inventory; build the agent with ExAgent.new/1"
        )
      end
    end

    :ok
  end

  @spec duplicate!(term()) :: no_return()
  defp duplicate!(name),
    do:
      Options.invalid!(
        @definition,
        :tools,
        "unique tool names across :tools and capability tools/1; duplicate #{inspect(name)}, use ExAgent.Toolset.prefix/2"
      )

  defp capability_tools!(cap) do
    case definition_call(cap, :tools, [cap]) do
      :skip ->
        []

      {:ok, tools} when is_list(tools) ->
        if proper_list?(tools) and
             Enum.all?(tools, &(complete_tool?(&1) and &1.kind == :function)),
           do: tools,
           else: invalid_package!(:tools)

      _ ->
        invalid_package!(:tools)
    end
  end

  @doc false
  # Capability settings in list order, lowest precedence first.
  def settings!(caps) when is_list(caps) do
    Enum.reduce(caps, %ModelSettings{}, fn cap, acc ->
      case definition_call(cap, :settings, [cap]) do
        :skip ->
          acc

        {:ok, settings} when is_list(settings) ->
          ModelSettings.merge(acc, ModelSettings.new(settings))

        _ ->
          invalid_package!(:settings)
      end
    end)
  end

  def settings!(_caps), do: %ModelSettings{}

  @doc false
  # A 2.x hook would never run under the v2 names; refuse it loudly.
  def check_legacy!(caps) do
    for cap <- caps,
        mod = impl(cap),
        Code.ensure_loaded?(mod),
        {name, arity} <- ExAgent.Capability.legacy_hooks(),
        function_exported?(mod, name, arity) do
      Options.invalid!(
        @definition,
        :capabilities,
        "capabilities without 2.x hooks (#{name}/#{arity}); see ExAgent.Capability"
      )
    end

    :ok
  end

  @spec invalid_package!(atom()) :: no_return()
  defp invalid_package!(callback),
    do:
      Options.invalid!(
        @definition,
        :capabilities,
        "capabilities whose #{callback}/1 returns a valid #{callback} list"
      )

  defp definition_call(cap, fun, args) do
    mod = impl(cap)
    Code.ensure_loaded(mod)

    if function_exported?(mod, fun, length(args)),
      do: {:ok, apply(mod, fun, args)},
      else: :skip
  end

  @doc false
  def guardrails!(caps) do
    Enum.flat_map(caps, fn cap ->
      case definition_call(cap, :guardrails, [cap]) do
        :skip ->
          []

        {:ok, rules} when is_list(rules) ->
          if not List.improper?(rules) and Enum.all?(rules, &valid_guardrail?/1),
            do: rules,
            else: invalid_package!(:guardrails)

        _ ->
          invalid_package!(:guardrails)
      end
    end)
  end

  defp valid_guardrail?(%ExAgent.Classifier.Guard{} = rule),
    do: ExAgent.Classifier.Guard.valid?(rule)

  defp valid_guardrail?(rule), do: ExAgent.Guardrail.valid?(rule)

  @doc false
  # The tool callback retains its host argument representation. Policy observes
  # the same JSON object that was checked by the schema validator.
  def check_tool_input(%{guardrails: []}, _call), do: :ok

  def check_tool_input(state, call) do
    with {:ok, args} <- ExAgent.Tool.JSON.normalize(call.args) do
      check_guardrails(state, :tool_input, %{call | args: args})
    end
  end

  @doc false
  def check_guardrails(state, stage, value, notify? \\ true) do
    Enum.reduce_while(state.guardrails, :ok, fn
      %{stage: ^stage, name: name} = rule, :ok ->
        case check_guardrail(rule, value, state.execution_scope) do
          {:ok, :ok} when is_nil(state.execution_scope) ->
            {:cont, :ok}

          {:ok, :ok} ->
            case ExAgent.ExecutionScope.check(state.execution_scope) do
              :ok -> {:cont, :ok}
              error -> {:halt, error}
            end

          {:ok, {:tripwire, info}} when is_binary(info) or is_nil(info) ->
            if is_nil(info) or ExAgent.Guardrail.identifier?(info) do
              if notify?, do: report_tripwire(state, name, stage)
              {:halt, {:error, {:guardrail_tripped, name, stage, info}}}
            else
              {:halt, failed(ExAgent.Guardrail, stage, :invalid_return)}
            end

          other ->
            {:halt, failed(ExAgent.Guardrail, stage, failure(other))}
        end

      _, :ok ->
        {:cont, :ok}
    end)
  end

  @doc false
  def report_tripwire(state, name, stage) do
    data = %{name: name, stage: stage}

    if state.tool_guardrail_stop, do: :atomics.put(state.tool_guardrail_stop, 1, 1)

    ExAgent.Telemetry.execute(
      [:guardrail, :tripped],
      %{count: 1},
      Map.merge(data, Map.take(state, [:run_id, :root_run_id, :attempt_id]))
    )

    ExAgent.Run.emit(state, :guardrail_tripped, data)
  end

  defp check_guardrail(%ExAgent.Classifier.Guard{} = rule, value, scope),
    do: call(&ExAgent.Classifier.Guard.check(rule, &1, scope), value)

  defp check_guardrail(%ExAgent.Guardrail{check: check}, value, _scope), do: call(check, value)

  # -------------------------------------------------------------------------
  # Run attempt
  # -------------------------------------------------------------------------

  @doc false
  def memory_preload(caps, ctx) do
    Enum.reduce_while(caps, {:ok, []}, fn
      %ExAgent.Memory.Capability{preload: {:data, _}} = cap, {:ok, acc} ->
        case invoke(cap, :preload, [cap, ctx]) do
          {:ok, nil} -> {:cont, {:ok, acc}}
          {:ok, text} -> {:cont, {:ok, [%Part.User{content: text} | acc]}}
          {:raised, reason} -> {:halt, failed(cap, :preload, reason)}
        end

      _, acc ->
        {:cont, acc}
    end)
    |> case do
      {:ok, parts} -> {:ok, Enum.reverse(parts)}
      error -> error
    end
  end

  @doc false
  # instructions/2 of every capability, once per attempt, as System parts.
  def instructions(caps, ctx) do
    Enum.reduce_while(caps, {:ok, []}, fn cap, {:ok, acc} ->
      case invoke(cap, :instructions, [cap, ctx]) do
        :skip ->
          {:cont, {:ok, acc}}

        {:ok, value} ->
          case system_parts(value) do
            {:ok, parts} -> {:cont, {:ok, acc ++ parts}}
            :error -> {:halt, failed(cap, :instructions, :invalid_return)}
          end

        {:raised, reason} ->
          {:halt, failed(cap, :instructions, reason)}
      end
    end)
  end

  @doc false
  # The agent's own instruction functions, in list order. A failure has the
  # shape of a capability's, attributed to ExAgent.
  def agent_instructions(instructions, ctx) do
    instructions
    |> Enum.filter(&is_function(&1, 1))
    |> Enum.reduce_while({:ok, []}, fn fun, {:ok, acc} ->
      case call(fun, ctx) do
        {:ok, value} ->
          case system_parts(value) do
            {:ok, parts} -> {:cont, {:ok, acc ++ parts}}
            :error -> {:halt, failed(ExAgent, :instructions, :invalid_return)}
          end

        {:raised, reason} ->
          {:halt, failed(ExAgent, :instructions, reason)}
      end
    end)
  end

  defp call(fun, ctx) do
    {:ok, fun.(ctx)}
  rescue
    error -> {:raised, error}
  catch
    :throw, :exagent_stream_cancelled -> throw(:exagent_stream_cancelled)
    kind, reason -> {:raised, {kind, reason}}
  end

  defp system_parts(nil), do: {:ok, []}
  defp system_parts(text) when is_binary(text), do: system_parts([text])

  defp system_parts(list) when is_list(list) do
    if not List.improper?(list) and Enum.all?(list, &(is_binary(&1) and String.valid?(&1))),
      do: {:ok, for(text <- list, text != "", do: %Part.System{content: text})},
      else: :error
  end

  defp system_parts(_value), do: :error

  @doc false
  # The projection a request starts from: the history with the capability
  # instructions after the leading System parts of its first request.
  defdelegate project(history, parts), to: ExAgent.ModelRequest

  # -------------------------------------------------------------------------
  # Model request
  # -------------------------------------------------------------------------

  @doc false
  def before_model_request(caps, %ModelRequest{} = request, ctx, strict_tools?) do
    inventory = Map.new(request.inventory, &{&1.name, &1})

    Enum.reduce_while(caps, {:ok, request, false}, fn cap, {:ok, current, compacted?} ->
      case invoke(cap, :before_model_request, [cap, current, ctx]) do
        :skip ->
          {:cont, {:ok, current, compacted?}}

        {:ok, {:ok, %ModelRequest{} = next}} ->
          # Only the writable fields carry over to the next hook.
          case check_request(next, current, inventory, strict_tools?) do
            :ok ->
              request = Map.merge(current, Map.take(next, ModelRequest.writable()))
              # Selection can change names and order, never the derived
              # validators or managed provenance of the declared tools.
              selected = Enum.map(next.tools, &Map.fetch!(inventory, &1.name))
              compacted? = compacted_projection?(cap, current.messages, next.messages, compacted?)
              {:cont, {:ok, %{request | tools: selected}, compacted?}}

            {:error, {:unsupported, {:strict_tools, _, _}}} = error ->
              {:halt, error}

            {:error, reason} ->
              {:halt, failed(cap, :before_model_request, reason)}
          end

        # The capability answers instead of the model; later hooks do not run.
        # No request is made, so the usage is an explicit zero.
        {:ok, {:skip, response}} ->
          case supplied_response(response, Usage.sum([])) do
            {:ok, response} -> {:halt, {:skip, response, current}}
            {:error, reason} -> {:halt, failed(cap, :before_model_request, reason)}
          end

        other ->
          {:halt, failed(cap, :before_model_request, failure(other))}
      end
    end)
  end

  # An append (for example a Plan reminder) retains the compacted view. A
  # general rewrite can replace it, so omit the signal unless it is provable.
  defp compacted_projection?(%ExAgent.Compaction.Capability{}, before, after_messages, _)
       when before !== after_messages,
       do: true

  defp compacted_projection?(_, before, after_messages, true),
    do: List.starts_with?(after_messages, before)

  defp compacted_projection?(_, _, _, false), do: false

  # A response a capability supplies (skip or recover) is validated as a
  # model's final answer of text only: no admitted request could own a tool
  # batch, and thinking without the provider's continuation is foreign history
  # that the next provider request rejects. No provider continuation the
  # capability cannot vouch for. The usage is the runtime's, never the
  # capability's.
  defp supplied_response(%Response{parts: parts} = response, usage) do
    cond do
      not same_fields?(response, %Response{parts: []}) ->
        {:error, :invalid_return}

      not Message.model_parts?(parts, true) ->
        {:error, {:invalid_field, :parts}}

      response.finish_reason != :stop ->
        {:error, {:invalid_field, :finish_reason}}

      not (is_nil(response.model_name) or
               (is_binary(response.model_name) and String.valid?(response.model_name))) ->
        {:error, {:invalid_field, :model_name}}

      not is_nil(response.continuation) ->
        {:error, {:invalid_field, :continuation}}

      not is_nil(response.payload_omitted) ->
        {:error, {:invalid_field, :payload_omitted}}

      not Response.valid_citations?(response) ->
        {:error, {:invalid_field, :citations}}

      not (is_nil(response.timestamp) or ExAgent.Timestamp.valid?(response.timestamp)) ->
        {:error, {:invalid_field, :timestamp}}

      true ->
        {:ok,
         %{
           response
           | usage: usage,
             timestamp: response.timestamp || DateTime.utc_now()
         }}
    end
  end

  defp supplied_response(_response, _usage), do: {:error, :invalid_return}

  defp check_request(next, current, inventory, strict_tools?) do
    with :ok <- read_only(next, current, ModelRequest.read_only()) do
      cond do
        next.messages !== current.messages and not Message.valid_projection?(next.messages) ->
          {:error, {:invalid_field, :messages}}

        not proper_list?(next.tools) ->
          {:error, {:invalid_field, :tools}}

        error = invalid_tool(next.tools, inventory, strict_tools?) ->
          error

        not settings?(next.settings) ->
          {:error, {:invalid_field, :settings}}

        not is_struct(next.model) ->
          {:error, {:invalid_field, :model}}

        true ->
          :ok
      end
    end
  end

  defp rejected_tool(%Tool{} = tool, true) do
    case StrictSchema.function_tools([tool]) do
      {:error, {name, path, _reason}} -> StrictTools.unsupported(name, path)
      {:ok, _} -> {:error, {:unknown_tool, tool.name}}
    end
  end

  defp rejected_tool(%Tool{name: name}, _), do: {:error, {:unknown_tool, name}}

  defp proper_list?(items), do: is_list(items) and not List.improper?(items)

  defp complete_tool?(%Tool{} = tool), do: same_fields?(tool, %Tool{})
  defp complete_tool?(_), do: false

  # Return the error itself. An offending entry can be nil or false.
  defp invalid_tool(tools, inventory, strict_tools?) do
    Enum.find_value(tools, fn tool ->
      cond do
        not complete_tool?(tool) -> {:error, {:invalid_field, :tools}}
        inventory_tool?(tool, inventory) -> nil
        true -> rejected_tool(tool, strict_tools?)
      end
    end)
  end

  # The equality of the inventory in new/1: the struct a capability returned
  # from tools/1 is the prepared inventory tool.
  defp inventory_tool?(%Tool{name: name} = tool, inventory) when is_map_key(inventory, name),
    do: Tool.same_tool?(Map.fetch!(inventory, name), tool)

  defp inventory_tool?(_tool, _inventory), do: false

  # Settings a run could have been given: what ModelSettings.new/1 builds.
  defp settings?(%ModelSettings{} = settings) do
    ModelSettings.new(Map.from_struct(settings)) == settings
  rescue
    ArgumentError -> false
  end

  defp settings?(_settings), do: false

  @doc false
  # A supplied answer stays text only through these hooks too.
  def after_model_request(caps, %Response{} = response, request, ctx, supplied? \\ false) do
    caps
    |> Enum.reverse()
    |> Enum.reduce_while({:ok, response}, fn cap, {:ok, current} ->
      case invoke(cap, :after_model_request, [cap, current, request, ctx]) do
        :skip ->
          {:cont, {:ok, current}}

        {:ok, {:ok, %Response{parts: parts} = next}} ->
          fields = Map.keys(Map.from_struct(current)) -- [:parts]

          with :ok <- read_only(next, current, fields),
               true <- Message.model_parts?(parts, supplied?) do
            {:cont, {:ok, Response.replace_parts(current, parts)}}
          else
            false when not is_nil(ctx.continuation) and not supplied? ->
              {:halt, {:error, {:invalid_checkpoint_response, next}}}

            false ->
              {:halt, failed(cap, :after_model_request, {:invalid_field, :parts})}

            {:error, reason} ->
              {:halt, failed(cap, :after_model_request, reason)}
          end

        other ->
          {:halt, failed(cap, :after_model_request, failure(other))}
      end
    end)
  end

  @doc false
  # Observers of an operational model failure; a different reason is a hook
  # failure, never a replacement of the runtime's vocabulary.
  # A hook may instead answer for the failed request with {:recover, response};
  # the remaining hooks do not run.
  def on_model_request_error(caps, reason, request, ctx) do
    caps
    |> Enum.reverse()
    |> Enum.reduce_while({:error, reason}, fn cap, {:error, current} = acc ->
      case invoke(cap, :on_model_request_error, [cap, current, request, ctx]) do
        :skip ->
          {:cont, acc}

        {:ok, {:error, ^current}} ->
          {:cont, acc}

        # The failed request keeps its recorded usage; the answer has none.
        {:ok, {:recover, response}} ->
          case supplied_response(response, nil) do
            {:ok, response} -> {:halt, {:recover, response}}
            {:error, invalid} -> {:halt, failed(cap, :on_model_request_error, invalid)}
          end

        other ->
          {:halt, failed(cap, :on_model_request_error, failure(other))}
      end
    end)
  end

  # -------------------------------------------------------------------------
  # Tool call
  # -------------------------------------------------------------------------

  @doc false
  def before_tool_call(caps, ctx, %Part.ToolCall{} = call) do
    Enum.reduce_while(caps, {:ok, call}, fn cap, {:ok, current} ->
      case invoke(cap, :before_tool_call, [cap, current, ctx]) do
        :skip ->
          {:cont, {:ok, current}}

        {:ok, {:ok, %Part.ToolCall{} = next}} ->
          case read_only(next, current, @call_identity) do
            :ok -> {:cont, {:ok, %{current | args: next.args}}}
            {:error, reason} -> {:halt, failed(cap, :before_tool_call, reason)}
          end

        # A denial needs no authority and runs nothing; later hooks do not run.
        {:ok, {:skip, {:deny, message}}} ->
          if ExAgent.Continuation.Approval.message?(message),
            do: {:halt, {:deny, message}},
            else: {:halt, failed(cap, :before_tool_call, {:invalid_field, :message})}

        other ->
          {:halt, failed(cap, :before_tool_call, failure(other))}
      end
    end)
  end

  @doc false
  # The confirmed return goes through the hooks; only its content can change,
  # and only for results the model sees verbatim. `validate` checks content.
  def after_tool_call(caps, ctx, call, %Part.ToolReturn{} = part, validate) do
    caps
    |> Enum.reverse()
    |> Enum.reduce_while({:ok, part}, fn cap, {:ok, current} ->
      case invoke(cap, :after_tool_call, [cap, current, call, ctx]) do
        :skip ->
          {:cont, {:ok, current}}

        {:ok, {:ok, %Part.ToolReturn{} = next}} ->
          fields = Map.keys(Map.from_struct(current)) -- [:content]

          with :ok <- read_only(next, current, fields),
               :ok <- content_change(next, current, validate) do
            {:cont, {:ok, %{current | content: next.content}}}
          else
            {:error, reason} -> {:halt, failed(cap, :after_tool_call, reason)}
          end

        other ->
          {:halt, failed(cap, :after_tool_call, failure(other))}
      end
    end)
  end

  defp content_change(next, current, validate) do
    cond do
      next.content === current.content ->
        :ok

      current.status not in @content_statuses ->
        {:error, {:read_only, :content}}

      current.status != :succeeded and is_struct(next.content, ExAgent.Tool.Content) ->
        {:error, {:invalid_field, :content}}

      true ->
        with {:ok, _} <- validate.(next.content), do: :ok
    end
  end

  # -------------------------------------------------------------------------
  # Shared
  # -------------------------------------------------------------------------

  defp read_only(next, current, fields) do
    cond do
      # Hooks only copy back their writable fields into the original struct.
      # Extra top-level keys stay local to the hook, as in 3.2.0.
      not has_fields?(next, current) ->
        {:error, :invalid_return}

      field = Enum.find(fields, &(Map.get(next, &1) !== Map.get(current, &1))) ->
        {:error, {:read_only, field}}

      true ->
        :ok
    end
  end

  defp same_fields?(next, current),
    do: map_size(next) == map_size(current) and has_fields?(next, current)

  defp has_fields?(next, current),
    do: Enum.all?(Map.keys(current), &Map.has_key?(next, &1))

  defp failure({:ok, {:error, reason}}), do: reason
  defp failure({:ok, _invalid}), do: :invalid_return
  defp failure({:raised, reason}), do: reason

  defp failed(cap, hook, reason), do: {:error, {:capability_failed, impl(cap), hook, reason}}

  # Hooks are trusted host code, but a crash must close its stage instead of
  # escaping the run; stream cancellation still unwinds through it.
  defp invoke(cap, fun, args) do
    mod = impl(cap)

    # function_exported?/3 is false for a module not yet loaded in this
    # process (a tool task, for example), so load it first.
    Code.ensure_loaded(mod)

    if function_exported?(mod, fun, length(args)),
      do: {:ok, apply(mod, fun, args)},
      else: :skip
  rescue
    error -> {:raised, error}
  catch
    :throw, :exagent_stream_cancelled -> throw(:exagent_stream_cancelled)
    kind, reason -> {:raised, {kind, reason}}
  end

  @doc false
  def impl(mod) when is_atom(mod), do: mod
  def impl(%{__struct__: mod}), do: mod
end
