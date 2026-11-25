# EXAGENT_OFFLINE=1 MIX_ENV=test mix run test/support/history_remount_probe.exs
alias ExAgent.{Message, Models.Test, Server}

history =
  for i <- 1..2000 do
    text = "message #{i} " <> String.duplicate("x", 512)
    Message.new_request([%Message.Part.User{content: text}])
  end

{:ok, server} =
  Server.start_link(max_input_bytes: 4_194_304, agent: ExAgent.new(model: %Test{label: "final"}))

{:ok, _} = Server.chat(server, "last", message_history: history)

# Same inactive owner and queue for both paths. Measure content replies as
# uncompressed ETF, excluding activation, attach and transport framing.
full = fn ->
  {:ok, health} = Server.health(server)
  {:ok, events} = Server.events_since(server, nil)
  {:ok, messages} = Server.history(server)
  [health, {:ok, events.items, events.cursor}, messages, Server.pending(server)]
end

page = fn -> [Server.history_page(server, projection: :visible_text), Server.pending(server)] end

for {name, read} <- [full: full, page: page] do
  bytes = read.() |> Enum.map(&:erlang.external_size/1) |> Enum.sum()

  times =
    1..8
    |> Task.async_stream(
      fn _ ->
        for _ <- 1..20, do: elem(:timer.tc(read), 0)
      end,
      max_concurrency: 8
    )
    |> Enum.flat_map(fn {:ok, samples} -> samples end)
    |> Enum.sort()

  IO.inspect(
    %{
      readers: 8,
      samples: length(times),
      bytes: bytes,
      p50_us: Enum.at(times, 79),
      p95_us: Enum.at(times, 151)
    },
    label: to_string(name)
  )
end
