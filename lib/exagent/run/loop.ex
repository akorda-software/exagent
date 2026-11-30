defmodule ExAgent.Run.Loop do
  @moduledoc false
  # Step driver: prepares tools and request parameters, advances steps under
  # limits and capability hooks, and dispatches each model response.

  alias ExAgent.{Model, ModelProfile, ModelRequestParameters, Tool}
  alias ExAgent.Continuation.{HandoffJournal, Writer}
  alias ExAgent.Continuation.Capabilities, as: DurableCapabilities
  alias ExAgent.Memory.Capability, as: MemoryCapability
  alias ExAgent.Message.{Part, Request, Response}
  alias ExAgent.Tool.Search.Bridge
  alias ExAgent.ExecutionScope
  alias ExAgent.Retention
  alias ExAgent.Run
  alias ExAgent.Run.{Capabilities, Handoff, ModelRequest, Output, Restore, Result, ToolBatch}
  alias ExAgent.Run.{StrictOutput, StrictTools}
  require Model

  @final_step_instruction "The step limit has been reached and tools can no longer be called. " <>
                            "Give your final answer now with the information you already have."

  def prepare_agent_tools(declared, outputs) do
    Enum.reduce_while(declared, {:ok, %{}}, fn tool, {:ok, tools} ->
      cond do
        Map.has_key?(tools, tool.name) or Enum.any?(outputs, &(&1.name == tool.name)) ->
          {:halt, {:error, {:duplicate_tool_name, tool.name}}}

        true ->
          case Tool.prepare(tool) do
            {:ok, tool} -> {:cont, {:ok, Map.put(tools, tool.name, tool)}}
            {:error, reason} -> {:halt, {:error, reason}}
          end
      end
    end)
  rescue
    error -> {:error, {:execution_failed, error}}
  end

  def check_structural_projection(agent, frame) do
    with :ok <- DurableCapabilities.structured_output_tree(agent, frame),
         :ok <- Tool.CodeMode.check_durable(agent, frame) do
      cond do
        agent.context_overflow ->
          DurableCapabilities.check(:context_overflow, frame)

        Enum.any?(agent.capabilities, &MemoryCapability.preloads?/1) ->
          DurableCapabilities.check(:history_projection, frame)

        true ->
          :ok
      end
    end
  end

  def prepare_run(state) do
    admission =
      cond do
        reason = HandoffJournal.input_failure(state.handoff_journal) ->
          {:guardrail_failed, reason}

        state.continuation && state.agent.handoffs != [] && is_nil(state.handoff_journal) ->
          DurableCapabilities.reject(:handoff)

        state.continuation_version in [10, 11] ->
          check_structural_projection(
            state.agent,
            DurableCapabilities.workflow(state.continuation_version)
          )

        state.continuation ->
          frame = DurableCapabilities.run_frame(state)

          with :ok <- DurableCapabilities.structured_output(state.agent, frame) do
            if state.agent.context_overflow,
              do: DurableCapabilities.check(:context_overflow, frame),
              else: :ok
          end

        true ->
          Capabilities.check_guardrails(state, :input, state.prompt)
      end

    with :ok <- admission,
         {:ok, state} <- Handoff.prepare_history(state) do
      Retention.with_history_cache(state.messages, fn ->
        state |> prepare_inventory() |> advance()
      end)
    else
      {:guardrail_failed, reason} ->
        Run.fail_guardrail(state, reason, :handoff_input)

      {:error, reason} ->
        Run.fail(state, reason)
    end
  end

  defp prepare_inventory(state) do
    {mode, outputs, allow_text, object} = Output.output_config(state.agent)
    declared = declared_tools(state.agent)

    case prepare_agent_tools(declared, outputs) do
      {:ok, all} ->
        selected? = state.continuation_frame && state.run_step > 0
        tools = if selected?, do: state.prepared_tools, else: all

        params = %{
          parameters(state.agent, mode, outputs, allow_text, object)
          | function_tools:
              if(selected?,
                do:
                  Bridge.visible_tools(
                    Map.values(tools),
                    Bridge.configuration(state.capabilities)
                  ),
                else: Enum.map(declared, &Map.fetch!(all, &1.name))
              )
        }

        state = %{
          state
          | params: params,
            prepared_tools: tools,
            inventory: Enum.map(declared, &Map.fetch!(all, &1.name))
        }

        case {state.continuation_frame, state.continuation_retry} do
          {%{"cursor" => "request"}, %{} = retry} ->
            prepare_model_retry(state, retry)

          {%{"cursor" => cursor}, _} when cursor in ["response", "batch"] ->
            # The resumed attempt reopens the step its response belongs to.
            Run.start_step(state)

            response = List.last(state.messages)

            with :ok <- ModelRequest.review_restored(state, response),
                 {:ok, state} <- Output.prepare_request_output(state) do
              case handle_response(response, state) do
                {transition, next} when transition in [:next_step, :handoff] ->
                  {transition, %{next | reconciled_response_index: nil}}

                terminal ->
                  terminal
              end
            else
              {:error, %ExAgent.RunError{}} = failure -> failure
              {:error, reason} -> Run.fail(state, reason)
            end

          _ ->
            {:next_step, state}
        end

      {:error, reason} ->
        Run.fail(state, reason)
    end
  end

  def declared_tools(agent), do: agent.tools ++ ExAgent.Handoff.tools(agent.handoffs)

  # Only the first turn adds static instructions to canonical history.
  def seed_messages(agent, history, %Request{} = request, prepend?) do
    static = ExAgent.Run.Config.static_instructions(agent.instructions)

    request =
      if history == [] and prepend?,
        do: %{request | parts: static ++ request.parts},
        else: request

    history ++ [request]
  end

  def parameters(agent, tools) do
    {mode, outputs, allow_text, object} = Output.output_config(agent)
    %{parameters(agent, mode, outputs, allow_text, object) | function_tools: tools}
  end

  defp parameters(agent, mode, outputs, allow_text, object) do
    tool_aliases = Output.tool_aliases(agent, outputs)

    %ModelRequestParameters{
      output_tools: outputs,
      output_functions: Output.output_functions(agent),
      json_output_tools: Output.json_output_tools(agent),
      output_mode: mode,
      output_strict: agent.output_strict,
      strict_tools: Map.get(agent, :strict_tools, false),
      output_object: object,
      output_policy: Output.policy(agent, object || %{aliases: tool_aliases}),
      output_tool_aliases: tool_aliases,
      output_tool_modules: Output.output_tool_modules(agent),
      allow_text_output: allow_text,
      instructions: ExAgent.Run.Config.static_instructions(agent.instructions)
    }
  end

  defp prepare_model_retry(state, retry) do
    with true <- state.run_step < state.max_steps,
         :ok <- check_usage_limits(state),
         {:ok, state} <- ExAgent.Continuation.RequestData.restore(state, retry["data"]) do
      state = %{
        state
        | run_step: state.run_step + 1,
          params: %{state.params | idempotency_key: retry["plan"]["idempotency_key"]}
      }

      Run.start_step(state)
      request_step(state)
    else
      false -> Run.fail(state, {:max_steps_exceeded, state.max_steps})
      {:error, reason} -> Run.fail(state, reason)
    end
  end

  # Return from the request's try/after and protection frames before the next
  # step. Otherwise each frame roots its previous model, projection and history.
  defp advance({:next_step, state}), do: state |> drive() |> advance()
  defp advance({:handoff, state}), do: state |> prepare_inventory() |> advance()
  defp advance(terminal), do: terminal

  defp drive(%Run{run_step: step, max_steps: max} = state) when step >= max,
    do: Run.reject_request(state, {:max_steps_exceeded, max})

  defp drive(%Run{} = state) do
    state = Result.refresh_scope(state)

    Run.protect(state, fn ->
      case check_usage_limits(state) do
        :ok ->
          state = %{state | run_step: state.run_step + 1}

          state = %{
            state
            | params: %{state.params | idempotency_key: nil, final_step: final_step?(state)}
          }

          Run.start_step(state)
          state = Result.progress(state)

          Run.protect(state, fn -> ExAgent.Run.Steering.prepare(state, &prepare_step/1) end)

        {:error, reason} ->
          Run.reject_request(state, reason)
      end
    end)
  end

  defp prepare_step(state) do
    with {:ok, state} <- attempt_context(state),
         {:ok, request, skipped, compacted?} <- request_hooks(state),
         {:ok, state} <- apply_request(state, request, compacted?) do
      request_step(final_step_projection(state), skipped)
    else
      {:error, reason} -> Run.fail(state, reason)
    end
  end

  # A before-model hook may answer instead of the model ({:skip, response}).
  # A durable run cannot persist an answer that no request produced.
  defp request_hooks(state) do
    case Capabilities.before_model_request(
           state.capabilities,
           model_request(state),
           Run.build_context(state),
           state.params.strict_tools
         ) do
      {:ok, request, compacted?} ->
        {:ok, request, nil, compacted?}

      {:skip, response, request} ->
        with :ok <-
               DurableCapabilities.check(:capability_skip, DurableCapabilities.run_frame(state)),
             do: {:ok, request, response, false}

      {:error, _reason} = error ->
        error
    end
  end

  # Evaluate projection-only context before the attempt's first fresh request.
  defp attempt_context(%Run{attempt_context: nil} = state) do
    ctx = Run.build_context(state)

    with {:ok, instructions} <- projection_instructions(state, ctx),
         {:ok, data} <- Capabilities.memory_preload(state.capabilities, ctx) do
      {:ok, %{state | attempt_context: {instructions, data}}}
    end
  end

  defp attempt_context(state), do: {:ok, state}

  def projection_instructions(state, ctx) do
    with {:ok, own} <- Capabilities.agent_instructions(state.agent.instructions, ctx),
         {:ok, parts} <- Capabilities.instructions(state.capabilities, ctx) do
      {:ok, own ++ parts ++ Output.prompted_instructions(state)}
    end
  end

  # Every request starts from the whole inventory and the run's settings; a
  # hook's selection never carries over to the next request.
  defp model_request(%{attempt_context: {instructions, data}} = state) do
    request = project_request(state, instructions)
    %{request | messages: MemoryCapability.project(request.messages, data)}
  end

  def project_request(state, instructions) do
    %ExAgent.ModelRequest{
      messages: Capabilities.project(state.messages, instructions),
      tools: state.inventory,
      settings: state.base_settings || state.settings,
      model: state.model,
      history: state.messages,
      inventory: state.inventory,
      output: output(state.params),
      step: state.run_step,
      final_step: state.params.final_step
    }
  end

  @doc false
  # The request as sent, for after-model and error hooks (also on a persisted
  # retry, whose projection and selection were restored without hooks).
  def sent_request(state) do
    %ExAgent.ModelRequest{
      messages: state.request_messages || state.messages,
      tools: state.params.function_tools,
      settings: state.settings,
      model: state.model,
      history: state.messages,
      inventory: state.inventory,
      output: output(state.params),
      step: state.run_step,
      final_step: state.params.final_step
    }
  end

  defp output(params) do
    object = params.output_object && Map.take(params.output_object, [:json_schema, :module])
    %{mode: params.output_mode, tools: params.output_tools, object: object}
  end

  defp apply_request(state, request, compacted?) do
    projection = if request.messages === state.messages, do: nil, else: request.messages

    with :ok <- Retention.check(projection || [], state.max_history_bytes, :projection),
         :ok <- Handoff.check_images(state, request.messages, request.model) do
      {:ok,
       %{
         state
         | request_messages: projection,
           request_compacted?: compacted?,
           model: request.model,
           settings: request.settings,
           params: %{state.params | function_tools: request.tools}
       }}
    end
  end

  # The instruction belongs to this request's projection only, so canonical
  # history and later conversations never see it. A persisted retry restores
  # the captured projection instead of rebuilding it.
  defp final_step_projection(state) do
    if final_step?(state) do
      %{
        state
        | request_messages:
            append_final_step(state.request_messages || state.messages, DateTime.utc_now())
      }
    else
      state
    end
  end

  def append_final_step(messages, timestamp) do
    messages ++
      [%Request{parts: [%Part.User{content: @final_step_instruction}], timestamp: timestamp}]
  end

  def final_step?(state),
    do: state.agent.on_max_steps == :final and state.run_step >= state.max_steps

  defp request_step(state, skipped \\ nil)

  # A skipped step shapes the request as sent, for the after-model hooks and
  # output handling, but neither checks nor calls the model.
  defp request_step(state, %Response{} = skipped) do
    state = %{state | params: %{state.params | final_step: final_step?(state)}}

    Run.protect(state, fn ->
      with {:ok, state} <- prepare_request_tools(state),
           {:ok, state} <- Output.prepare_request_output(state),
           :ok <-
             ModelProfile.check_images(
               state.model,
               state.request_messages || state.messages,
               state.params
             ) do
        ModelRequest.accept_skipped(%{state | model_request: sent_request(state)}, skipped)
      else
        {:error, reason} -> Run.fail(state, reason)
      end
    end)
  end

  defp request_step(state, nil) do
    state = Result.refresh_scope(state)
    state = %{state | params: %{state.params | final_step: final_step?(state)}}

    Run.protect(state, fn ->
      with {:ok, state} <- prepare_request_tools(state),
           {:ok, state} <- Output.prepare_request_output(state),
           :ok <- check_model_requirements(state),
           true <-
             is_nil(state.continuation) or
               Retention.executable?(state.request_messages || state.messages),
           :ok <-
             if(state.continuation,
               do:
                 Restore.model_preflight(
                   state.model,
                   state.request_messages || state.messages,
                   state.settings,
                   state.params
                 ),
               else: :ok
             ) do
        ModelRequest.request_model(%{state | model_request: sent_request(state)})
      else
        {:error, reason} -> Run.fail(state, reason)
        false -> Run.fail(state, :omitted_payload_history)
      end
    end)
  end

  # RequestData.restore supplies the original wire order and executable selection.
  defp prepare_request_tools(%{continuation_retry: %{}, prepared_tools: tools} = state),
    do: prepare_request_tools(state, state.params.function_tools, Map.values(tools))

  defp prepare_request_tools(state) do
    bridge = Bridge.configuration(state.capabilities)
    {offered, executable} = Bridge.selection(state.params.function_tools, bridge)
    prepare_request_tools(state, offered, executable)
  end

  defp prepare_request_tools(state, offered, executable) do
    Enum.reduce_while(executable, {:ok, %{}}, fn tool, {:ok, tools} ->
      with %Tool{} <- tool,
           false <-
             Map.has_key?(tools, tool.name) or
               Enum.any?(state.params.output_tools, &(&1.name == tool.name)),
           :ok <- Tool.validate_invocation(tool),
           {:ok, prepared} <- Tool.prepare(tool) do
        {:cont, {:ok, Map.put(tools, tool.name, prepared)}}
      else
        true ->
          {:halt, {:error, {:duplicate_tool_name, tool.name}}}

        {:error, reason} ->
          {:halt, {:error, reason}}

        _ ->
          {:halt, {:error, :invalid_tool_definition}}
      end
    end)
    |> case do
      {:ok, tools} ->
        params = %{state.params | function_tools: Enum.map(offered, &Map.fetch!(tools, &1.name))}

        {:ok, %{state | params: params, prepared_tools: tools}}

      error ->
        error
    end
  end

  # Frame 10/11 verifies a structured step or delegate result against a
  # confirmed output-tool resolution. A text response lacks that evidence.
  def check_model_requirements(%{
        continuation_version: v,
        params: %{output_mode: :native, output_object: %{module: nil}}
      })
      when v in [10, 11],
      do: DurableCapabilities.check(:map_without_tool, DurableCapabilities.workflow(v))

  def check_model_requirements(%{
        continuation_version: v,
        params: %{allow_text_output: true, json_output_tools: [_ | _]}
      })
      when v in [10, 11],
      do: DurableCapabilities.check(:map_without_tool, DurableCapabilities.workflow(v))

  def check_model_requirements(state) do
    with :ok <- Handoff.check_audio_input(state),
         :ok <-
           ModelProfile.check_request(
             Model.profile(state.model),
             state.request_messages || state.messages,
             state.params
           ),
         :ok <- StrictOutput.check_request(state.model, state.params),
         do: StrictTools.check_request(state.model, state.params)
  end

  defp check_usage_limits(state), do: ExecutionScope.check_request(state.execution_scope)

  # call_tools_node: decide what to do with the model's response.
  # Published journals can already have accepted an unmarked response.
  def handle_response(
        %Response{finish_reason: nil} = response,
        %Run{continuation_frame: %{"cursor" => cursor}} = state
      )
      when cursor in ["response", "batch"],
      do: handle_complete_response(response, state)

  def handle_response(%Response{finish_reason: finish} = response, %Run{} = state)
      when not Model.complete_finish?(finish) do
    Run.fail(
      %{state | pending_response: response},
      {:incomplete_response, Model.normalize_finish(finish)}
    )
  end

  def handle_response(%Response{} = response, %Run{} = state) do
    handle_complete_response(response, state)
  end

  defp handle_complete_response(response, state) do
    tool_calls = Response.tool_calls(response)
    text = Response.text(response)

    cond do
      Run.EnvelopeRetry.malformed?(response) ->
        case state.continuation_frame do
          %{"cursor" => "response"} -> Run.EnvelopeRetry.handle(state, response, :ok)
          _ -> Run.fail(state, Run.EnvelopeRetry.reason())
        end

      # A historical nil terminal restored from a journal never starts a handoff.
      Handoff.incomplete?(state, response.finish_reason, tool_calls) ->
        Run.fail_before_tools(state, tool_calls, {:incomplete_response, response.finish_reason})

      tool_calls != [] ->
        ToolBatch.handle_tool_calls(tool_calls, state)

      text == "" and Response.commentary_only?(response) ->
        continue_commentary(state)

      state.params.output_mode == :native ->
        Output.finalize_native(text, response.finish_reason, state)

      state.params.output_mode == :prompted ->
        Output.finalize_prompted(text, response.finish_reason, state)

      state.params.allow_text_output and text != "" ->
        Output.finalize_text(text, state)

      true ->
        Output.retry_or_fail(state, Output.actionable_hint(state))
    end
  end

  defp continue_commentary(state) do
    result =
      if state.continuation_version in [10, 11],
        do: Writer.consume10(state.continuation, state, "commentary_consume"),
        else: :ok

    case result do
      :ok ->
        Run.finish_step(state, :continued)
        {:next_step, state}

      {:error, reason} ->
        Run.fail(state, reason)
    end
  end
end
