# Run with EXAGENT_OFFLINE=1 MIX_ENV=test mix run examples/supervised_approval.exs
defmodule ExAgent.Examples.SupervisedApproval do
  alias ExAgent.{Conversations, Event, Models.Test, PubSub, Server, Store, Tool}
  alias ExAgent.Continuation.ApprovalRequest
  alias ExAgent.Message.Part.ToolCall

  def run do
    manager = __MODULE__.Chats
    store = {Store.ETS, __MODULE__.Snapshots}
    {namespace, id} = conversation = {"documentation", "release-note-42"}
    effects = :atomics.new(1, [])
    agent = agent(effects)
    continuation = continuation()

    children = [
      {Store.ETS, name: __MODULE__.Snapshots},
      {Conversations,
       name: manager,
       server: fn _key ->
         [agent: agent, store: store, continuation: continuation, pubsub: :local]
       end}
    ]

    {:ok, supervisor} = Supervisor.start_link(children, strategy: :one_for_one)
    pubsub = PubSub.normalize(:local)
    topic = Event.agent_topic(id, namespace)
    :ok = PubSub.subscribe(pubsub, topic)

    try do
      {:ok, original} = Conversations.ensure(manager, conversation)
      key = Server.new_admission_key()

      {:ok, %{status: :admitted, run_id: run_id, request_id: request_id} = receipt} =
        Conversations.call(manager, conversation, fn server ->
          Server.send_message(server, "Publish the release note.", idempotency_key: key)
        end)

      # Wait for the persisted review boundary before stopping the owner.
      receive do
        {:exagent_event,
         %Event{
           type: :run_paused,
           namespace: ^namespace,
           agent_id: ^id,
           run_id: ^run_id,
           request_id: ^request_id
         }} ->
          :ok
      after
        5_000 -> raise "No pause for the admitted run"
      end

      0 = :atomics.get(effects, 1)
      :ok = Conversations.stop(manager, conversation)
      {:ok, restored} = Conversations.ensure(manager, conversation, create: false)
      true = restored != original
      {:ok, ^receipt} = Server.receipt(restored, key)

      {:ok, [%ApprovalRequest{id: ^id, run_id: ^run_id, tool_name: "publish_note"} = request]} =
        Server.pending(restored)

      IO.puts("Logical conversation #{request.id}, reserved run #{receipt.run_id}")

      authorize = fn
        "editor", :approve, %{tool_name: "publish_note", run_id: ^run_id} -> {:ok, "editor"}
        _, _, _ -> {:error, :unauthorized}
      end

      {:ok, %{status: :approved, continuation: reference}} =
        Server.decide(restored, request, :approve, actor: "editor", authorize: authorize)

      {:ok, %{status: :succeeded, run_id: ^run_id, output: "Release note published."}} =
        Server.resume(restored, reference)

      1 = :atomics.get(effects, 1)
      IO.puts("Resumed #{run_id} and ran the approved tool once.")
    after
      PubSub.unsubscribe(pubsub, topic)
      Supervisor.stop(supervisor)
    end
  end

  defp agent(effects) do
    publish =
      Tool.new(
        name: "publish_note",
        description: "Publish the prepared release note.",
        parameters_json_schema: %{type: "object", additionalProperties: false},
        requires_approval: true,
        takes_ctx: false,
        call: fn _args ->
          :atomics.add(effects, 1, 1)
          "Published"
        end
      )

    call = %ToolCall{tool_name: "publish_note", tool_call_id: "publish-1", args: %{}}
    model = %Test{script: [{:tool_calls, [call]}, "Release note published."]}
    ExAgent.new(model: model, tools: [publish])
  end

  defp continuation do
    %{
      durability: :ephemeral,
      definition: %{"id" => "release-note", "version" => "1"},
      policy: %{"id" => "editor-review", "version" => "1"},
      model_ref: %{"id" => "test", "version" => "1"},
      expires_at: nil,
      lease_ms: 30_000,
      model_codec: %{
        dump: fn %Test{index: index} -> {:ok, %{"index" => index}} end,
        load: fn %Test{} = model, %{"index" => index} -> {:ok, %{model | index: index}} end
      }
    }
  end
end

ExAgent.Examples.SupervisedApproval.run()
