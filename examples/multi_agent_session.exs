# Run with: mix run examples/multi_agent_session.exs
#
# Two TestModel agents take turns in a round-robin Session. The driver records
# each action with Session.take_turn/3 and passes the latest confirmed action
# to the next agent in its prompt. Runs offline.

alias ExAgent.{Event, Models.Test, PubSub, Server, Session}
alias ExAgent.Session.Participant

# Each agent has its own Server and a script of action texts. See
# examples/dnd_session.exs for a tool that updates the session via SharedState.
{:ok, bot_a} =
  Server.start_link(
    agent:
      ExAgent.new(
        model: %Test{script: ~w(attack defend cast)},
        instructions: "You are a fighter."
      ),
    agent_id: "bot_a"
  )

{:ok, bot_b} =
  Server.start_link(
    agent:
      ExAgent.new(model: %Test{script: ~w(dodge counter heal)}, instructions: "You are a rogue."),
    agent_id: "bot_b"
  )

{:ok, session} =
  Session.start_link(
    shared_state: %{round: 1, actions: []},
    policy: :round_robin,
    participants: [
      Participant.new(id: "fighter", kind: :agent, ref: bot_a),
      Participant.new(id: "rogue", kind: :agent, ref: bot_b)
    ],
    session_id: "skirmish",
    pubsub: :local
  )

:ok = PubSub.subscribe({PubSub.Local, []}, Event.session_topic("skirmish"))

IO.puts("=== starting session ===")
{:ok, first} = Session.start(session)
IO.puts("first to act: #{first}")

# A tiny driver: for each participant, run its agent server once and record its
# reply as a shared-state change. Four turns (two per agent).
Enum.each(1..4, fn _ ->
  {:ok, current} = Session.current(session)
  {:ok, participants} = Session.participants(session)
  %{ref: server} = Enum.find(participants, &(&1.id == current))

  {:ok, %{actions: actions}} = Session.read_state(session)

  prompt =
    case actions do
      [] -> "You take the first turn. What do you do?"
      [{who, action} | _] -> "#{who} did #{action}. What do you do this turn?"
    end

  {:ok, %{output: action}} = Server.chat(server, prompt)

  {:ok, _world, next} =
    Session.take_turn(session, current, fn s ->
      {:ok, %{s | actions: [{current, action} | s.actions]}}
    end)

  IO.puts("[#{current}] #{action}  →  next: #{next}")
end)

IO.puts("\n=== final shared state ===")
{:ok, final} = Session.read_state(session)
IO.inspect(final, label: "world")

IO.puts("\n=== closing ===")
:ok = Session.close(session)
{:ok, status} = Session.status(session)
IO.puts("status: #{status}")
