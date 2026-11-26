defmodule ExAgent.Continuation.HandoffJournal do
  @moduledoc false

  alias ExAgent.{Handoff, Message, Retention}

  alias ExAgent.Continuation.{
    Approval,
    Frame,
    GuardrailEvidence,
    HandoffCatalog,
    Outcome,
    Record,
    Retry,
    ToolEvidence
  }

  alias ExAgent.Message.{FileReference, Part, Request, Response}
  alias ExAgent.Run.Handoff, as: Routing

  @journal_fields ~w(version catalog_hash history_limit origin_model transfers view)
  @attachment_grants ~w(share_audio share_file_references)
  @target_fields ~w(to fingerprint guardrail_policy) ++ @attachment_grants
  @transfer_fields ~w(to fingerprint step request_id call_id args index batch_hash view_hash)
  @invalid {:error, :invalid_continuation_handoff}

  def prepare(state, nil), do: {:ok, state}

  def prepare(state, config) do
    with {:ok, catalog} <- HandoffCatalog.bind(state.agent, config) do
      if catalog do
        if state.parent_run_id || state.on_handoff do
          {:error, {:unsupported, :continuation_handoff}}
        else
          journal = %{
            "version" => 1,
            "catalog_hash" => catalog.fingerprint,
            "history_limit" => state.max_history_bytes,
            "origin_model" => nil,
            "transfers" => [],
            "view" => nil
          }

          journal =
            if catalog.policies == %{},
              do: journal,
              else: Map.put(journal, "guardrail_catalog", catalog.policies)

          {:ok, %{state | handoff_catalog: catalog, handoff_journal: journal}}
        end
      else
        {:ok, state}
      end
    end
  end

  def put(frame, nil), do: frame
  def put(frame, journal), do: Map.put(frame, "handoff", journal)

  def policy_references(frame) do
    Map.new(frame["handoff"]["guardrail_catalog"] || %{}, fn {path, descriptor} ->
      {path, descriptor["policy"]}
    end)
  end

  def valid?(%{"handoff" => journal, "children" => children} = frame) when children == %{},
    do: valid_journal?(journal, frame["guardrail_policy"])

  def valid?(frame), do: not Map.has_key?(frame, "handoff")

  defp valid_journal?(journal, origin) do
    fields = @journal_fields ++ optional(journal, ~w(guardrail_catalog))

    with true <- Record.exact?(journal, fields) and valid_catalog?(journal),
         true <- journal["version"] === 1 and Outcome.hash?(journal["catalog_hash"]),
         true <- Retention.limit?(journal["history_limit"]),
         transfers when is_list(transfers) and length(transfers) <= 256 <- journal["transfers"],
         true <- valid_transfers?(transfers, journal["guardrail_catalog"], origin) do
      case List.last(transfers) do
        nil ->
          is_nil(journal["origin_model"]) and is_nil(journal["view"])

        last ->
          Record.exact?(journal["origin_model"], ~w(model_binding model_data)) and
            byte_size(Jason.encode!(journal["origin_model"]["model_binding"])) <= 4096 and
            valid_view?(journal["view"], last["view_hash"]) and
            valid_view_attachments?(journal["view"], transfers)
      end
    else
      _ -> false
    end
  end

  defp optional(map, fields) when is_map(map), do: Enum.filter(fields, &Map.has_key?(map, &1))
  defp optional(_, _), do: []

  defp valid_catalog?(%{"guardrail_catalog" => policies}) do
    is_map(policies) and map_size(policies) > 0 and
      Enum.all?(policies, fn {path, descriptor} ->
        is_binary(path) and
          case String.split(path, "/") do
            ids when length(ids) in 1..16 ->
              Enum.all?(ids, &Handoff.id?/1) and GuardrailEvidence.destination?(descriptor)

            _ ->
              false
          end
      end)
  end

  defp valid_catalog?(_), do: true

  defp valid_transfers?(transfers, catalog, origin) do
    result =
      Enum.reduce_while(transfers, {:ok, [], origin, 0}, fn
        entry, {:ok, path, binding, step} ->
          with true <- valid_transfer?(entry) and entry["step"] > step,
               path = path ++ [entry["to"]],
               policy = catalog[Enum.join(path, "/")],
               true <-
                 policy === entry["guardrail_policy"] and
                   (not is_nil(policy) or not Map.has_key?(entry, "guardrail_policy")),
               next = GuardrailEvidence.bind_destination(entry, binding),
               true <- valid_input?(entry, next) do
            if GuardrailEvidence.failure(entry["input_guardrail"]),
              do: {:cont, :rejected},
              else: {:cont, {:ok, path, next, entry["step"]}}
          else
            _ -> {:halt, :invalid}
          end

        _, :rejected ->
          {:halt, :invalid}
      end)

    result != :invalid
  end

  defp valid_transfer?(entry) do
    fields =
      @transfer_fields ++
        optional(entry, ~w(guardrail_policy input_guardrail) ++ @attachment_grants)

    Record.exact?(entry, fields) and Handoff.id?(entry["to"]) and
      Enum.all?(~w(fingerprint batch_hash view_hash), &Outcome.hash?(entry[&1])) and
      Enum.all?(~w(request_id call_id), &Record.text?(entry[&1])) and
      Record.positive?(entry["step"]) and is_integer(entry["index"]) and entry["index"] >= 3 and
      valid_args?(entry["args"]) and valid_grants?(entry)
  end

  defp valid_input?(entry, binding) do
    if GuardrailEvidence.stage?(entry["guardrail_policy"], :input) do
      GuardrailEvidence.handoff_input_certificate?(
        entry["input_guardrail"],
        binding,
        entry["view_hash"]
      )
    else
      not Map.has_key?(entry, "input_guardrail")
    end
  end

  def input_failure(journal) do
    transfer = List.last(journal["transfers"] || [])
    GuardrailEvidence.failure(transfer["input_guardrail"])
  end

  defp valid_view?(view, hash) do
    Part.User.normalize_content(view) === {:ok, view} and
      Retention.bytes(view) <= 1_048_576 and Record.digest(view) == {:ok, hash}
  end

  defp valid_grants?(target),
    do: Enum.all?(@attachment_grants, &(not Map.has_key?(target, &1) or target[&1] === true))

  defp valid_view_attachments?(view, transfers) do
    clips = Routing.audio_parts(view)

    granted?(clips, transfers, "share_audio") and
      Enum.all?(clips, &(not Map.has_key?(&1, "filename"))) and
      granted?(FileReference.parts(view), transfers, "share_file_references")
  end

  defp granted?([], _transfers, _key), do: true
  defp granted?(_parts, transfers, key), do: Enum.all?(transfers, &(&1[key] === true))

  defp attachments_from_input?(view, prior_view, frame, messages) do
    case {Routing.audio_parts(view), FileReference.parts(view)} do
      {[], []} ->
        true

      {clips, references} ->
        input =
          prior_view ||
            messages
            |> Enum.drop(frame["first_new_message_index"])
            |> Routing.latest_user_parts()

        subsequence?(clips, Routing.forwardable_audio(input)) and
          subsequence?(references, FileReference.parts(input))
    end
  end

  defp subsequence?([], _input), do: true
  defp subsequence?([part | rest], [part | input]), do: subsequence?(rest, input)
  defp subsequence?(parts, [_ | input]), do: subsequence?(parts, input)
  defp subsequence?(_parts, []), do: false

  defp valid_args?(args) when args == %{}, do: true

  defp valid_args?(%{"note" => note} = args) when is_binary(note) and map_size(args) == 1,
    do: String.valid?(note) and String.length(note) <= 1_000

  defp valid_args?(_), do: false

  def initial?(%{"handoff" => journal} = frame),
    do: valid?(frame) and journal["transfers"] == [] and frame["run_step"] == 0

  def initial?(_), do: true

  def preserve(_, :delete, _), do: :ok
  def preserve(_, _, operation) when operation in ["start", "handoff"], do: :ok

  def preserve(previous, current, _) do
    if journal(previous) === journal(current),
      do: :ok,
      else: {:error, :continuation_handoff_regressed}
  end

  defp journal(record), do: get_in(record, ~w(execution progress runtime handoff))

  def restore(state, frame, record, config, catalog) do
    journal = frame["handoff"]

    with :ok <- validate_history(frame, record, state.messages) do
      case journal do
        nil ->
          {:ok, state}

        _ when not is_nil(state.parent_run_id) or not is_nil(state.on_handoff) ->
          {:error, {:unsupported, :continuation_handoff}}

        %{"transfers" => transfers, "history_limit" => limit} ->
          state = %{
            state
            | handoff_journal: journal,
              handoff_catalog: catalog,
              max_history_bytes: min(state.max_history_bytes, limit)
          }

          restore_transfers(state, transfers, frame, config)
      end
    end
  end

  defp restore_transfers(state, [], _frame, _config), do: Routing.prepare_history(state)

  defp restore_transfers(state, transfers, frame, config) do
    with {:ok, next} <- Enum.reduce_while(transfers, {:ok, state}, &restore_phase/2),
         {:ok, model} <-
           Frame.load_bound_model(state.model, state.handoff_journal["origin_model"], config),
         :ok <- HandoffCatalog.validate_model(state.model, model) do
      Routing.restore_history(
        state,
        next,
        model,
        List.last(transfers)["index"],
        frame["limits"]["max_history_bytes"]
      )
    end
  end

  defp restore_phase(%{"to" => id, "step" => step} = transfer, {:ok, state}) do
    with %{entry: target} = declared <- state.handoff_catalog.targets[id],
         true <- target_data(id, declared) === Map.take(transfer, @target_fields) do
      {next, _guards} = Routing.activate(%{state | run_step: step}, target)
      {:cont, {:ok, next}}
    else
      _ -> {:halt, {:error, :continuation_handoff_catalog_changed}}
    end
  end

  def check_server_catalog(agent, config, %{"handoff" => journal}) do
    with {:ok, _} <- HandoffCatalog.verify(agent, config, journal), do: :ok
  end

  def check_server_catalog(_, _, _), do: :ok

  def check_model(%{handoff_journal: nil}, _model), do: :ok

  def check_model(state, model), do: HandoffCatalog.validate_model(state.agent.model, model)

  def target(%{handoff_catalog: nil}, _tool), do: nil

  def target(state, name) do
    with %Handoff{id: id} <- Routing.destination(state, name),
         %{} = target <- state.handoff_catalog.targets[id] do
      target_data(id, target)
    else
      _ -> nil
    end
  end

  def target_data(id, target) do
    data =
      Map.merge(
        %{"to" => id, "fingerprint" => target.fingerprint},
        Handoff.attachment_grants(target.entry)
      )

    if target.guardrail_policy,
      do: Map.put(data, "guardrail_policy", target.guardrail_policy),
      else: data
  end

  def transfer_batch?(%{handoff_journal: nil}), do: false

  def transfer_batch?(state) do
    state.messages
    |> List.last()
    |> Response.tool_calls()
    |> Enum.any?(&target(state, &1.tool_name))
  end

  def args(record, run, call, target) do
    execution = record["execution"]

    case tool_effect(execution, run.run_id, run.model_request_id, call) do
      %{
        "state" => "confirmed",
        "outcome" => %{"status" => "succeeded"},
        "intent" => %{"payload" => %{"handoff_target" => ^target, "args" => args}}
      } ->
        if valid_args?(args), do: {:ok, args}, else: @invalid

      _ ->
        @invalid
    end
  end

  # This reducer consumes exactly the confirmed tool batch and makes the next
  # cursor a fresh request belonging to the destination. No request is admitted
  # by this command, including when its receipt is replayed.
  def consume(record, frame, snapshot, target, call_id, view, input) do
    previous = record["execution"]["progress"]["runtime"]

    with %{"cursor" => "batch", "handoff" => %{} = journal} <- previous,
         :ok <- Frame.validate(frame),
         true <- consecutive?(previous, frame),
         {:ok, history} <- Message.from_json(record["snapshot"]["message_history"]),
         {:ok, updated} <- Message.from_json(snapshot["message_history"]),
         %Response{} = response <- List.last(history),
         %Request{parts: returns} = request <- List.last(updated),
         true <-
           updated === history ++ [request] and
             snapshot["revision"] === record["snapshot"]["revision"],
         calls = Response.tool_calls(response),
         true <- returns === Enum.map(calls, &Frame.outcome(previous, &1.tool_call_id)),
         %{"to" => _} <- target,
         true <- valid_target?(target, journal),
         true <- attachments_from_input?(view, journal["view"], previous, history),
         {:ok, view_hash} <- Record.digest(view),
         entry =
           Map.merge(target, %{
             "step" => previous["run_step"],
             "request_id" => previous["model_request_id"],
             "call_id" => call_id,
             "index" => length(updated),
             "view_hash" => view_hash
           }),
         entry = if(is_nil(input), do: entry, else: Map.put(entry, "input_guardrail", input)),
         {:ok, args, hash, model_hash} <- proof(record, entry, response, returns),
         true <- Record.digest(previous["model_data"]) == {:ok, model_hash},
         entry = Map.merge(entry, %{"args" => args, "batch_hash" => hash}),
         journal =
           %{
             journal
             | "origin_model" =>
                 journal["origin_model"] || Map.take(previous, ~w(model_binding model_data)),
               "view" => view,
               "transfers" => journal["transfers"] ++ [entry]
           },
         frame = put(frame, journal),
         :ok <- Frame.validate(frame) do
      {:ok,
       record |> Map.put("snapshot", snapshot) |> put_in(~w(execution progress runtime), frame)}
    else
      _ -> @invalid
    end
  rescue
    _ -> @invalid
  end

  defp valid_target?(target, journal) do
    path = Enum.map(journal["transfers"], & &1["to"]) ++ [target["to"]]
    policy = journal["guardrail_catalog"][Enum.join(path, "/")]
    guards = if policy, do: ["guardrail_policy"], else: []
    fields = ~w(to fingerprint) ++ guards ++ optional(target, @attachment_grants)

    Record.exact?(target, fields) and target["guardrail_policy"] === policy and
      valid_grants?(target)
  end

  defp consecutive?(old, new) do
    new["cursor"] == "request" and is_nil(new["model_request_id"]) and
      new["outcomes"] == %{} and new["selected_tools"] == %{} and
      Enum.all?(~w(max_steps max_payload_bytes max_history_bytes), fn limit ->
        new["limits"][limit] <= old["limits"][limit]
      end) and new["limits"]["usage"] === old["limits"]["usage"] and
      Map.take(
        old,
        ~w(frame_version run_id run_step first_new_message_index permissions scope handoff)
      ) ===
        Map.take(
          new,
          ~w(frame_version run_id run_step first_new_message_index permissions scope handoff)
        )
  end

  def validate_history(
        %{"handoff" => %{"transfers" => transfers} = journal} = frame,
        record,
        messages
      ) do
    result =
      Enum.reduce_while(transfers, {:ok, 0, frame["first_new_message_index"]}, fn
        entry, {:ok, last_step, last_index} ->
          index = entry["index"]
          step = entry["step"]

          with true <- step > last_step and step <= frame["run_step"],
               true <- index >= last_index + 2 and index <= length(messages),
               %Response{} = response <- Enum.at(messages, index - 2),
               %Request{parts: returns} <- Enum.at(messages, index - 1),
               {:ok, args, hash, model_hash} <- proof(record, entry, response, returns),
               true <- args === entry["args"] and hash === entry["batch_hash"],
               true <-
                 last_step != 0 or
                   Record.digest(journal["origin_model"]["model_data"]) == {:ok, model_hash} do
            {:cont, {:ok, step, index}}
          else
            _ -> {:halt, @invalid}
          end
      end)

    case result do
      {:ok, _, _} ->
        if closed_transfers?(record, frame, transfers) and
             attachments_from_input?(journal["view"], nil, frame, messages),
           do: :ok,
           else: @invalid

      error ->
        error
    end
  end

  def validate_history(_, _, _), do: :ok

  defp closed_transfers?(record, frame, transfers) do
    consumed = MapSet.new(transfers, &{&1["request_id"], &1["call_id"]})

    Enum.all?(record["execution"]["effects"], fn
      {_,
       %{
         "state" => "confirmed",
         "outcome" => %{"status" => "succeeded"},
         "intent" => %{
           "call_id" => call,
           "payload" => %{"handoff_target" => _, "model_request_id" => request}
         }
       }} ->
        MapSet.member?(consumed, {request, call}) or
          (frame["cursor"] == "batch" and frame["model_request_id"] == request)

      _ ->
        true
    end)
  end

  defp proof(record, entry, %Response{finish_reason: finish} = response, returns) do
    execution = record["execution"]
    run = execution["run_id"]
    request = entry["request_id"]
    model = execution["effects"][effect_id(run, request, "model", request)]
    intent = model["intent"]["payload"]
    data = model["outcome"]["data"]
    calls = Response.tool_calls(response)

    with true <-
           finish in [:stop, :tool_calls] and calls != [] and length(calls) == length(returns),
         true <-
           intent["step"] === entry["step"] and intent["history_index"] === entry["index"] - 2,
         true <- model["state"] == "confirmed" and model["outcome"]["status"] == "succeeded",
         true <- Outcome.model_valid?(data) and data["state_available"],
         {:ok, hash} <- Outcome.hash(Message.to_json([response])),
         true <- hash === data["response_hash"],
         {:ok, effects} <-
           batch_proof(execution, run, request, intent["request_data"]["tools"], calls, returns),
         [{%{"status" => "succeeded"}, target}] <-
           for(
             {effect, payload} <- effects,
             payload["handoff_target"],
             do: {effect["outcome"], effect["intent"]}
           ),
         true <- target["call_id"] === entry["call_id"],
         payload = target["payload"],
         true <- payload["handoff_target"] === Map.take(entry, @target_fields),
         true <-
           payload["tool_name"] === "transfer_to_" <> entry["to"] and valid_args?(payload["args"]),
         {:ok, batch_hash} <- Record.digest([hash, Enum.map(effects, &elem(&1, 0))]) do
      {:ok, payload["args"], batch_hash, data["model_state_hash"]}
    else
      _ -> @invalid
    end
  end

  defp batch_proof(execution, run, request, tools, calls, returns) do
    Enum.zip_reduce(calls, returns, {:ok, []}, fn
      call, part, {:ok, evidence} ->
        effect = tool_effect(execution, run, request, call.tool_call_id)
        payload = effect["intent"]["payload"]
        outcome = effect["outcome"]
        data = outcome["data"]

        with %Part.ToolReturn{payload_omitted: nil} <- part,
             true <- part.status in [:succeeded, :tool_error, :validation_error, :denied],
             true <- part.tool_call_id === call.tool_call_id and part.tool_name === call.tool_name,
             true <-
               effect["state"] == "confirmed" and outcome["status"] === to_string(part.status),
             true <-
               Outcome.valid?(data) and data["phase"] == "final" and
                 data["control"]["fatal"] != true,
             true <-
               payload["tool_name"] === call.tool_name and
                 payload["schema_hash"] === tools[call.tool_name],
             true <- Outcome.hash(part) == {:ok, data["result_hash"]},
             true <- Outcome.call_hash(call) == {:ok, payload["call_hash"]},
             true <- approved?(execution, run, request, call, payload) do
          {:ok, [{effect, payload} | evidence]}
        else
          _ -> @invalid
        end

      _, _, error ->
        error
    end)
  end

  defp approved?(
         execution,
         run,
         request,
         call,
         %{"phase" => "dispatch", "args" => args} = payload
       ) do
    approval =
      get_in(execution, [
        "progress",
        "approvals",
        effect_id(run, request, "approval", call.tool_call_id)
      ])

    is_nil(approval) or
      (Approval.approved?(approval) and approval["tool_name"] === call.tool_name and
         approval["schema_hash"] === payload["schema_hash"] and
         args === Approval.approved_args(approval))
  end

  defp approved?(_, _, _, _, %{"phase" => "pre_dispatch"}), do: true
  defp approved?(_, _, _, _, _), do: false

  defp tool_effect(execution, run, request, call) do
    id = Retry.active_id(execution, ToolEvidence.effect_id(run, request, call))
    execution["effects"][id]
  end

  defp effect_id(run, request, kind, call) do
    {:ok, hash} = Record.digest([run, request, kind, call])
    kind <> "-" <> hash
  end
end
