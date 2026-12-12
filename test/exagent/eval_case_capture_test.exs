defmodule ExAgent.EvalCaseCaptureTest do
  use ExUnit.Case, async: true

  alias ExAgent.{Continuation, Eval, Message, Permissions, RequestError, Result, RunError, Store}
  alias ExAgent.Eval.{Case, Online}
  alias ExAgent.Message.Part
  alias ExAgent.Models.Test

  test "captures a terminal without its history, model, IDs or unredacted fields" do
    agent = ExAgent.new(model: %Test{script: ["approved for customer-721"]})
    prior = Message.new_request([%Part.User{content: "another customer"}])
    opts = [message_history: [prior]]
    terminal = ExAgent.run(agent, "check customer-721", opts)
    assert {:ok, result} = terminal

    redact = fn _, value -> {:ok, String.replace(value, "customer-721", "customer-example")} end

    for source <- [terminal, result, {:result, result}] do
      assert {:ok, captured} =
               Case.from_run(source,
                 name: "approval",
                 redact: redact,
                 expected: "review customer-721",
                 version: "1"
               )

      assert captured.input == "check customer-example"
      assert captured.expected == "review customer-example"

      assert captured.metadata == %{
               source: :run,
               status: :succeeded,
               observed_output: "approved for customer-example"
             }

      assert captured.run_opts == []
      assert captured.version == "1"
      refute inspect(captured) =~ "another customer"
      refute inspect(captured) =~ result.run_id
      refute inspect(captured) =~ "customer-721"
    end
  end

  test "requires an explicit redactor, drops fields and bounds redactor errors" do
    agent = ExAgent.new(model: %Test{label: "private output"})
    terminal = ExAgent.run(agent, "private input")

    assert_raise ArgumentError, ~r/missing required.*:redact/, fn ->
      Case.from_run(terminal, name: "redaction")
    end

    assert_raise ArgumentError, ~r/invalid.*:redact/, fn ->
      Case.from_run(terminal, name: "redaction", redact: nil)
    end

    redact = fn
      :input, "private input" -> {:ok, "synthetic input"}
      :expected, "private expected" -> :drop
      :output, "private output" -> :drop
    end

    assert {:ok, %Case{input: "synthetic input", expected: nil, metadata: metadata}} =
             Case.from_run(terminal,
               name: "redaction",
               redact: redact,
               expected: "private expected"
             )

    assert metadata == %{source: :run, status: :succeeded}

    assert {:error, :missing_input} =
             Case.from_run(terminal, name: "drop", redact: fn _, _ -> :drop end)

    for callback <- [
          fn _, value -> raise value end,
          fn _, value -> throw(value) end,
          fn _, value -> exit(value) end,
          fn _, value -> value end,
          fn _, _ -> {:ok, fn -> "private" end} end
        ] do
      assert {:error, {:redaction_failed, :input}} =
               Case.from_run(terminal, name: "bad redactor", redact: callback)
    end
  end

  test "does not retain a larger original binary through a redacted sub-binary" do
    original = "public " <> String.duplicate("private ", 512)
    agent = ExAgent.new(model: %Test{label: "Ready"})
    terminal = ExAgent.run(agent, original)

    redact = fn
      :input, input -> {:ok, binary_part(input, 0, 80)}
      :output, _ -> :drop
    end

    assert {:ok, %Case{input: input}} = Case.from_run(terminal, name: "copy", redact: redact)
    assert input == binary_part(original, 0, 80)
    assert :binary.referenced_byte_size(input) == byte_size(input)
  end

  test "validates redacted multimodal prompts and normalizes structured case data" do
    input = [%{"type" => "text", "text" => "private prompt"}]

    agent =
      ExAgent.new(
        model: %Test{label: "ready"},
        output_validators: [fn "ready", _ -> {:ok, %{decision: "observed"}} end]
      )

    terminal = ExAgent.run(agent, input)

    redact = fn
      :input, ^input -> {:ok, [%{type: :text, text: "test prompt"}]}
      :expected, value -> {:ok, value}
      :output, %{decision: "observed"} -> {:ok, %{decision: "redacted"}}
    end

    assert {:ok, captured} =
             Case.from_run(terminal,
               name: "structured",
               expected: %{decision: "fixed"},
               redact: redact
             )

    assert captured.input == [%{"type" => "text", "text" => "test prompt"}]
    assert captured.expected == %{"decision" => "fixed"}
    assert captured.metadata.observed_output == %{"decision" => "redacted"}
  end

  test "accepts a RunError, withholds provisional responses and rejects a pause or an unsettled attempt" do
    failure = %RequestError{provider: :test, reason: "private provider diagnostic"}
    model = %Test{script: [Test.stream([text_delta: "private draft"], {:error, failure})]}
    terminal = ExAgent.run_stream(ExAgent.new(model: model), "fixture prompt") |> Enum.at(-1)
    assert {:error, %RunError{partial: %Result{} = partial}} = terminal
    assert partial.pending_response
    owner = self()

    redact = fn field, value ->
      send(owner, {field, value})
      {:ok, value}
    end

    for source <- [terminal, elem(terminal, 1), partial] do
      assert {:ok, %Case{expected: nil, metadata: %{status: :failed} = metadata}} =
               Case.from_run(source, name: "failed request", redact: redact)

      assert_received {:input, "fixture prompt"}
      refute Map.has_key?(metadata, :observed_output)
    end

    for source <- [
          %{partial | status: :paused},
          %{partial | continuation_checkpoint: %{token: "pending"}},
          %{partial | continuation: %{id: "resumable"}},
          %RunError{reason: :superseded, partial: partial}
        ] do
      assert {:error, :unconfirmed_terminal} =
               Case.from_run(source, name: "unsettled", redact: redact)
    end

    refute_received {_, _}
  end

  test "captures the explicitly authorized text from a real Online evaluator" do
    terminal =
      ExAgent.run(ExAgent.new(model: %Test{label: "unsampled result"}), "unsampled input")

    owner = self()

    evaluator =
      Eval.evaluator(
        "capture",
        fn sample ->
          captured =
            Case.from_run(sample,
              name: "observed",
              redact: fn
                :input, "authorized input" -> {:ok, "test input"}
                :expected, "authorized expected" -> {:ok, "test expectation"}
                :output, "authorized output" -> {:ok, "test output"}
              end
            )

          send(owner, captured)
          true
        end,
        version: "1"
      )

    pid =
      start_supervised!(
        {Online, scope: "private-scope", content: true, evaluator: evaluator, sample_rate: 1.0}
      )

    assert {:ok, :enqueued} =
             Online.offer(Online.handle(pid), {:run, terminal},
               content: %{
                 input: "authorized input",
                 output: "authorized output",
                 expected: "authorized expected",
                 transcript: "private transcript"
               }
             )

    assert_receive {:ok,
                    %Case{input: "test input", expected: "test expectation", metadata: metadata}},
                   2_000

    assert metadata == %{source: :online, status: :succeeded, observed_output: "test output"}
  end

  test "a content-free Online sample requires the host to supply an input" do
    terminal =
      ExAgent.run(ExAgent.new(model: %Test{label: "unsampled result"}), "unsampled input")

    owner = self()

    evaluator =
      Eval.evaluator(
        "capture",
        fn sample ->
          send(owner, {:sample, sample})
          true
        end,
        version: "1"
      )

    pid = start_supervised!({Online, scope: "no-content", evaluator: evaluator, sample_rate: 1.0})

    assert {:ok, :enqueued} = Online.offer(Online.handle(pid), {:run, terminal})
    assert_receive {:sample, sample}, 2_000

    opts = [name: "redacted", redact: fn :input, "" -> {:ok, "empty input"} end]
    assert {:error, :missing_input} = Case.from_run(sample, opts)

    assert {:ok,
            %Case{
              input: "empty input",
              expected: nil,
              metadata: %{source: :online, status: :succeeded}
            }} =
             Case.from_run(sample, Keyword.put(opts, :input, ""))
  end

  test "reads a C7 terminal summary or its diagnostics without writing the record" do
    start_supervised!({Store.ETS, name: __MODULE__})
    store = Store.scoped({Store.ETS, __MODULE__}, "eval-case")
    capture_continuation(store, :ephemeral)
  end

  test "a guarded C7 record sends only its accepted answer to the redactor" do
    store = Store.scoped(:ets, ExAgent.Run.new_id("eval-guarded"))
    config = continuation_config(store, :ephemeral)

    agent =
      ExAgent.new(
        model: %Test{script: ["never include this draft"]},
        output_validators: [fn _, _ -> {:ok, "Accepted answer"} end]
      )

    assert {:ok, %{output: "Accepted answer"}} =
             ExAgent.run(agent, "original", continuation: config)

    assert {:ok, diagnostics} = Continuation.get(store, config.id, diagnostics: true)

    opts = [
      name: "guarded",
      redact: fn
        :input, "original" -> {:ok, "prompt"}
        :output, "Accepted answer" -> {:ok, "reply"}
      end
    ]

    assert {:ok, %Case{metadata: %{observed_output: "reply"}}} = Case.from_run(diagnostics, opts)

    # A protected record can omit this optional projection to meet retention.
    omitted = update_in(diagnostics.record["snapshot"], &Map.delete(&1, "accepted_rows"))
    assert {:ok, %Case{metadata: metadata}} = Case.from_run(omitted, opts)
    refute Map.has_key?(metadata, :observed_output)
  end

  @tag :postgres
  test "reads the same terminal projection from PostgreSQL inline and segmented Stores" do
    repo = ExAgent.TestRepo
    namespace = ExAgent.Run.new_id("eval-case")
    capture_continuation(Store.scoped({Store.Postgres, repo}, namespace), :durable)

    table = String.replace(namespace, "-", "_")
    :ok = Store.Postgres.migrate(repo, table)
    for sql <- Store.Postgres.migration_sql(:up, version: 3, table: table), do: repo.query!(sql)

    on_exit(fn ->
      for version <- [4, 2, 1],
          sql <- Store.Postgres.migration_sql(:down, version: version, table: table),
          do: repo.query!(sql)
    end)

    capture_continuation(
      Store.scoped({Store.Postgres, {repo, table: table, segments: true}}, namespace),
      :durable
    )
  end

  defp continuation_config(store, durability) do
    %{
      store: store,
      id: "fixture-record",
      durability: durability,
      expires_at: nil,
      lease_ms: 30_000,
      definition: %{"id" => "agent", "version" => "1"},
      policy: %{"id" => "policy", "version" => "1"},
      model_ref: %{"id" => "test", "version" => "1"},
      model_codec: %{
        dump: fn model -> {:ok, %{"index" => model.index}} end,
        load: fn model, %{"index" => index} -> {:ok, %{model | index: index}} end
      }
    }
  end

  defp capture_continuation(store, durability) do
    config = continuation_config(store, durability)

    tool = ExAgent.Tool.new(name: "confirm", takes_ctx: false, call: fn _ -> "private result" end)
    call = %Part.ToolCall{tool_name: "confirm", tool_call_id: "confirm-1", args: %{}}
    model = %Test{script: [{:tool_calls, [call]}, "private output"]}
    agent = ExAgent.new(model: model, tools: [tool])
    previous = Message.new_request([%Part.User{content: "prior prompt"}])

    redact = fn
      :input, "private prompt" -> {:ok, "test prompt"}
      :output, "private output" -> {:ok, "test output"}
    end

    opts = [name: "c7-regression", redact: redact]

    assert {:ok, %Result{status: :paused, continuation: ref}} =
             ExAgent.run(agent, "private prompt",
               continuation: config,
               permissions: Permissions.new!(default: :ask),
               message_history: [previous]
             )

    assert {:ok, pending} = Continuation.get(store, config.id)
    assert {:error, :unconfirmed_terminal} = Case.from_run(pending, opts)
    assert {:ok, [approval]} = Continuation.pending(store, config.id)

    assert {:ok, %{continuation: ready}} =
             Continuation.decide(store, approval, :approve,
               actor: "tester",
               authorize: fn actor, :approve, _ -> {:ok, actor} end
             )

    assert ready.run_id == ref.run_id
    assert {:ok, %Result{status: :succeeded}} = ExAgent.resume(agent, ready, continuation: config)

    assert {:ok, %{status: :completed, effects: [_ | _]} = summary} =
             Continuation.get(store, config.id)

    assert {:error, :missing_input} = Case.from_run(summary, opts)

    assert {:ok,
            %Case{input: "test prompt", metadata: %{source: :continuation, status: :succeeded}}} =
             Case.from_run({:ok, summary}, Keyword.put(opts, :input, "private prompt"))

    assert {:ok, diagnostics} = Continuation.get(store, config.id, diagnostics: true)

    assert {:ok, %Case{input: "test prompt", metadata: metadata}} =
             Case.from_run(diagnostics, opts)

    assert metadata == %{
             source: :continuation,
             status: :succeeded,
             observed_output: "test output"
           }

    assert {:ok, ^summary} = Continuation.get(store, config.id)

    assert {:error, :missing_input} =
             Case.from_run(%{diagnostics | revision: diagnostics.revision + 1}, opts)

    assert {:ok, %Case{metadata: %{source: :continuation, status: :succeeded} = stale}} =
             Case.from_run(
               %{diagnostics | revision: diagnostics.revision + 1},
               Keyword.put(opts, :input, "private prompt")
             )

    refute Map.has_key?(stale, :observed_output)

    uncertain = %{summary | effects: [%{state: :uncertain, kind: :tool}]}

    assert {:error, :unconfirmed_terminal} =
             Case.from_run(uncertain, Keyword.put(opts, :input, "private prompt"))
  end
end
