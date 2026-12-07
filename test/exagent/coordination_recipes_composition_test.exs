defmodule ExAgent.CoordinationRecipesCompositionTest do
  # Recipes "Compose an actor from parts" (U21), "Pool expensive resources"
  # (U26, A2 P13).
  use ExUnit.Case, async: true

  import ExAgent.Coordination.Testing

  alias ExAgent.Coordination.Actors

  defmodule Part do
    # A part owns one slice of the actor data and answers every signal with
    # :skip or {slice, directives}. It is a plain module: no new behaviour of
    # the runtime, no hooks.
    @callback init(term()) :: term()
    @callback handle_signal(atom(), term(), term()) :: :skip | {term(), list()}
  end

  defmodule Heartbeat do
    @behaviour Part
    def init(_input), do: %{beats: 0}

    def handle_signal(type, _payload, slice) when type in [:started, :recovered],
      do: {slice, [{:repeat, {:heartbeat, :tick}, 60_000, {:heartbeat, nil}}]}

    def handle_signal(:heartbeat, nil, slice), do: {%{slice | beats: slice.beats + 1}, []}
    def handle_signal(_type, _payload, _slice), do: :skip
  end

  defmodule ErrorBudget do
    @behaviour Part
    def init(_input), do: %{errors: 0}

    def handle_signal(:directive_failed, _failure, %{errors: errors}) do
      errors = errors + 1
      {%{errors: errors}, if(errors >= 3, do: [{:stop, {:max_errors, errors}}], else: [])}
    end

    def handle_signal(_type, _payload, _slice), do: :skip
  end

  defmodule Session do
    @behaviour ExAgent.Coordination.Actor
    # Fixed order. Each part prefixes its tags with its own name.
    @parts [heartbeat: Heartbeat, errors: ErrorBudget]

    def init(input),
      do: %{parts: Map.new(@parts, fn {key, part} -> {key, part.init(input)} end), notes: []}

    def handle_signal(type, payload, data) do
      {data, directives} = Enum.reduce(@parts, {data, []}, &delegate(&1, &2, type, payload))
      {data, own} = handle(type, payload, data)
      {data, directives ++ own}
    end

    defp delegate({key, part}, {data, acc}, type, payload) do
      case part.handle_signal(type, payload, data.parts[key]) do
        :skip -> {data, acc}
        {slice, directives} -> {put_in(data.parts[key], slice), acc ++ directives}
      end
    end

    # The actor's own logic runs after its parts.
    defp handle(:note, text, data), do: {%{data | notes: [text | data.notes]}, []}
    defp handle(_type, _payload, data), do: {data, []}
  end

  describe "parts by delegation" do
    test "each part folds its own slice and the actor keeps its own logic" do
      failure = {:directive_failed, %{target: {:job, :x}, reason: :busy}}
      tick = [{:repeat, {:heartbeat, :tick}, 60_000, {:heartbeat, nil}}]

      assert {_, ^tick} = run_handler(Session, Session.init(nil), started: nil)
      assert {_, ^tick} = run_handler(Session, Session.init(nil), recovered: %{from: :input})

      signals = [heartbeat: nil, note: "a", heartbeat: nil, note: "b"] ++ [failure, failure]
      {data, []} = run_handler(Session, Session.init(nil), signals)
      assert data == %{parts: %{heartbeat: %{beats: 2}, errors: %{errors: 2}}, notes: ["b", "a"]}

      assert {%{parts: %{errors: %{errors: 3}}}, [{:stop, {:max_errors, 3}}]} =
               run_handler(Session, data, [failure, {:note, "never"}])
    end
  end

  defmodule Browser do
    @behaviour ExAgent.Coordination.Actor
    # Stands in for an actor holding an expensive handle.
    def init({:browser, slot}), do: %{slot: slot, page: nil, served: 0}

    def handle_signal(:visit, url, data),
      do: {%{data | page: url, served: data.served + 1}, []}

    def handle_signal(_type, _payload, data), do: {data, []}
  end

  defmodule BrowserPool do
    @behaviour NimblePool
    # The host's pool lends a worker exclusively and resets it on checkin.

    @impl NimblePool
    def init_worker(pool_state), do: {:ok, %{page: nil}, pool_state}

    @impl NimblePool
    def handle_checkout(:checkout, _from, worker, pool_state),
      do: {:ok, worker, worker, pool_state}

    @impl NimblePool
    def handle_checkin(_client_state, _from, _worker, pool_state),
      do: {:ok, %{page: nil}, pool_state}
  end

  describe "pools" do
    @slots 2

    defp route(key), do: {:browser, :erlang.phash2(key, @slots)}

    test "N keyed actors share work by affinity and never lend exclusively" do
      unique = System.unique_integer([:positive])

      runtime = %Actors{
        registry: :"#{__MODULE__}.registry.#{unique}",
        supervisor: :"#{__MODULE__}.actors.#{unique}"
      }

      start_supervised!({Actors, runtime})

      visit = fn key, url ->
        slot = route(key)
        {:ok, _} = Actors.get_or_start(runtime, slot, Browser, slot)
        Actors.call(runtime, slot, :visit, url)
      end

      keys = for i <- 1..16, do: "tenant-#{i}"
      replies = keys |> Task.async_stream(&visit.(&1, &1), max_concurrency: 8) |> Enum.to_list()
      assert length(replies) == 16 and Enum.all?(replies, &match?({:ok, {:ok, _}}, &1))

      # Affinity: every key lands on the same slot; work on a slot is serial.
      assert Actors.count(runtime) == @slots

      served =
        for i <- 0..(@slots - 1) do
          {:ok, %{data: %{served: served}}} = Actors.snapshot(runtime, {:browser, i})
          served
        end

      assert Enum.sum(served) == 16

      # A2 P13: the next caller on a slot sees what the previous one left.
      {:ok, %{page: left}} = visit.("tenant-1", "https://a.example")
      assert {:ok, %{page: "https://b.example"}} = visit.("tenant-1", "https://b.example")
      assert left == "https://a.example"
    end

    test "a host pool lends one worker at a time and resets it on checkin" do
      pool = start_supervised!({NimblePool, worker: {BrowserPool, nil}, pool_size: 1})
      parent = self()

      first =
        Task.async(fn ->
          NimblePool.checkout!(pool, :checkout, fn _from, worker ->
            send(parent, :holding)
            receive do: (:release -> :ok)
            {worker.page, %{worker | page: "https://a.example"}}
          end)
        end)

      assert_receive :holding, 5_000

      second =
        Task.async(fn ->
          NimblePool.checkout!(pool, :checkout, fn _, worker -> {worker.page, worker} end)
        end)

      assert Task.yield(second, 50) == nil
      send(first.pid, :release)
      assert Task.await(first) == nil
      assert Task.await(second) == nil
    end
  end
end
