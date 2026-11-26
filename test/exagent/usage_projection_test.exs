defmodule ExAgent.UsageProjectionTest do
  use ExUnit.Case, async: true

  alias ExAgent.{Event, Jobs, Message, PubSub, Server}
  alias ExAgent.Message.{Part, Usage}
  alias ExAgent.Models.Test

  for report <- [:default, :absent, :subtotal, :zero, :cost_only, :cache_subtotal, :media_only] do
    @report report

    test "run, request, attempt, Job and Event agree on #{@report} use" do
      {model, report, status, quality, full_cost, subtotal} = sample(@report)
      name = "usage-projection-#{@report}"
      agent = ExAgent.new(model: model, name: name)
      observe(name)

      for run <- [
            fn ->
              {:ok, result} = ExAgent.run(agent, "go")
              result
            end,
            fn ->
              {:result, result} = Enum.at(ExAgent.run_stream(agent, "go"), -1)
              result
            end
          ] do
        result = run.()
        assert_projection(result, status, quality, full_cost, subtotal)
        assert_observed(result.run_id, status, quality, full_cost, subtotal)
      end

      :ok = PubSub.subscribe({PubSub.Local, []}, Event.agent_topic(name))
      server = start_supervised!({Server, agent: agent, agent_id: name, pubsub: :local})
      assert {:ok, %{run_id: run_id}} = Server.chat(server, "go")
      assert_receive {:exagent_event, %Event{type: :run_finished, run_id: ^run_id} = event}

      for payload <- [event.payload, Event.strip_content(event).payload] do
        assert payload.usage_status == status
        assert payload.cost_status == cost_status(full_cost)
        assert payload[:cost_cents] == full_cost
        assert payload.usage["accounting"]["quality"] == accounting_quality(quality)
        assert payload.usage["accounting"]["cost"]["subtotal_cents"] == subtotal
      end

      jobs = start_supervised!(Jobs)

      assert {:ok, %{id: id}} = Jobs.start(jobs, "use", fn -> job_result(report) end)

      assert {:ok, job} = Jobs.wait(jobs, id, 1_000)
      assert_projection(job, status, quality, full_cost, subtotal)
    end
  end

  test "a later stream report preserves the qualified zero and the estimated cost subtotal" do
    first = Usage.with_cost(%Usage{input_tokens: 0, output_tokens: 1}, 0.25, "req_llm")
    last = Usage.normalized(%{input_tokens: 80, output_tokens: 2})
    last = put_in(last.accounting["availability"]["input"], "unavailable")

    terminal =
      Message.new_response([%Part.Text{content: "done"}], finish_reason: :stop, usage: last)

    model = %Test{script: [Test.stream([{:usage, first}], {:finish, terminal})]}
    name = "usage-projection-stream"
    agent = ExAgent.new(model: model, name: name)
    observe(name)

    assert {:result, result} = agent |> ExAgent.run_stream("go") |> Enum.at(-1)
    assert_projection(result, :partial, "mixed", nil, 0.25)
    assert %Usage{input_tokens: 0, output_tokens: 2} = result.usage
    assert result.usage.accounting["availability"]["input"] == "partial"
    assert_observed(result.run_id, :partial, "mixed", nil, 0.25)
  end

  defp sample(:default) do
    model = %Test{script: ["done"]}
    {:ok, response, _} = Test.request(model, [], nil, %{})
    {model, response.usage, :unknown, nil, nil, nil}
  end

  defp sample(:absent) do
    response = Message.new_response([%Part.Text{content: "done"}], finish_reason: :stop)
    {%Test{script: [response]}, nil, :unknown, nil, nil, nil}
  end

  defp sample(:subtotal) do
    usage = Usage.with_cost(%Usage{input_tokens: 0, output_tokens: nil}, 0, "estimator", false)
    {%Test{script: ["done"], usage: usage}, usage, :partial, "reported", nil, 0}
  end

  defp sample(:zero) do
    usage = Usage.with_cost(%Usage{input_tokens: 0, output_tokens: 0}, 0, "estimator")
    {%Test{script: ["done"], usage: usage}, usage, :complete, "reported", 0, 0}
  end

  defp sample(:cost_only) do
    usage = Usage.normalized(%{total_cost: 0.05})
    {%Test{script: ["done"], usage: usage}, usage, :unknown, nil, 5.0, 5.0}
  end

  defp sample(:cache_subtotal) do
    usage = Usage.normalized(%{input_tokens: 3, output_tokens: 2, cached_tokens: 0})
    usage = put_in(usage.accounting["availability"]["cache_read"], "partial")
    {%Test{script: ["done"], usage: usage}, usage, :partial, "normalized", nil, nil}
  end

  defp sample(:media_only) do
    usage = %{
      Usage.normalized(%{})
      | units: %{
          "input_characters" => %{
            "value" => 3,
            "availability" => "available",
            "quality" => "measured"
          }
        }
    }

    {%Test{script: ["done"], usage: usage}, usage, :partial, "normalized", nil, nil}
  end

  defp observe(name) do
    owner = self()
    events = for type <- [:request, :attempt], do: [:exagent, :model, type, :stop]
    handler = make_ref()

    :ok =
      :telemetry.attach_many(
        handler,
        events,
        fn [:exagent, :model, type, :stop], measurements, meta, _ ->
          if meta.agent == name, do: send(owner, {type, meta, measurements})
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler) end)
  end

  defp assert_projection(result, status, quality, full_cost, subtotal) do
    assert result.usage_status == status
    assert result.cost_status == cost_status(full_cost)
    assert result.cost_cents == full_cost

    if result.usage do
      assert result.usage.accounting["quality"] == accounting_quality(quality)
      assert result.usage.accounting["cost"]["subtotal_cents"] == subtotal
    end
  end

  defp cost_status(cost) when is_number(cost), do: :known
  defp cost_status(_), do: :unknown

  defp accounting_quality(nil), do: "unknown"
  defp accounting_quality(quality), do: quality

  defp job_result(nil), do: {:ok, "done"}
  defp job_result(report), do: {:ok, "done", report}

  defp assert_observed(run_id, status, quality, full_cost, subtotal) do
    for type <- [:request, :attempt] do
      assert_receive {^type, %{run_id: ^run_id} = meta, measurements}
      assert meta.usage_status == status
      assert meta.usage_quality == quality
      assert meta.cost_status == cost_status(full_cost)
      assert meta[:cost_cents] == full_cost
      assert meta[:cost_subtotal_cents] == if(is_nil(full_cost), do: subtotal)

      if status == :unknown do
        refute Map.has_key?(measurements, :input_tokens)
        refute Map.has_key?(measurements, :output_tokens)
      end
    end
  end
end
