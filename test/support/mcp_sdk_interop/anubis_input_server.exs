Mix.install([{:anubis_mcp, "== 2.2.0"}, {:bandit, "== 1.15.0"}])
Logger.configure(level: :warning)
Application.put_env(:anubis_mcp, :request_state_secret, :crypto.strong_rand_bytes(32))

defmodule AnubisInputReview do
  use Anubis.Server.Component, type: :tool, name: "review"
  alias Anubis.Server.{Frame, InputRequired, Response}

  schema do
    field(:value, :string, required: true)
  end

  @impl true
  def execute(%{value: "review"}, frame) do
    case Frame.input_response(frame, "review") do
      nil ->
        nil = Frame.request_state(frame)

        input =
          InputRequired.new()
          |> InputRequired.elicit("review", "Confirm the Anubis review", %{
            "type" => "object",
            "properties" => %{"approve" => %{"type" => "boolean"}},
            "required" => ["approve"]
          })
          |> InputRequired.state("original Anubis state")

        {:reply, input, frame}

      %{"action" => "accept", "content" => %{"approve" => true}} ->
        "original Anubis state" = Frame.request_state(frame)
        sends = :persistent_term.get(__MODULE__)
        1 = :atomics.add_get(sends, 1, 1)
        {:reply, Response.text(Response.tool(), "approved on Anubis"), frame}
    end
  end
end

defmodule AnubisInputProbe do
  use Anubis.Server, name: "anubis-input-server", version: "1", capabilities: [:tools]
  component(AnubisInputReview)
end

sends = :atomics.new(1, [])
:persistent_term.put(AnubisInputReview, sends)

{:ok, server} =
  Supervisor.start_link([{AnubisInputProbe, transport: :streamable_http}], strategy: :one_for_one)

{:ok, http} =
  Bandit.start_link(
    plug: {Anubis.Server.Transport.StreamableHTTP.Plug, server: AnubisInputProbe},
    ip: {127, 0, 0, 1},
    port: 0,
    startup_log: false
  )

{:ok, {{127, 0, 0, 1}, port}} = ThousandIsland.listener_info(http)
IO.puts("READY http://127.0.0.1:#{port}/mcp")
true = IO.gets("") in ["stop\n", :eof]
:ok = Supervisor.stop(http)
:ok = Supervisor.stop(server)
1 = :atomics.get(sends, 1)
