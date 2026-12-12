defmodule ExAgent.SequenceRunTest do
  use ExUnit.Case, async: false
  alias ExAgent.Coordination.Composition
  alias ExAgent.Continuation.Record, as: ContinuationRecord
  alias ExAgent.{Continuation, Message, Output, RunError, Store, UsageLimits}
  alias ExAgent.Message.{Part, Usage}
  require Record
  Record.defrecordp(:span, Record.extract(:span, from_lib: "opentelemetry/include/otel_span.hrl"))

  defmodule Processor do
    def on_start(_, span, _), do: span

    def on_end(span, owner) do
      send(owner, {:closed_span, span})
      true
    end

    def force_flush(_), do: :ok
  end

  defmodule OmittedOutput do
    use Ecto.Schema
    @primary_key false
    embedded_schema do
      field(:count, :integer)
    end
  end

  defmodule Brief do
    use ExAgent.Capability
    def instructions(_cap, _ctx), do: "Capability brief."
  end

  defmodule Observe do
    use ExAgent.Capability
    defstruct [:owner]

    def before_model_request(cap, req, _ctx) do
      send(cap.owner, {:observed, req.step})
      {:ok, req}
    end
  end

  defmodule FaultStore do
    def capabilities(_), do: %{continuation: :atomic, durability: :ephemeral}
    def load_record(c, key), do: Store.ETS.load_record(c.table, key)
    def scan_records(c, ns, query), do: Store.ETS.scan_records(c.table, ns, query)

    def transition(c, key, revision, command) do
      current = command["operation"]

      fault =
        Agent.get_and_update(c.fault, fn
          {^current, mode} -> {mode, nil}
          other -> {nil, other}
        end)

      result =
        if fault == :before,
          do: {:error, :before_commit},
          else: Store.ETS.transition(c.table, key, revision, command)

      if fault == :hold do
        send(c.owner, {:held_input, self()})

        receive do
          :release_input -> :ok
        end
      end

      if fault == :after, do: {:error, :lost_ack}, else: result
    end
  end

  setup do
    start_supervised!({Store.ETS, name: __MODULE__})
    store = Store.scoped({Store.ETS, __MODULE__}, "sequence-api")
    owner = self()

    steps =
      for id <- ["A", "B", "C"] do
        %{
          id: id,
          agent:
            ExAgent.new(
              model: %ExAgent.Models.Test{
                usage: %Usage{input_tokens: 1, output_tokens: 1},
                script: [
                  fn _, _ ->
                    {:ok, record} = Store.load_record(store, :agent, "run")
                    send(owner, {:io, id, record})
                    id <> " output"
                  end
                ]
              }
            ),
          definition: %{id: "leaf", version: "1"},
          policy: %{id: "policy", version: "1"},
          model_ref: %{id: "model", version: "1"},
          output_ref: %{id: "output", version: "1"},
          model_codec: %{
            dump: fn m -> {:ok, %{"index" => m.index}} end,
            load: fn _, _ -> raise "completed projection cannot load" end
          }
        }
      end

    definition = Composition.new(id: "sequence", version: "1", steps: steps)

    config = %{
      store: store,
      id: "run",
      policy: %{"id" => "policy", "version" => "1"},
      durability: :ephemeral,
      expires_at: nil,
      lease_ms: 60_000,
      active_time_limit_ms: 60_000,
      on_writer: fn writer ->
        send(owner, {:writer, writer})
        :ok
      end
    }

    %{definition: definition, config: config, store: store}
  end

  test "API runs three leaves, returns confirmed portable result and closes owned runtime", c do
    assert {:ok, result} = Composition.run(c.definition, "initial", continuation: c.config)
    assert result.status == :succeeded
    assert result.output == "C output"
    assert %ExAgent.Coordination.Result{} = result

    assert Enum.sort(Map.keys(Map.from_struct(result))) ==
             Enum.sort(
               ~w(status output output_omitted steps run_id root_run_id usage usage_status request_count tool_calls cost_cents cost_status continuation continuation_checkpoint max_checkpoint_bytes continuation_retention historical_uncertainty effect_attempts attempt_id error_step_id error_phase)a
             )

    assert Enum.sort(Map.keys(hd(result.steps))) ==
             Enum.sort(
               ~w(id index run_id status input output output_name output_omitted error messages)a
             )

    assert Enum.all?(result.steps, &is_nil(&1.output_name))

    assert result.request_count == 3 and result.tool_calls == 0
    assert Enum.map(result.steps, & &1.input) == ["initial", "A output", "B output"]
    assert Enum.all?(result.steps, &(&1.status == :succeeded and length(&1.messages) == 2))
    assert_receive {:writer, writer}
    refute Process.alive?(writer)
    for id <- ["A", "B", "C"], do: assert_receive({:io, ^id, _})
    assert {:ok, record} = Store.load_record(c.store, :agent, "run")
    assert :ok = ContinuationRecord.validate(record, {"sequence-api", :agent, "run"})
    restore_config = Map.put(c.config, :definition, %{"id" => "sequence", "version" => "1"})

    assert {:ok, inspected} =
             Composition.resume(c.definition, result.continuation, continuation: restore_config)

    assert inspected == result
    refute_receive {:io, _, _}
    refute_receive {:writer, _}
  end

  test "mapped step inputs are detached from mapper and record buffers", c do
    sequence =
      map_second(c.definition, fn _, _ ->
        {:ok, binary_part(:binary.copy("a", 2_200_000), 100, 110)}
      end)

    assert {:ok, result} = Composition.run(sequence, "initial", continuation: c.config)

    assert {:ok, inspected} =
             Composition.resume(sequence, result.continuation, continuation: c.config)

    assert inspected == result

    for %{steps: [_, mapped, _]} <- [result, inspected] do
      assert mapped.input == String.duplicate("a", 110)
      assert :binary.referenced_byte_size(mapped.input) == byte_size(mapped.input)
    end
  end

  @tag :tmp_dir
  test "completed public result equals fresh VM inspection from JSON with all callbacks forbidden",
       c do
    assert {:ok, result} = Composition.run(c.definition, "initial", continuation: c.config)
    {:ok, record} = Store.load_record(c.store, :agent, "run")

    path =
      Path.join(c.tmp_dir, "sequence-api-vm-#{System.unique_integer([:positive])}.json")

    File.write!(path, Jason.encode!(%{record: record, result: result}))
    on_exit(fn -> File.rm(path) end)
    paths = Path.wildcard(Path.join([Mix.Project.build_path(), "lib", "*", "ebin"]))

    args =
      ["--erl", "+S 2:2"] ++
        Enum.flat_map(paths, &["-pa", &1]) ++ ["test/support/sequence_run_vm.exs", path]

    {output, status} = System.cmd(System.find_executable("elixir"), args, stderr_to_stdout: true)
    assert status == 0, output
    assert output =~ "SEQUENCE_API_VM exact completed projection, no callbacks"
  end

  test "mapping receives committed portable prefix and failure leaves successors not started",
       c do
    owner = self()

    steps =
      Enum.map(c.definition.steps, fn
        %{id: "B"} = step ->
          Map.merge(step, %{
            input_version: "1",
            input: fn initial, outputs ->
              send(owner, {:mapping, initial, outputs})
              {:error, :no_input}
            end
          })

        step ->
          step
      end)

    definition = Composition.new(id: "sequence", version: "1", steps: steps)

    assert {:error, %RunError{reason: {:callback_failed, :mapping, :no_input}, partial: result}} =
             Composition.run(definition, "initial", continuation: c.config)

    assert result.error_phase == :mapping and result.error_step_id == "B"
    assert result.status == :failed and is_nil(result.output)
    assert Enum.map(result.steps, & &1.status) == [:succeeded, :not_started, :not_started]
    assert result.request_count == 1
    assert_receive {:mapping, "initial", %{"A" => "A output"}}
    assert_receive {:writer, writer}
    refute Process.alive?(writer)
    assert {:ok, record} = Store.load_record(c.store, :agent, "run")
    assert record["execution"]["state"] == "claimed"
    assert record["execution"]["progress"]["runtime"]["cursor"] == "between_steps"
    refute_receive {:io, "B", _}
  end

  test "strict options reject injection, duplicates, unknown IDs and derived contradictions before IO",
       c do
    bad = [
      [continuation: c.config, unknown: true],
      [continuation: c.config, continuation: c.config],
      [continuation: c.config, step_options: %{"missing" => []}],
      [continuation: c.config, step_options: %{"B" => [run_id: "injected"]}],
      [continuation: c.config, step_options: %{"B" => [deadline: 1, deadline: 2]}],
      [continuation: c.config, root_options: [execution_scope: self()]]
    ]

    for opts <- bad do
      assert_raise ArgumentError, fn -> Composition.run(c.definition, "initial", opts) end
    end

    bad_config = [
      [],
      [continuation: nil],
      [continuation: Map.put(c.config, :kind, :leaf)],
      [continuation: Map.put(c.config, :definition, %{"id" => "wrong", "version" => "1"})]
    ]

    for opts <- bad_config do
      assert {:error, %RunError{partial: %{error_phase: :open, run_id: nil, output: nil}}} =
               Composition.run(c.definition, "initial", opts)
    end

    refute_receive {:writer, _}
    refute_receive {:io, _, _}
  end

  test "invalid retention in a later step rejects the sequence before the first request", c do
    for options <- [[max_payload_bytes: 0], [max_history_bytes: nil]] do
      assert_raise ArgumentError, fn ->
        Composition.run(c.definition, "initial",
          continuation: c.config,
          step_options: %{"B" => options}
        )
      end

      assert {:error, :not_found} = Store.load_record(c.store, :agent, "run")
      refute_received {:io, _, _}
    end
  end

  test "a later step's malformed usage limits reject before dispatch, while zero stops that step",
       c do
    [a, b, last] = c.definition.steps

    definition = fn limits ->
      %{c.definition | steps: [a, %{b | agent: %{b.agent | usage_limits: limits}}, last]}
    end

    for limits <- [
          %UsageLimits{request_limit: -1},
          %UsageLimits{accounting: :unknown},
          false,
          Map.delete(%UsageLimits{}, :request_limit),
          Map.put(%UsageLimits{}, :extra, 1)
        ] do
      assert_raise ArgumentError, fn ->
        Composition.run(definition.(limits), "initial", continuation: c.config)
      end

      assert {:error, :not_found} = Store.load_record(c.store, :agent, "run")
      refute_received {:io, _, _}
    end

    assert {:error,
            %RunError{
              reason: {:usage_limit_exceeded, :requests, 0},
              partial: %{request_count: 1}
            }} =
             Composition.run(definition.(%UsageLimits{request_limit: 0}), "initial",
               continuation: c.config
             )

    assert_received {:io, "A", _}
    refute_received {:io, "B", _}
  end

  test "root quota stops successor and keeps confirmed totals without a fictitious terminal", c do
    owner = self()

    steps =
      Enum.map(c.definition.steps, fn
        %{id: "B"} = step ->
          Map.merge(step, %{
            input_version: "1",
            input: fn _, _ ->
              send(owner, :unexpected_mapping)
              {:ok, "input"}
            end
          })

        step ->
          step
      end)

    definition = Composition.new(id: "sequence", version: "1", steps: steps)

    assert {:error, %RunError{reason: {:usage_limit_exceeded, :requests, 1}, partial: result}} =
             Composition.run(definition, "initial",
               continuation: c.config,
               root_options: [usage_limits: %ExAgent.UsageLimits{request_limit: 1}]
             )

    assert result.request_count == 1
    assert result.error_step_id == "B"
    assert result.error_phase == :prepare
    assert Enum.map(result.steps, & &1.status) == [:succeeded, :not_started, :not_started]
    assert_receive {:writer, writer}
    refute Process.alive?(writer)
    refute_receive {:io, "B", _}
    refute_receive :unexpected_mapping
  end

  for mode <- [:text, :typed, :tools] do
    @tag mode: mode
    test "#{mode}: public API preserves portable mapping and fresh history", c do
      owner = self()
      mode = c.mode

      steps =
        Enum.map(c.definition.steps, fn step ->
          tool =
            ExAgent.Tool.new(
              name: "effect",
              parameters_json_schema: %{"type" => "object"},
              call: fn _, _ ->
                send(owner, {:effect, step.id})
                {:ok, "done"}
              end
            )

          call = %ExAgent.Message.Part.ToolCall{
            tool_name: if(mode == :typed, do: "final_result", else: "effect"),
            tool_call_id: "reused",
            args: if(mode == :typed, do: %{"count" => 7}, else: %{})
          }

          script =
            case mode do
              :text -> ["text"]
              :typed -> [{:tool_calls, [call]}]
              :tools -> [{:tool_calls, [call]}, "text"]
            end

          agent =
            ExAgent.new(
              model: %ExAgent.Models.Test{
                script: script,
                usage: %Usage{input_tokens: 1, output_tokens: 1}
              },
              tools: if(mode == :tools, do: [tool], else: []),
              output:
                if(mode == :typed, do: ExAgent.ContinuationNativeFixture.CountOutput, else: :text)
            )

          step = %{step | agent: agent}

          if step.id == "B",
            do:
              Map.merge(step, %{
                input_version: "1",
                input: fn initial, outputs ->
                  send(owner, {:mapped, initial, outputs})
                  {:ok, nil}
                end
              }),
            else: step
        end)

      definition = Composition.new(id: "sequence", version: "1", steps: steps)
      assert {:ok, result} = Composition.run(definition, "initial", continuation: c.config)
      expected = if mode == :typed, do: %{"count" => 7}, else: "text"
      assert result.output == expected
      assert_receive {:mapped, "initial", %{"A" => ^expected}}
      assert Enum.at(result.steps, 1).input == nil
      assert Enum.at(result.steps, 2).input == expected
      assert result.request_count == if(mode == :tools, do: 6, else: 3)
      assert result.usage.input_tokens == result.request_count
      assert result.usage.output_tokens == result.request_count

      if mode == :tools do
        assert result.tool_calls == 3
        for id <- ["A", "B", "C"], do: assert_receive({:effect, ^id})
      end
    end
  end

  for operation <- ["step_output", "step_input", "begin_effect"], mode <- [:before, :after] do
    test "#{operation} #{mode}: only ACKed state is projected and token retry performs no IO",
         c do
      operation = unquote(operation)
      mode = unquote(mode)
      fault = start_supervised!({Agent, fn -> {operation, mode} end})
      store = Store.scoped({FaultStore, %{table: __MODULE__, fault: fault}}, "sequence-api")
      config = %{c.config | store: store}

      assert {:error, %RunError{partial: result}} =
               Composition.run(c.definition, "initial", continuation: config)

      assert is_map(result.continuation_checkpoint)
      assert result.error_phase == :checkpoint
      assert result.status == :failed and result.output == nil
      assert result.usage_status == :partial
      assert Enum.at(result.steps, 1).status == :not_started
      assert_receive {:writer, writer}
      refute Process.alive?(writer)

      assert {:ok, _} =
               ExAgent.Continuation.retry_checkpoint(store, result.continuation_checkpoint)

      assert {:ok, _} =
               ExAgent.Continuation.retry_checkpoint(store, result.continuation_checkpoint)

      refute_receive {:io, "B", _}
      if operation != "step_output", do: refute_receive({:io, "A", _})
    end
  end

  for {cursor, fault, confirmed_requests} <- [
        {"empty", {"step_input", :before}, 0},
        {"between_steps", {"step_output", :after}, 1}
      ] do
    test "frame 10 resumes at #{cursor} after recovery without replaying completed steps", c do
      owner = self()
      fault = start_supervised!({Agent, fn -> unquote(Macro.escape(fault)) end})
      store = Store.scoped({FaultStore, %{table: __MODULE__, fault: fault}}, "sequence-api")
      config = %{c.config | store: store, lease_ms: 1_500, active_time_limit_ms: nil}

      [a, b, c_step] =
        for step <- c.definition.steps do
          put_in(step.agent.model.label, step.id)
        end

      b =
        Map.merge(b, %{
          input_version: "1",
          input: fn initial, outputs ->
            send(owner, {:mapped, initial, outputs})
            Map.fetch(outputs, "A")
          end
        })

      definition = Composition.new(id: "sequence", version: "1", steps: [a, b, c_step])

      assert {:error, %RunError{partial: %{continuation_checkpoint: %{}}}} =
               Composition.run(definition, "initial",
                 continuation: config,
                 root_options: [
                   usage_limits: %UsageLimits{request_limit: 3},
                   estimate_cost: fn _, _ -> 1 end
                 ]
               )

      assert {:ok, %{status: :claimed, record: saved}} =
               Continuation.get(store, config.id, diagnostics: true)

      assert %{"frame_version" => 10, "cursor" => unquote(cursor)} = frame(saved)

      {confirmed, remaining} = Enum.split(~w(A B C), unquote(confirmed_requests))
      for id <- confirmed, do: assert_received({:io, ^id, _})
      refute_received {:io, _, _}
      refute_received {:mapped, _, _}

      lease = saved["execution"]["lease_until"]
      Process.sleep(max(0, lease - System.system_time(:millisecond) + 1))

      assert {:ok, %{record: ready}} =
               Continuation.recover(store, config.id,
                 record_id: saved["record_id"],
                 revision: saved["revision"],
                 operation_id: "recover-prefix",
                 actor: :host,
                 authorize: fn :host, :recover, _ -> {:ok, "host"} end,
                 diagnostics: true
               )

      assert ready["execution"]["state"] == "ready"
      assert frame(ready) == frame(saved)
      reference = ContinuationRecord.runtime_reference(ready, config.id)

      assert {:ok, result} =
               Composition.resume(definition, reference,
                 continuation: config,
                 root_options: [
                   estimate_cost: fn model, _ ->
                     send(owner, {:priced, model.label})
                     2
                   end
                 ]
               )

      assert result.status == :succeeded and result.output == "C output"
      assert result.run_id == saved["execution"]["run_id"]
      assert result.attempt_id != saved["execution"]["attempt_id"]
      assert result.request_count == 3
      assert result.usage.input_tokens == 3 and result.usage.output_tokens == 3
      assert result.cost_cents == 6 - unquote(confirmed_requests)

      assert_received {:mapped, "initial", %{"A" => "A output"}}
      refute_received {:mapped, _, _}
      for id <- remaining, do: assert_received({:io, ^id, _})
      refute_received {:io, _, _}
      for id <- confirmed, do: refute_received({:priced, ^id})

      assert {:ok, %{status: :completed, record: completed}} =
               Continuation.get(store, config.id, diagnostics: true)

      prefix = frame(saved)["children"]
      assert Map.take(frame(completed)["children"], Map.keys(prefix)) == prefix
    end
  end

  for {second_price, total, known} <- [{0.02, 4.0, 4.0}, {nil, nil, 2.0}] do
    test "completed sequence with partial tokens and second price #{inspect(second_price)}", c do
      usages = [
        Usage.normalized(%{input_tokens: 3, total_cost: 0.02}),
        Usage.normalized(%{input_tokens: 0, output_tokens: 2, total_cost: unquote(second_price)})
      ]

      steps =
        Enum.zip_with(c.definition.steps, usages, fn step, usage ->
          response =
            Message.new_response([%Part.Text{content: step.id}],
              usage: usage,
              finish_reason: :stop
            )

          %{step | agent: ExAgent.new(model: %ExAgent.Models.Test{script: [response]})}
        end)

      definition = Composition.new(id: "sequence", version: "1", steps: steps)
      assert {:ok, result} = Composition.run(definition, "root", continuation: c.config)
      assert result.output == "B" and result.request_count == 2
      assert result.usage_status == :partial

      assert %{"input" => "available", "output" => "partial"} =
               result.usage.accounting["availability"]

      assert result.cost_cents == unquote(total)
      assert result.cost_status == unquote(if total, do: :known, else: :unknown)
      assert result.usage.accounting["cost"]["subtotal_cents"] == unquote(known)

      {:ok, saved} = Store.load_record(c.store, :agent, c.config.id)
      resume = fn reference, opts -> Composition.resume(definition, reference, opts) end
      cases = [ExAgent.Eval.Case.new("completed sequence", result.continuation)]
      report = ExAgent.Eval.run(resume, cases, run_opts: [continuation: c.config])
      assert [%{passed: false, output: "B", requests: 2, run_status: :succeeded}] = report.results
      assert report.summary.grading_coverage == %{scored: 0, total: 1}
      assert report.summary.token_coverage == %{input: :complete, output: :partial}
      assert report.summary.cost_cents == unquote(total)
      assert report.summary.known_cost_cents == unquote(known)
      assert {:ok, ^saved} = Store.load_record(c.store, :agent, c.config.id)
    end
  end

  for budget <- [5, 6] do
    test "preparation uses the partial cost subtotal with a budget of #{budget} cents", c do
      owner = self()
      [a, b, _] = c.definition.steps
      leaf_limits = %UsageLimits{accounting: :estimated}

      model = %ExAgent.Models.Test{
        label: "priced",
        script: [
          fn ->
            send(owner, {:io, "A", :partial})

            Message.new_response([%Part.Text{content: "A output"}],
              usage: Usage.partial(%Usage{input_tokens: 1, output_tokens: 1}),
              finish_reason: :stop
            )
          end
        ]
      }

      a = %{a | agent: %{a.agent | model: model, usage_limits: leaf_limits}}

      b =
        Map.merge(%{b | agent: %{b.agent | usage_limits: leaf_limits}}, %{
          input_version: "1",
          input: fn _, %{"A" => output} ->
            send(owner, {:mapped, output})
            {:ok, output}
          end
        })

      definition = Composition.new(id: "sequence", version: "1", steps: [a, b])
      budget = unquote(budget)
      limits = %{leaf_limits | request_limit: 2, max_budget_cents: budget}

      outcome =
        Composition.run(definition, "initial",
          continuation: c.config,
          root_options: [
            usage_limits: limits,
            estimate_cost: fn model, _ -> if model.label == "priced", do: 5, else: 0 end
          ]
        )

      assert_received {:io, "A", :partial}

      result =
        if budget == 5 do
          assert {:error,
                  %RunError{
                    reason: {:usage_limit_exceeded, :budget_cents, 5},
                    partial:
                      %{error_phase: :prepare, error_step_id: "B", request_count: 1} = result
                  }} = outcome

          refute_received {:mapped, _}
          refute_received {:io, "B", _}
          assert {:ok, record} = Store.load_record(c.store, :agent, c.config.id)
          assert frame(record)["cursor"] == "between_steps"
          assert [%{"link" => %{"step_id" => "A"}}] = Map.values(frame(record)["children"])
          result
        else
          assert {:ok, %{status: :succeeded, output: "B output", request_count: 2} = result} =
                   outcome

          assert_received {:mapped, "A output"}
          assert_received {:io, "B", _}
          result
        end

      assert result.cost_cents == nil

      assert %{"availability" => "partial", "subtotal_cents" => 5} =
               result.usage.accounting["cost"]

      refute_received {:mapped, _}
      refute_received {:io, _, _}
    end
  end

  test "preparation failure on B reports committed A and no B attachment", c do
    assert {:error, %RunError{partial: result}} =
             Composition.run(c.definition, "initial",
               continuation: c.config,
               step_options: %{"B" => [max_history_bytes: 1]}
             )

    assert result.error_phase == :prepare and result.error_step_id == "B"
    assert Enum.map(result.steps, & &1.status) == [:succeeded, :not_started, :not_started]
    refute_receive {:io, "B", _}
  end

  test "a step capability that rewrites its durable request fails before the intent", c do
    owner = self()

    with_agent = fn agent ->
      [a | rest] = c.definition.steps

      definition =
        Composition.new(id: "sequence", version: "1", steps: [%{a | agent: agent} | rest])

      definition
    end

    observed =
      ExAgent.new(
        model: %ExAgent.Models.Test{script: ["A output"]},
        capabilities: [%Observe{owner: owner}]
      )

    assert {:ok, %{status: :succeeded}} =
             Composition.run(with_agent.(observed), "initial", continuation: c.config)

    assert_received {:observed, 1}

    deploy =
      ExAgent.Tool.new(
        name: "deploy",
        takes_ctx: false,
        call: fn _ ->
          send(owner, :deployed)
          "ok"
        end
      )

    call = fn name, id, args ->
      {:tool_calls, [%Part.ToolCall{tool_name: name, tool_call_id: id, args: args}]}
    end

    projected = fn _, _ ->
      send(owner, :projected_io)
      "A output"
    end

    cases = [
      {"projection",
       ExAgent.new(model: %ExAgent.Models.Test{script: [projected]}, capabilities: [Brief]),
       :composition_request_projection, 0},
      {"change",
       ExAgent.new(
         model: %ExAgent.Models.Test{
           script: [
             call.("search_tools", "s1", %{"query" => "deploy"}),
             call.("deploy", "d1", %{}),
             "A output"
           ]
         },
         capabilities: [ExAgent.Tool.Search.new(deferred: [deploy])]
       ), :composition_request_change, 1}
    ]

    for {id, agent, reason, requests} <- cases do
      assert {:error, %RunError{reason: {:unsupported, ^reason}, partial: result}} =
               Composition.run(with_agent.(agent), "initial", continuation: %{c.config | id: id})

      assert result.error_step_id == "A" and result.request_count == requests
      # Same record as any other pre-IO failure: no intent for the refused request.
      {:ok, record} = Store.load_record(c.store, :agent, id)
      assert record["execution"]["state"] == "claimed"

      models =
        for {_, %{"intent" => %{"kind" => "model"}}} <- record["execution"]["effects"], do: 1

      assert length(models) == requests
    end

    refute_received :projected_io
    refute_received :deployed
  end

  test "oversized mapping input fails between steps with A intact", c do
    steps =
      Enum.map(c.definition.steps, fn
        %{id: "B"} = step ->
          Map.merge(step, %{
            input_version: "1",
            input: fn _, _ ->
              {:ok, String.duplicate("x", 8_388_609)}
            end
          })

        step ->
          step
      end)

    definition = Composition.new(id: "sequence", version: "1", steps: steps)

    assert {:error, %RunError{partial: result}} =
             Composition.run(definition, "initial", continuation: c.config)

    assert result.error_phase == :mapping and result.error_step_id == "B"
    assert Enum.map(result.steps, & &1.status) == [:succeeded, :not_started, :not_started]
    refute_receive {:io, "B", _}
  end

  defp map_second(definition, mapper) do
    steps =
      List.update_at(definition.steps, 1, &Map.merge(&1, %{input_version: "1", input: mapper}))

    Composition.new(id: definition.id, version: definition.version, steps: steps)
  end

  test "an expired step cannot call its input mapper", c do
    owner = self()

    sequence =
      map_second(c.definition, fn _, _ ->
        send(owner, :mapped_after_expiry)
        {:ok, "late"}
      end)

    assert {:error, %RunError{reason: :deadline_exceeded, partial: result}} =
             Composition.run(sequence, "initial",
               continuation: c.config,
               step_options: %{"B" => [deadline: System.monotonic_time(:millisecond) - 1]}
             )

    assert Enum.map(result.steps, & &1.status) == [:succeeded, :not_started, :not_started]
    refute_received :mapped_after_expiry
    refute_received {:io, "B", _}
  end

  test "a late mapper cannot issue a ticket for a different revision or a closed claim" do
    alias ExAgent.Continuation.Writer.Workflow

    for {revision, status} <- [{8, "claimed"}, {7, "cancelled"}] do
      ref = make_ref()
      target = %{revision: 7, deadline: nil}
      callback = %{from: {self(), ref}, target: target, timer: nil}
      record = %{"revision" => revision, "execution" => %{"state" => status}}
      state = %{record: record, lease: nil, step_ticket: nil, workflow_callback: callback}

      assert Workflow.finish_callback(state, {:ok, "old input"}) == %{
               state
               | workflow_callback: nil
             }

      assert_received {^ref, {:error, :composition_step_unavailable}}
    end
  end

  @tag :wall_clock
  test "the Writer keeps renewing its lease while a pure mapper is working", c do
    owner = self()

    sequence =
      map_second(c.definition, fn _, outputs ->
        send(owner, {:hold, self()})
        receive do: (:proceed -> {:ok, outputs["A"]})
      end)

    config = %{c.config | lease_ms: 1_000}
    task = Task.async(fn -> Composition.run(sequence, "initial", continuation: config) end)
    assert_receive {:writer, writer}, 2_000
    assert_receive {:hold, mapper}, 2_000
    {:ok, before} = Store.load_record(c.store, :agent, "run")

    try do
      # A cancelled timer from an earlier step may still be in the mailbox.
      send(writer, {:timeout, make_ref(), :workflow_callback})
      assert {:ok, _} = GenServer.call(writer, :attempt_deadline, 500)
      assert Process.alive?(mapper)

      assert Enum.any?(1..150, fn _ ->
               Process.sleep(10)
               {:ok, after_renewal} = Store.load_record(c.store, :agent, "run")
               assert after_renewal["revision"] == before["revision"]
               after_renewal["execution"]["lease_until"] > before["execution"]["lease_until"]
             end)
    after
      send(mapper, :proceed)
    end

    assert {:ok, %{status: :succeeded}} = Task.await(task)
    assert_received {:io, "B", _}
    refute_received {:io, "B", _}
  end

  @tag :wall_clock
  test "a blocked mapper stops on the step deadline and keeps the confirmed prefix", c do
    owner = self()

    sequence =
      map_second(c.definition, fn _, _ ->
        send(owner, {:hold, self()})
        receive do: (:proceed -> {:ok, "too late"})
      end)

    deadline = System.monotonic_time(:millisecond) + 600

    task =
      Task.async(fn ->
        Composition.run(sequence, "initial",
          continuation: c.config,
          step_options: %{"B" => [deadline: deadline]}
        )
      end)

    assert_receive {:hold, mapper}, 1_000
    ref = Process.monitor(mapper)

    try do
      assert_receive {:DOWN, ^ref, :process, ^mapper, _}, 2_000
      assert {:error, %RunError{reason: :deadline_exceeded, partial: result}} = Task.await(task)
      assert result.error_step_id == "B" and result.error_phase == :prepare
      assert Enum.map(result.steps, & &1.status) == [:succeeded, :not_started, :not_started]
      assert result.request_count == 1
      refute_received {:io, "B", _}
    after
      send(mapper, :proceed)
    end
  end

  test "losing a mapper leaves the previous result intact without admitting B", c do
    sequence = map_second(c.definition, fn _, _ -> Process.exit(self(), :kill) end)

    assert {:error,
            %RunError{reason: {:callback_failed, :mapping, :worker_exit}, partial: result}} =
             Composition.run(sequence, "initial", continuation: c.config)

    assert result.error_phase == :mapping
    assert result.request_count == 1
    assert Enum.map(result.steps, & &1.status) == [:succeeded, :not_started, :not_started]
    refute_received {:io, "B", _}
  end

  @tag :wall_clock
  test "a cancelled sequence stops its mapper when the lease is lost", c do
    owner = self()

    sequence =
      map_second(c.definition, fn _, _ ->
        send(owner, {:hold, self()})
        receive do: (:proceed -> {:ok, "cancelled"})
      end)

    config = %{c.config | lease_ms: 1_000}
    task = Task.async(fn -> Composition.run(sequence, "initial", continuation: config) end)
    assert_receive {:hold, mapper}, 2_000
    ref = Process.monitor(mapper)

    try do
      {:ok, before} = Store.load_record(c.store, :agent, "run")

      assert {:ok, %{status: :cancelled, revision: revision}} =
               Continuation.decide(c.store, "run", :cancel,
                 record_id: before["record_id"],
                 revision: before["revision"],
                 operation_id: "cancel-mapper",
                 actor: "host",
                 authorize: fn actor, _, _ -> {:ok, actor} end
               )

      assert_receive {:DOWN, ^ref, :process, ^mapper, _}, 2_000
      assert {:error, %RunError{reason: :cancelled, partial: result}} = Task.await(task)
      assert result.continuation.revision == revision
      assert Enum.map(result.steps, & &1.status) == [:succeeded, :not_started, :not_started]
      assert result.request_count == 1
      refute_received {:io, "B", _}
    after
      send(mapper, :proceed)
    end
  end

  test "late mapping cannot reset the root deadline or attach B", c do
    owner = self()
    deadline = System.monotonic_time(:millisecond) + 1_500

    steps =
      Enum.map(c.definition.steps, fn
        %{id: "B"} = step ->
          Map.merge(step, %{
            input_version: "1",
            input: fn _, _ ->
              send(owner, {:deadline_mapping, self()})

              receive do
                :return_input -> {:ok, "late"}
              end
            end
          })

        step ->
          step
      end)

    definition = Composition.new(id: "sequence", version: "1", steps: steps)

    task =
      Task.async(fn ->
        Composition.run(definition, "initial",
          continuation: c.config,
          root_options: [deadline: deadline]
        )
      end)

    assert_receive {:deadline_mapping, mapper}, 1_000

    Process.send_after(
      self(),
      :deadline_reached,
      max(0, deadline - System.monotonic_time(:millisecond))
    )

    assert_receive :deadline_reached, 2_000
    assert System.monotonic_time(:millisecond) >= deadline
    send(mapper, :return_input)
    assert {:error, %RunError{reason: :deadline_exceeded, partial: result}} = Task.await(task)
    assert result.error_step_id == "B" and result.error_phase == :prepare
    assert Enum.map(result.steps, & &1.status) == [:succeeded, :not_started, :not_started]
    refute_receive {:io, "B", _}
  end

  test "deadline exhausted after A ACK rejects preparation before B mapping", c do
    owner = self()
    deadline = System.monotonic_time(:millisecond) + 1_500
    fault = start_supervised!({Agent, fn -> {"step_output", :hold} end})

    store =
      Store.scoped({FaultStore, %{table: __MODULE__, fault: fault, owner: owner}}, "sequence-api")

    steps =
      Enum.map(c.definition.steps, fn
        %{id: "B"} = step ->
          Map.merge(step, %{
            input_version: "1",
            input: fn _, _ ->
              send(owner, :unexpected_mapping)
              {:ok, "B"}
            end
          })

        step ->
          step
      end)

    definition = Composition.new(id: "sequence", version: "1", steps: steps)

    task =
      Task.async(fn ->
        Composition.run(definition, "initial",
          continuation: %{c.config | store: store},
          root_options: [deadline: deadline]
        )
      end)

    assert_receive {:held_input, writer}, 1_000
    {:ok, before} = Store.load_record(c.store, :agent, "run")
    assert before["execution"]["progress"]["runtime"]["cursor"] == "between_steps"

    Process.send_after(
      self(),
      :deadline_reached,
      max(0, deadline - System.monotonic_time(:millisecond))
    )

    assert_receive :deadline_reached, 2_000
    assert System.monotonic_time(:millisecond) >= deadline
    send(writer, :release_input)
    assert {:error, %RunError{reason: :deadline_exceeded, partial: result}} = Task.await(task)
    assert result.error_phase == :prepare and result.error_step_id == "B"
    assert Enum.map(result.steps, & &1.status) == [:succeeded, :not_started, :not_started]
    assert result.request_count == 1 and result.continuation_checkpoint == nil
    assert {:ok, ^before} = Store.load_record(c.store, :agent, "run")
    refute_receive :unexpected_mapping
    refute_receive {:io, "B", _}
  end

  for mapping_failure <- [:error, :raise, :invalid] do
    @tag mapping_failure: mapping_failure
    test "genuine mapping #{mapping_failure} stays bounded and is not admission", c do
      steps =
        Enum.map(c.definition.steps, fn
          %{id: "B"} = step ->
            Map.merge(step, %{
              input_version: "1",
              input: fn _, _ ->
                payload = String.duplicate("sensitive mapping payload", 10_000)

                case c.mapping_failure do
                  :error -> {:error, payload}
                  :raise -> raise payload
                  :invalid -> payload
                end
              end
            })

          step ->
            step
        end)

      definition = Composition.new(id: "sequence", version: "1", steps: steps)

      assert {:error, %RunError{reason: {:callback_failed, :mapping, _}, partial: result}} =
               Composition.run(definition, "initial", continuation: c.config)

      assert result.error_phase == :mapping and result.error_step_id == "B"
      assert Enum.map(result.steps, & &1.status) == [:succeeded, :not_started, :not_started]
      assert result.continuation_checkpoint == nil
      refute_receive {:io, "B", _}
    end
  end

  test "rejected tool accounting in B preserves confirmed subtotal as partial", c do
    owner = self()

    tool =
      ExAgent.Tool.new(
        name: "effect",
        parameters_json_schema: %{"type" => "object"},
        call: fn _, _ ->
          send(owner, :effect)
          {:ok, "done", %ExAgent.Message.Usage{input_tokens: -1, output_tokens: 2}}
        end
      )

    steps =
      Enum.map(c.definition.steps, fn
        %{id: "B"} = step ->
          %{
            step
            | agent:
                ExAgent.new(
                  tools: [tool],
                  model: %ExAgent.Models.Test{
                    script: [
                      {:tool_calls,
                       [
                         %ExAgent.Message.Part.ToolCall{
                           tool_name: "effect",
                           tool_call_id: "same",
                           args: %{}
                         }
                       ]}
                    ]
                  }
                )
          }

        step ->
          step
      end)

    definition = Composition.new(id: "sequence", version: "1", steps: steps)

    assert {:error, %RunError{partial: result}} =
             Composition.run(definition, "initial", continuation: c.config)

    assert_receive :effect
    assert result.error_step_id == "B"
    assert result.usage_status == :partial and result.cost_status == :unknown
    assert result.request_count == 2 and result.tool_calls == 1
    assert Enum.map(result.steps, & &1.status) == [:succeeded, :cancelled, :not_started]
    {:ok, record} = Store.load_record(c.store, :agent, "run")
    projected = Composition.project(definition, record, c.config)
    assert projected.usage_status == :partial
    assert projected.usage.input_tokens == result.usage.input_tokens
    assert :ok = ContinuationRecord.validate(record, {"sequence-api", :agent, "run"})
    refute_receive {:io, "C", _}
  end

  test "C7 all-pending B pauses after ACK without callable or successor", c do
    owner = self()

    tool =
      ExAgent.Tool.new(
        name: "effect",
        parameters_json_schema: %{"type" => "object"},
        call: fn _, _ ->
          send(owner, :forbidden_effect)
          {:ok, "done"}
        end
      )

    steps =
      Enum.map(c.definition.steps, fn
        %{id: "B"} = step ->
          %{
            step
            | agent:
                ExAgent.new(
                  tools: [tool],
                  model: %ExAgent.Models.Test{
                    script: [
                      {:tool_calls,
                       [
                         %ExAgent.Message.Part.ToolCall{
                           tool_name: "effect",
                           tool_call_id: "ask",
                           args: %{}
                         }
                       ]}
                    ]
                  }
                )
          }

        step ->
          step
      end)

    definition = Composition.new(id: "sequence", version: "1", steps: steps)

    assert {:ok, result} =
             Composition.run(definition, "initial",
               continuation: c.config,
               root_options: [permissions: ExAgent.Permissions.new!(default: :ask)]
             )

    assert result.status == :paused and result.error_step_id == nil
    assert result.output == nil and result.continuation_checkpoint == nil
    assert Enum.map(result.steps, & &1.status) == [:succeeded, :paused, :not_started]
    {:ok, record} = Store.load_record(c.store, :agent, "run")
    assert record["execution"]["state"] == "pending"
    assert record["revision"] == result.continuation.revision
    refute_receive :forbidden_effect
    refute_receive {:io, "C", _}
  end

  test "a step without steps left is confirmed failed; an unknown model outcome keeps its claim",
       c do
    owner = self()

    tool =
      ExAgent.Tool.new(
        name: "effect",
        takes_ctx: false,
        parameters_json_schema: %{"type" => "object"},
        call: fn _ ->
          send(owner, :effect)
          {:ok, "raw"}
        end
      )

    call = &{:tool_calls, [%Part.ToolCall{tool_name: "effect", tool_call_id: &1, args: %{}}]}

    exhausted =
      ExAgent.new(model: %ExAgent.Models.Test{script: [call.("a"), call.("b")]}, tools: [tool])

    unknown = [call.("a"), fn _, _ -> raise "provider down" end]

    for {id, agent} <- [
          {"steps", %{exhausted | max_steps: 1}},
          {"model", ExAgent.new(model: %ExAgent.Models.Test{script: unknown}, tools: [tool])}
        ] do
      steps = List.update_at(c.definition.steps, 0, &%{&1 | agent: agent})
      definition = Composition.new(id: "sequence", version: "1", steps: steps)
      config = %{c.config | id: id}

      assert {:error, %RunError{reason: reason, partial: result}} =
               Composition.run(definition, "initial", continuation: config)

      assert_receive :effect
      refute_receive :effect
      assert result.error_step_id == "A" and result.error_phase == :execute
      {:ok, record} = Store.load_record(c.store, :agent, id)
      assert :ok = ContinuationRecord.validate(record, {"sequence-api", :agent, id})
      [first | _] = result.steps

      if id == "steps" do
        assert reason == {:max_steps_exceeded, 1} and first.status == :failed
        assert first.error == Continuation.ToolEvidence.steps_error10(1)
        assert record["execution"]["state"] == "failed"
        restore = Map.put(config, :definition, %{"id" => "sequence", "version" => "1"})

        assert {:error, %RunError{reason: {:workflow_failed, error}}} =
                 Composition.resume(definition, result.continuation, continuation: restore)

        assert error == first.error
      else
        # No terminal write without a certified cause; nothing is replayed.
        assert {:model_request_failed, _} = reason
        assert first.status == :running and record["execution"]["state"] == "claimed"
      end
    end
  end

  for mode <- [:before, :after] do
    test "retrying #{mode}-commit admission failure closes the sequence with one CAS", c do
      fault = start_supervised!({Agent, fn -> {"node_fail", unquote(mode)} end})
      store = Store.scoped({FaultStore, %{table: __MODULE__, fault: fault}}, "sequence-api")
      config = %{c.config | store: store}

      steps =
        List.update_at(
          c.definition.steps,
          0,
          &put_in(&1.agent.usage_limits, %UsageLimits{request_limit: 0})
        )

      d = Composition.new(id: "sequence", version: "1", steps: steps)

      assert {:error, %RunError{partial: partial}} =
               Composition.run(d, "input", continuation: config)

      assert partial.error_phase == :checkpoint
      assert [%{status: :running} | _] = partial.steps
      token = partial.continuation_checkpoint
      assert token["command"]["operation"] == "node_fail"
      assert {:ok, %{record: record}} = Continuation.retry_checkpoint(store, token)
      assert record["execution"]["state"] == "failed"

      assert {:ok, %{record: ^record, replayed: true}} =
               Continuation.retry_checkpoint(store, token)

      ref = %{partial.continuation | revision: record["revision"]}

      assert {:error, %RunError{reason: {:workflow_failed, error}}} =
               Composition.resume(d, ref, continuation: config)

      assert error["details"] == %{"reason" => "usage_limit_exceeded", "limit" => "request_limit"}
      refute_received {:io, _, _}
    end
  end

  test "a step's selected output-union branch is projected live and on reread", c do
    union = [Output.tool(ExAgent.CompositionOutputSuccessFixture.Output, name: "count"), :text]

    steps =
      Enum.map(c.definition.steps, fn
        %{id: "C"} = step ->
          %{
            step
            | agent:
                ExAgent.new(
                  output: union,
                  model: %ExAgent.Models.Test{
                    script: [
                      {:tool_calls,
                       [
                         %Part.ToolCall{
                           tool_name: "count",
                           tool_call_id: "c",
                           args: %{"count" => 2}
                         }
                       ]}
                    ]
                  }
                )
          }

        step ->
          step
      end)

    definition = Composition.new(id: "sequence", version: "1", steps: steps)
    assert {:ok, result} = Composition.run(definition, "initial", continuation: c.config)
    assert result.output == %{"count" => 2}
    assert Enum.map(result.steps, & &1.output_name) == [nil, nil, "count"]
    restore_config = Map.put(c.config, :definition, %{"id" => "sequence", "version" => "1"})

    assert {:ok, ^result} =
             Composition.resume(definition, result.continuation, continuation: restore_config)
  end

  test "omitted final output is an error although the durable cursor is completed", c do
    steps =
      Enum.map(c.definition.steps, fn
        %{id: "C"} = step ->
          %{
            step
            | agent:
                ExAgent.new(
                  output: OmittedOutput,
                  model: %ExAgent.Models.Test{
                    script: [
                      {:tool_calls,
                       [
                         %ExAgent.Message.Part.ToolCall{
                           tool_name: "final_result",
                           tool_call_id: "final",
                           args: %{"count" => 1}
                         }
                       ]}
                    ]
                  }
                )
          }

        step ->
          step
      end)

    definition = Composition.new(id: "sequence", version: "1", steps: steps)

    assert {:error, %RunError{partial: result}} =
             Composition.run(definition, "initial", continuation: c.config)

    assert result.output == nil and result.status == :failed
    assert result.error_step_id == "C"
    assert result.error_phase == :checkpoint
    assert Enum.all?(result.steps, &(&1.status == :succeeded))
    assert is_map(List.last(result.steps).output_omitted)
    {:ok, record} = Store.load_record(c.store, :agent, "run")
    assert record["execution"]["state"] == "completed"
    assert record["execution"]["progress"]["runtime"]["cursor"] == "completed"
  end

  test "open checkpoint failure still retains its exact token and closes Writer", c do
    fault = start_supervised!({Agent, fn -> {"claim", :after} end})
    store = Store.scoped({FaultStore, %{table: __MODULE__, fault: fault}}, "sequence-api")
    config = %{c.config | store: store}

    assert {:error, %RunError{partial: result}} =
             Composition.run(c.definition, "initial", continuation: config)

    assert result.error_phase == :checkpoint and result.error_step_id == nil
    assert result.continuation_checkpoint != nil
    assert is_integer(result.max_checkpoint_bytes)
    assert is_map(result.effect_attempts)
    assert Enum.all?(result.steps, &(&1.status == :not_started))
    assert_receive {:writer, writer}
    refute Process.alive?(writer)
    refute_receive {:io, _, _}
  end

  test "Writer loss during open returns an unknown confirmed prefix without a Store-only token",
       c do
    owner = self()
    fault = start_supervised!({Agent, fn -> {"claim", :hold} end})

    store =
      Store.scoped({FaultStore, %{table: __MODULE__, fault: fault, owner: owner}}, "sequence-api")

    {runner, monitor} =
      spawn_monitor(fn ->
        Process.flag(:trap_exit, true)

        send(
          owner,
          {:lost_result,
           Composition.run(c.definition, "initial", continuation: %{c.config | store: store})}
        )
      end)

    assert_receive {:held_input, writer}, 5_000
    {:ok, before} = Store.load_record(c.store, :agent, "run")
    ref = Process.monitor(writer)
    Process.exit(writer, :kill)
    assert_receive {:DOWN, ^ref, :process, ^writer, :killed}, 5_000

    assert_receive {:lost_result,
                    {:error, %RunError{reason: :continuation_owner_lost, partial: result}}},
                   5_000

    assert_receive {:DOWN, ^monitor, :process, ^runner, :normal}, 5_000
    assert result.error_phase == :open
    assert result.run_id == nil and result.continuation == nil
    assert result.continuation_checkpoint == nil and result.usage_status == :partial
    assert Enum.all?(result.steps, &(&1.status == :not_started))
    assert {:ok, ^before} = Store.load_record(c.store, :agent, "run")
    refute_receive {:io, _, _}
  end

  for read <- [:confirmed_record, :pending] do
    @tag lost_read: read
    test "Writer loss at #{read} never projects an error tuple or invents a token", c do
      owner = self()
      target = c.lost_read

      config = %{
        c.config
        | on_writer: fn writer ->
            # A sys debug barrier observes the real GenServer request before handling;
            # it neither changes replies nor replaces any admission/CAS invariant.
            :ok =
              :sys.install(
                writer,
                {fn state, event, _ ->
                   case event do
                     {:in, {:"$gen_call", _, ^target}}
                     when target == :confirmed_record or state == true ->
                       send(owner, {:read_barrier, self()})

                       receive do
                         :release_read -> :ok
                       end

                       state

                     {:in, {:"$gen_call", _, :confirmed_record}} ->
                       true

                     _ ->
                       state
                   end
                 end, false}
              )

            :ok
          end
      }

      {runner, monitor} =
        spawn_monitor(fn ->
          Process.flag(:trap_exit, true)

          send(
            owner,
            {:lost_result, Composition.run(c.definition, "initial", continuation: config)}
          )
        end)

      assert_receive {:read_barrier, writer}, 5_000
      {:ok, before} = Store.load_record(c.store, :agent, "run")
      assert before["execution"]["progress"]["runtime"]["cursor"] == "between_steps"
      ref = Process.monitor(writer)
      Process.exit(writer, :kill)
      assert_receive {:DOWN, ^ref, :process, ^writer, :killed}, 5_000

      assert_receive {:lost_result,
                      {:error, %RunError{reason: :continuation_owner_lost, partial: result}}},
                     5_000

      assert_receive {:DOWN, ^monitor, :process, ^runner, :normal}, 5_000
      assert result.error_phase == :execute and result.error_step_id == "A"
      assert result.continuation_checkpoint == nil and result.usage_status == :partial
      assert result.output == nil

      if target == :pending do
        assert Enum.map(result.steps, & &1.status) == [:succeeded, :not_started, :not_started]
        assert result.request_count == 1 and result.continuation.revision == before["revision"]
      else
        assert Enum.all?(result.steps, &(&1.status == :not_started))
        assert result.request_count == 0 and result.continuation.revision < before["revision"]
      end

      assert {:ok, ^before} = Store.load_record(c.store, :agent, "run")
      refute_receive {:io, "B", _}
    end
  end

  for stage <- [:mapping, :model] do
    @tag loss_stage: stage
    test "trapping caller preserves only previously received ACKs when Writer dies in B #{stage}",
         c do
      owner = self()

      barrier = fn ->
        send(owner, {:loss_barrier, self()})

        receive do
          :release_loss -> :ok
        end
      end

      steps =
        Enum.map(c.definition.steps, fn
          %{id: "A"} = step ->
            %{
              step
              | agent:
                  ExAgent.new(
                    model: %ExAgent.Models.Test{
                      script: [
                        fn _, _ ->
                          send(owner, {:first_model, self()})

                          receive do
                            :release_first -> "A output"
                          end
                        end
                      ]
                    }
                  )
            }

          %{id: "B"} = step ->
            if c.loss_stage == :mapping do
              Map.merge(step, %{
                input_version: "1",
                input: fn _, _ ->
                  barrier.()
                  {:ok, "B"}
                end
              })
            else
              %{
                step
                | agent:
                    ExAgent.new(
                      model: %ExAgent.Models.Test{
                        script: [
                          fn _, _ ->
                            barrier.()
                            "B"
                          end
                        ]
                      }
                    )
              }
            end

          step ->
            step
        end)

      definition = Composition.new(id: "sequence", version: "1", steps: steps)

      {runner, monitor} =
        spawn_monitor(fn ->
          Process.flag(:trap_exit, true)

          send(
            owner,
            {:lost_result, Composition.run(definition, "initial", continuation: c.config)}
          )
        end)

      assert_receive {:writer, writer}, 5_000
      assert_receive {:first_model, first}, 5_000
      scope = :sys.get_state(writer).scope.pid
      scope_ref = Process.monitor(scope)
      send(first, :release_first)
      assert_receive {:loss_barrier, blocked}, 5_000
      {:ok, before} = Store.load_record(c.store, :agent, "run")
      writer_ref = Process.monitor(writer)
      Process.exit(writer, :kill)
      assert_receive {:DOWN, ^writer_ref, :process, ^writer, :killed}, 5_000
      send(blocked, :release_loss)

      assert_receive {:lost_result,
                      {:error, %RunError{reason: :continuation_owner_lost, partial: result}}},
                     5_000

      assert_receive {:DOWN, ^monitor, :process, ^runner, :normal}, 5_000
      assert_receive {:DOWN, ^scope_ref, :process, ^scope, _}, 5_000
      assert result.error_phase == :execute and result.error_step_id == "B"
      assert Enum.map(result.steps, & &1.status) == [:succeeded, :not_started, :not_started]
      assert result.request_count == 1 and result.usage_status == :unknown
      assert result.output == nil and result.continuation_checkpoint == nil
      assert result.continuation.revision < before["revision"] or c.loss_stage == :mapping
      assert {:ok, ^before} = Store.load_record(c.store, :agent, "run")
      refute_receive {:io, "C", _}
    end
  end

  for stage <- [:after_a, :input_b, :model_b] do
    @tag stage: stage
    test "owner killed at #{stage}: Writer and Scope terminate, recovery never refunds or replays",
         c do
      owner = self()
      fault = start_supervised!({Agent, fn -> nil end})

      store =
        Store.scoped(
          {FaultStore, %{table: __MODULE__, fault: fault, owner: owner}},
          "sequence-api"
        )

      steps =
        Enum.map(c.definition.steps, fn
          %{id: "B"} = step ->
            step =
              if c.stage == :model_b do
                model = %ExAgent.Models.Test{
                  script: [
                    fn _, _ ->
                      send(owner, {:held_model, self()})

                      receive do
                        :release_model -> "B"
                      end
                    end
                  ]
                }

                %{step | agent: ExAgent.new(model: model)}
              else
                step
              end

            Map.merge(step, %{
              input_version: "1",
              input: fn _, outputs ->
                if c.stage == :after_a do
                  send(owner, {:held_mapping, self()})

                  receive do
                    :release_mapping -> :ok
                  end
                end

                if c.stage == :input_b, do: Agent.update(fault, fn _ -> {"step_input", :hold} end)
                {:ok, outputs["A"]}
              end
            })

          step ->
            step
        end)

      definition = Composition.new(id: "sequence", version: "1", steps: steps)
      config = %{c.config | store: store}
      runner = spawn(fn -> Composition.run(definition, "initial", continuation: config) end)
      runner_ref = Process.monitor(runner)
      assert_receive {:writer, writer}
      writer_ref = Process.monitor(writer)
      assert_receive {:io, "A", _}, 2_000
      # Query while A executes, before the Writer blocks in the next host boundary.
      # Scope identity is also available through the root's owner monitor.
      scope = scope_owned_by(runner)
      scope_ref = Process.monitor(scope)

      worker =
        case c.stage do
          :after_a ->
            assert_receive {:held_mapping, pid}, 2_000
            refute pid == writer
            {pid, Process.monitor(pid)}

          :input_b ->
            assert_receive {:held_input, ^writer}, 2_000
            nil

          :model_b ->
            assert_receive {:held_model, pid}, 2_000
            {pid, Process.monitor(pid)}
        end

      {:ok, before} = Store.load_record(store, :agent, "run")
      Process.exit(runner, :kill)
      assert_receive {:DOWN, ^runner_ref, :process, ^runner, :killed}
      assert_receive {:DOWN, ^writer_ref, :process, ^writer, _}
      assert_receive {:DOWN, ^scope_ref, :process, ^scope, _}

      if worker do
        {pid, ref} = worker
        assert_receive {:DOWN, ^ref, :process, ^pid, _}
      end

      assert {:ok, ^before} = Store.load_record(store, :agent, "run")

      command = %{
        "record_id" => before["record_id"],
        "operation_id" => "recover",
        "actor_id" => "host",
        "operation" => "recover",
        "payload" => %{}
      }

      assert {:ok, %{record: recovered}} =
               ExAgent.Continuation.Transition.apply(
                 before,
                 {"sequence-api", :agent, "run"},
                 before["revision"],
                 command,
                 before["execution"]["lease_until"] + 1
               )

      assert recovered["execution"]["state"] ==
               if(c.stage == :model_b, do: "uncertain", else: "ready")

      budget = recovered["execution"]["progress"]["active_budget"]

      assert budget["remaining_ms"] ==
               before["execution"]["progress"]["active_budget"]["remaining_ms"]

      refute_receive {:io, "C", _}
    end
  end

  defp frame(record), do: record["execution"]["progress"]["runtime"]

  test "ToolStep resumes after its owner dies at the committed first step", c do
    alias ExAgent.Coordination.ToolStep
    alias ExAgent.Tool
    owner = self()
    fault = start_supervised!({Agent, fn -> {"step_output", :hold} end})

    store =
      Store.scoped({FaultStore, %{table: __MODULE__, owner: owner, fault: fault}}, "tool-steps")

    config = %{c.config | store: store, lease_ms: 500, active_time_limit_ms: nil}
    refs = %{definition: c.config.policy, policy: c.config.policy}

    steps =
      for id <- ~w(first second) do
        tool =
          Tool.new(
            name: id,
            takes_ctx: false,
            call: fn %{"n" => n} ->
              send(owner, {:effect, id, n})
              %{"n" => n + 1}
            end
          )

        ToolStep.new(id, tool, refs)
      end

    definition = Composition.new(id: "steps", version: "1", steps: steps)

    {pid, monitor} =
      spawn_monitor(fn -> Composition.run(definition, ~s({"n":1}), continuation: config) end)

    assert_receive {:effect, "first", 1}, 2_000
    assert_receive {:held_input, writer}, 2_000
    writer_monitor = Process.monitor(writer)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^pid, :killed}
    assert_receive {:DOWN, ^writer_monitor, :process, ^writer, _}
    assert {:ok, %{record: saved}} = Continuation.get(store, config.id, diagnostics: true)
    assert frame(saved)["cursor"] == "between_steps"

    Process.sleep(
      max(0, saved["execution"]["lease_until"] - System.system_time(:millisecond) + 1)
    )

    assert {:ok, %{record: ready}} =
             Continuation.recover(store, config.id,
               record_id: saved["record_id"],
               revision: saved["revision"],
               operation_id: "recover",
               actor: :host,
               authorize: fn :host, :recover, _ -> {:ok, "host"} end,
               diagnostics: true
             )

    reference = ContinuationRecord.runtime_reference(ready, config.id)

    assert {:ok, %{output: ~s({"n":3})}} =
             Composition.resume(definition, reference, continuation: config)

    assert_received {:effect, "second", 2}
    refute_received {:effect, _, _}
  end

  test "a ToolStep that returns a tool error fails as the last leaf of a sequence or flow", c do
    alias ExAgent.Coordination.{Flow, ToolStep}

    tool =
      ExAgent.Tool.new(
        name: "refuse",
        takes_ctx: false,
        call: fn _ -> {:tool_error, "conflict"} end
      )

    refs = %{definition: c.config.policy, policy: c.config.policy}
    step = ToolStep.new("refuse", tool, refs)

    for module <- [Composition, Flow] do
      opts = [id: "strict", version: "1", steps: [step]]

      opts =
        if module == Flow, do: [kind: :parallel, failure_policy: :fail_fast] ++ opts, else: opts

      config = %{c.config | id: inspect(module)}

      assert {:error,
              %RunError{
                reason:
                  {:model_request_failed,
                   %ExAgent.RequestError{reason: {:tool_step_status, "tool_error"}}}
              }} =
               module.run(module.new(opts), "{}", continuation: config)
    end
  end

  defp scope_owned_by(owner) do
    {:monitored_by, monitors} = Process.info(owner, :monitored_by)

    Enum.find(monitors, fn pid ->
      case Process.info(pid, :dictionary) do
        {:dictionary, dictionary} ->
          dictionary[:"$initial_call"] == {ExAgent.ExecutionScope, :init, 1}

        _ ->
          false
      end
    end) || flunk("root Scope must monitor the owner")
  end

  test "root trace owns three leaf spans and no fictitious root Model generation", c do
    old = Application.get_env(:opentelemetry, :processors)
    Application.put_env(:opentelemetry, :processors, [])
    {:ok, started} = Application.ensure_all_started(:opentelemetry)

    on_exit(fn ->
      if :opentelemetry in started, do: Application.stop(:opentelemetry)

      if old == nil,
        do: Application.delete_env(:opentelemetry, :processors),
        else: Application.put_env(:opentelemetry, :processors, old)
    end)

    :otel_ctx.clear()
    provider_name = :sequence_run_test

    {:ok, provider} =
      :otel_tracer_provider_sup.start(provider_name, :otel_resource.create(%{}), %{
        sampler: :always_on,
        id_generator: :otel_id_generator,
        deny_list: [],
        processors: [{Processor, self()}]
      })

    try do
      tracer = :otel_tracer_provider.get_tracer(provider_name, :exagent, "1", :undefined)
      tracing = ExAgent.Observability.OpenTelemetry.new(tracer: tracer)

      assert {:ok, result} =
               Composition.run(c.definition, "initial",
                 continuation: c.config,
                 observability: tracing
               )

      spans =
        for _ <- 1..7 do
          assert_receive {:closed_span, record}

          %{
            id: span(record, :span_id),
            parent: span(record, :parent_span_id),
            attrs: :otel_attributes.map(span(record, :attributes))
          }
        end

      runs = Enum.filter(spans, &(&1.attrs["exagent.operation"] == "run"))
      assert length(runs) == 4
      root = Enum.find(runs, &(&1.attrs["exagent.run_id"] == result.run_id))
      assert root.attrs["exagent.attempt_id"] == result.attempt_id
      assert root.attrs["exagent.usage.request_count"] == 3
      leaves = Enum.reject(runs, &(&1.id == root.id))
      assert Enum.all?(leaves, &(&1.parent == root.id))
      models = Enum.filter(spans, &(&1.attrs["exagent.operation"] == "model"))
      assert length(models) == 3
      assert Enum.all?(models, fn m -> Enum.any?(leaves, &(&1.id == m.parent)) end)
      {:ok, stored} = Store.load_record(c.store, :agent, "run")
      refute Jason.encode!(stored) =~ "trace_context"
    after
      :supervisor.terminate_child(:otel_tracer_provider_sup, provider)
    end
  end
end
