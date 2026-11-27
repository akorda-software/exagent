defmodule ExAgent.Classifier.NxServingTest do
  use ExUnit.Case, async: true

  alias ExAgent.Classifier
  alias ExAgent.Classifier.{Error, NxServing, Result}
  alias ExAgent.Message.Usage

  @labels %{"allow" => "Long enough", "block" => "Too short"}

  test "an inline serving returns one declared label with unknown usage" do
    adapter = NxServing.new(length_serving())
    classifier = classifier(adapter)
    unknown_usage = Usage.qualify(nil)

    assert NxServing.identity(adapter) == {"nx", "serving"}

    assert {:ok, %Result{label: "allow", confidence: nil, usage: ^unknown_usage}} =
             Classifier.classify(classifier, %{text: "example"})
  end

  test "a named serving batches independent callers and decodes their respective results" do
    owner = self()
    name = __MODULE__.Batched
    serving = length_serving(fn batch -> send(owner, {:batch_size, batch.size}) end)

    start_supervised!(
      {Nx.Serving, name: name, serving: serving, batch_size: 2, batch_timeout: 5_000}
    )

    decode = fn label -> {label, 0.75} end
    adapter = NxServing.new(name, decode: decode, name: "text-length")
    local = NxServing.new({:local, name}, decode: decode)
    assert NxServing.identity(adapter) == {"nx", "text-length"}

    allow = Task.async(fn -> Classifier.classify(classifier(adapter), "example") end)
    block = Task.async(fn -> Classifier.classify(classifier(local), "hi") end)

    assert_receive {:batch_size, 2}, 5_000
    unknown_usage = Usage.qualify(nil)

    assert {:ok, %Result{label: "allow", confidence: 0.75, usage: ^unknown_usage}} =
             Task.await(allow)

    assert {:ok, %Result{label: "block", confidence: 0.75, usage: ^unknown_usage}} =
             Task.await(block)
  end

  test "the classifier rejects malformed results, unknown labels and invalid confidence" do
    serving = length_serving()
    unknown_usage = Usage.qualify(nil)

    for invalid <- [%{label: "allow"}, "unknown", {"allow", 1.25}, {"allow", "high"}] do
      classifier = classifier(NxServing.new(serving, decode: fn "allow" -> invalid end))

      assert {:error, %Error{reason: :invalid_response, usage: ^unknown_usage}} =
               Classifier.classify(classifier, "example")
    end
  end

  @tag :wall_clock
  test "the inline classifier deadline terminates its worker" do
    owner = self()

    serving =
      length_serving(fn _batch ->
        send(owner, {:inline_worker, self()})
        Process.sleep(:infinity)
      end)

    classifier = classifier(NxServing.new(serving), timeout: 500)
    unknown_usage = Usage.qualify(nil)

    assert {:error, %Error{reason: :result_unconfirmed, usage: ^unknown_usage}} =
             Classifier.classify(classifier, "example")

    assert_received {:inline_worker, worker}
    refute Process.alive?(worker)
  end

  @tag :wall_clock
  test "a named serving can finish an admitted batch after the classifier deadline" do
    owner = self()
    name = __MODULE__.Slow

    serving =
      length_serving(fn _batch ->
        send(owner, {:batch_worker, self()})

        receive do
          :finish_batch -> :ok
        after
          5_000 -> raise "test did not release the batch"
        end
      end)

    start_supervised!({Nx.Serving, name: name, serving: serving})
    classifier = classifier(NxServing.new({:local, name}), timeout: 500)
    task = Task.async(fn -> Classifier.classify(classifier, "example") end)

    assert_receive {:batch_worker, worker}, 5_000
    monitor = Process.monitor(worker)
    unknown_usage = Usage.qualify(nil)

    assert {:error, %Error{reason: :result_unconfirmed, usage: ^unknown_usage}} =
             Task.await(task)

    assert Process.alive?(worker)
    send(worker, :finish_batch)
    assert_receive {:DOWN, ^monitor, :process, ^worker, :normal}, 5_000
    assert is_pid(Process.whereis(name))
  end

  @tag capture_log: true
  test "a failing serving and a missing process return bounded unconfirmed errors" do
    name = __MODULE__.Failing
    serving = length_serving(fn _batch -> raise "private serving failure" end)
    start_supervised!({Nx.Serving, name: name, serving: serving})
    unknown_usage = Usage.qualify(nil)

    for target <- [{:local, name}, {:local, __MODULE__.Missing}] do
      assert {:error, %Error{reason: :result_unconfirmed, usage: ^unknown_usage}} =
               Classifier.classify(classifier(NxServing.new(target)), "private input")
    end
  end

  test "invalid serving configuration raises at construction" do
    assert_raise ArgumentError, ~r/:target/, fn -> NxServing.new({:local, nil}) end
    assert_raise ArgumentError, ~r/:decode/, fn -> NxServing.new(__MODULE__, decode: :invalid) end
  end

  defp classifier(adapter, opts \\ []) do
    Classifier.new([adapter: adapter, labels: @labels] ++ opts)
  end

  defp length_serving(before_batch \\ fn _batch -> :ok end) do
    Nx.Serving.new(fn options ->
      infer = Nx.Defn.jit(&Nx.greater_equal(&1, 4), options)

      fn batch ->
        before_batch.(batch)
        infer.(batch)
      end
    end)
    |> Nx.Serving.client_preprocessing(fn input ->
      text = if is_map(input), do: Map.fetch!(input, "text"), else: input
      {Nx.Batch.stack([Nx.tensor(String.length(text))]), nil}
    end)
    |> label_postprocessing()
  end

  # Nx 0.6 grouped the output and metadata into a pair.
  if Version.match?(to_string(Application.spec(:nx, :vsn)), "< 0.6.0") do
    defp label_postprocessing(serving) do
      Nx.Serving.client_postprocessing(serving, fn output, _metadata, _info ->
        label(output)
      end)
    end
  else
    defp label_postprocessing(serving) do
      Nx.Serving.client_postprocessing(serving, fn {output, _metadata}, _info ->
        label(output)
      end)
    end
  end

  defp label(output) do
    if Nx.to_number(Nx.squeeze(output)) == 1, do: "allow", else: "block"
  end
end
