# EXAGENT_OFFLINE=1 mix run --no-start examples/event_supervisor.exs
defmodule ExAgent.Examples.EventSupervisor do
  @behaviour ExAgent.Coordination.Actor

  alias ExAgent.{Coordination.Actors, Jobs}

  @impl true
  def init({observer, model}), do: %{observer: observer, model: model, signals: 0}

  @impl true
  def handle_signal(:review_order, %{id: id, note: note}, state) do
    agent = ExAgent.new(model: state.model)

    review = fn ->
      with {:ok, result} <- ExAgent.run(agent, note), do: {:ok, result.output}
    end

    {state, [{:job, id, "review order", review, [id: id]}]}
  end

  def handle_signal(:shipment_updated, _, state), do: {%{state | signals: state.signals + 1}, []}

  def handle_signal(:job_finished, %{tag: id, job: job}, state) do
    send(state.observer, {:order_reviewed, id, job.status, job.result})
    {state, []}
  end

  def handle_signal(:directive_failed, error, state) do
    send(state.observer, {:rejected, error})
    {state, []}
  end

  def handle_signal(_, _, state), do: {state, []}

  def run do
    Application.put_env(:req_llm, :load_dotenv, false)
    {:ok, _} = Application.ensure_all_started(:exagent)
    observer = self()

    model = %ExAgent.Models.Test{
      script: [
        fn _, _ ->
          send(observer, {:model_started, self()})

          receive do
            :finish -> "Review requested"
          end
        end
      ]
    }

    runtime = %Actors{
      registry: __MODULE__.Registry,
      supervisor: __MODULE__.Actors,
      jobs: __MODULE__.Jobs
    }

    {:ok, supervisor} =
      Supervisor.start_link(
        [{Jobs, name: runtime.jobs, max_running: 1}, {Actors, runtime}],
        strategy: :rest_for_one
      )

    try do
      {:ok, actor} = Actors.get_or_start(runtime, "orders", __MODULE__, {observer, model})
      {:ok, ^actor} = Actors.get_or_start(runtime, "orders", __MODULE__, {observer, model})

      :ok =
        Actors.dispatch(runtime, "orders", :review_order, %{
          id: "order-17",
          note: "The carrier missed the pickup."
        })

      worker =
        receive do
          {:model_started, pid} -> pid
        after
          5_000 -> raise "The model did not start"
        end

      {:ok, %{signals: 1}} = Actors.call(runtime, "orders", :shipment_updated, nil)

      :ok =
        Actors.dispatch(runtime, "orders", :review_order, %{
          id: "order-18",
          note: "A different shipment."
        })

      receive do
        {:rejected, %{target: {:job, "order-18"}, reason: :busy}} -> :ok
      after
        5_000 -> raise "The actor did not report job saturation"
      end

      send(worker, :finish)

      receive do
        {:order_reviewed, "order-17", :succeeded, "Review requested"} ->
          IO.puts("PASS actor stayed responsive, rejected overflow, and routed one result")
      after
        5_000 -> raise "The actor did not receive the correlated result"
      end
    after
      Supervisor.stop(supervisor)
    end
  end
end

ExAgent.Examples.EventSupervisor.run()
