defmodule ExAgent.OutputRepairTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias ExAgent.{Message, ModelProfile, OutputRepair, Result, RunError}
  alias ExAgent.Message.{Part, Request, Response}
  alias ExAgent.Models.Test, as: TestModel
  alias ExAgent.TestSupport.StructuredOutputCorpus, as: Corpus

  @event [:exagent, :output, :repaired]
  @profile %ModelProfile{supports_tools: true, supports_json_schema_output: true}
  @schema %{
    "type" => "object",
    "required" => ["count"],
    "properties" => %{
      "count" => %{"type" => ["null", "integer"]},
      "notes" => %{"type" => "string"},
      "amount" => %{"anyOf" => [%{"type" => "number"}, %{"type" => "null"}]},
      "tags" => %{"type" => "array", "items" => %{"type" => "integer"}},
      "state" => %{"enum" => ["ready", "waiting"]}
    }
  }

  defmodule DecimalOutput do
    use Ecto.Schema
    import Ecto.Changeset

    @primary_key false
    embedded_schema do
      field(:amount, :decimal)
    end

    def changeset(schema, attrs) do
      schema
      |> cast(attrs, [:amount])
      |> validate_required([:amount])
      |> validate_change(:amount, fn :amount, amount ->
        if Decimal.equal?(amount, Decimal.new("13")), do: [amount: "unavailable"], else: []
      end)
    end
  end

  # Recorded from v3.0.0 on these 74 inputs, including retry content and paths.
  for {mode, first_pass, digest} <- [
        {:prompted, 11, "8205fdfee31ade44e586fb31d82c71eb8c48e46290a97e1fce0bc68184a8e026"},
        {:native, 7, "421783cf41d1acb57d5525a74fd9679e2d81939f6254577395092b612002edec"}
      ] do
    test "#{mode} keeps the published strict outcomes and all prohibited errors" do
      mode = unquote(mode)
      cases = Corpus.cases()
      assert length(cases) == 74

      outcomes =
        for %{id: id, schema: schema, text: raw, expectation: expectation} <- cases do
          strict = run([raw, raw], mode, :none, schema)
          lenient = run([raw, raw], mode, :lenient, schema)

          case {expectation, strict, lenient} do
            {:reject, {:error, %RunError{} = strict_error},
             {:error, %RunError{} = repaired_error}} ->
              assert outcome({:error, strict_error}) === outcome({:error, repaired_error}),
                     "#{id}"

              assert repaired_error.output_failure.attempts == 2
              assert repaired_error.partial.output_repair == nil

            {allowed, {:ok, %Result{} = strict_result}, {:ok, %Result{} = lenient_result}}
            when allowed != :reject ->
              assert outcome(lenient) === outcome(strict), "#{id}"
              assert strict_result.output_repair == nil
              assert lenient_result.output_repair == nil

            {allowed, {:error, %RunError{}}, {:ok, %Result{} = result}}
            when allowed in [:repair, :accept_strict_prompted] ->
              assert result.request_count == 1, "#{id}"
              assert %{kinds: [_ | _], repair_version: 1} = result.output_repair

              assert [%Response{} = response] =
                       Enum.filter(result.new_messages, &is_struct(&1, Response))

              assert Response.text(response) == raw
              assert response in result.messages

            unexpected ->
              flunk("#{id} produced #{inspect(unexpected, limit: 8)}")
          end

          {id, outcome(strict)}
        end

      assert Enum.count(outcomes, &match?({_, {:ok, _, 1}}, &1)) == unquote(first_pass)

      assert sha256(outcomes) == unquote(digest)
    end
  end

  test "lexical changes preserve escaped strings and combine with typed conversions" do
    notes = ~S(https://example.invalid//path: "escaped" \ /* keep */ } ],)

    raw =
      "\uFEFF" <>
        """
        The quote here " is prose.
        ```json
        {
          // This comment contains [ { "
          "count": "-17",
          "amount": /* ] } " */ "1.25e1",
          "notes": #{Jason.encode!(notes)},
          "state": "  READY ",
          "tags": "2", // the following closes the object
        }
        ```
        End.
        """

    assert {:ok, result} = run([raw], :prompted, :lenient, @schema)

    assert result.output === %{
             "count" => -17,
             "amount" => 12.5,
             "notes" => notes,
             "state" => "ready",
             "tags" => [2]
           }

    assert result.output_repair == %{
             repair_version: 1,
             kinds: [
               :bom,
               :markdown_fence,
               :surrounding_text,
               :comments,
               :trailing_comma,
               :string_to_integer,
               :string_to_number,
               :single_to_array,
               :enum_normalization
             ]
           }

    assert {:ok, %{output_repair: %{kinds: [:markdown_fence]}}} =
             run(["```jsonc\n{\"count\":1}\n```"], :prompted, :lenient, @schema)

    assert {:ok,
            %{
              output: %{"count" => 7, "tags" => [8, 9]},
              output_repair: %{kinds: [:string_to_integer], repair_version: 1}
            }} =
             run([~s({"count":"7","tags":["8","9"]})], :prompted, :lenient, @schema)
  end

  test "malformed tokens, truncated objects and numeric precision keep the strict retry" do
    for raw <- [
          ~S({count:2}),
          ~S({'count':2}),
          ~s({“count”:2}),
          ~s({"count":1/* ignored */2}),
          ~s({"count":3/* unterminated}),
          ~s({"count":2,,"tags":[]}),
          ~s({"count":2,"tags":[,]}),
          ~s({"count":2,"tags":[1,,]}),
          ~s({"count":2,"tags":null}),
          ~s({"count":"01"}),
          ~s({"count":"+1"}),
          ~s({"count":"1.0"}),
          ~s({"count":" 2"}),
          ~s({"count":2,"amount":"12.345678901234567890"}),
          ~s(Here: {"count":2,"amount":12.345678901234567890,}),
          ~S(Here: {"count":2,"\u0063ount":1,}),
          ~s(Here: [{"count":2}] {"count":1}),
          ~s(Here: {"count":2} [),
          ~s({"count":2,"tags":[1}),
          ~s({"count":2,"amount":NaN})
        ] do
      strict = run([raw, raw], :prompted, :none, @schema)
      assert {:error, %RunError{}} = strict, raw
      assert outcome(run([raw, raw], :prompted, :lenient, @schema)) === outcome(strict), raw
    end

    for raw <- [
          ~s({"amount":"12.345678901234567890"}),
          ~s({"amount":12.345678901234567890}),
          ~s({"amount":"13"})
        ] do
      strict = run([raw, raw], :native, :none, DecimalOutput)
      assert {:error, %RunError{}} = strict, raw
      assert outcome(run([raw, raw], :native, :lenient, DecimalOutput)) === outcome(strict), raw
    end

    assert {:ok, %{output: %DecimalOutput{amount: %Decimal{} = amount}}} =
             run([~s({"amount":"1.25e1"})], :native, :lenient, DecimalOutput)

    assert Decimal.equal?(amount, Decimal.new("12.5"))
  end

  test "schema alignment leaves unsupported nodes, exact enums, and null values alone" do
    integer = %{"type" => "integer"}

    blocked = [
      %{"$ref" => "#"},
      %{"allOf" => [integer]},
      %{"oneOf" => [integer]},
      %{"anyOf" => [integer, %{"type" => "boolean"}]},
      %{"if" => integer, "then" => integer},
      %{"patternProperties" => %{".*" => integer}},
      %{"prefixItems" => [integer]},
      %{"additionalProperties" => integer}
    ]

    known = %{
      "a" => %{"anyOf" => [%{"type" => "null"}, integer]},
      "b" => %{"type" => ["integer", "null"]},
      "c" => %{"type" => ["array", "null"], "items" => integer},
      "d" => %{"enum" => ["OPEN", "open"]},
      "e" => %{"enum" => ["Été"]},
      "f" => %{"enum" => ["OPEN", "open"]}
    }

    for unsupported <- blocked do
      data = %{
        "a" => "2",
        "b" => "3",
        "c" => nil,
        "d" => "OPEN",
        "e" => "été",
        "f" => "Open",
        "blocked" => "17"
      }

      schema = %{
        "type" => "object",
        "properties" => Map.put(known, "blocked", Map.merge(integer, unsupported))
      }

      assert OutputRepair.repair({:ok, data}, schema) ==
               {:ok, %{data | "a" => 2, "b" => 3},
                %{repair_version: 1, kinds: [:string_to_integer]}}
    end
  end

  test "only a stop terminal can repair in buffered and streamed runs" do
    name = observe_repairs("finish-gate")
    raw = ~s({"count":"1"})

    for mode <- [:prompted, :native], finish <- [:length, :tool_calls, nil] do
      response = Message.new_response([%Part.Text{content: raw}], finish_reason: finish)
      opts = [name: name, output_retries: 0]
      strict = agent([response], mode, :none, @schema, opts)
      lenient = agent([response], mode, :lenient, @schema, opts)

      for run <- [&ExAgent.run/2, &stream_result/2] do
        assert {:error, %RunError{} = strict_error} = run.(strict, "extract")
        assert {:error, %RunError{} = lenient_error} = run.(lenient, "extract")
        assert outcome({:error, lenient_error}) === outcome({:error, strict_error})
      end
    end

    refute_received {@event, _, _}

    for mode <- [:prompted, :native] do
      assert {:ok, %{output: %{"count" => 1}, output_repair: %{kinds: [:string_to_integer]}}} =
               stream_result(agent([raw], mode, :lenient, @schema, name: name), "extract")

      assert_received {@event, %{count: 1}, %{mode: ^mode}}
    end
  end

  test "telemetry carries lineage and reports only repairs that pass schema and Ecto validation" do
    name = observe_repairs("output-repair")
    valid = ~s({"count":1})
    converted = ~s({"count":"1"})
    invalid = ~s({"count":"1","tags":[null]})

    assert {:ok, %{output_repair: nil}} = run([valid], :prompted, :lenient, @schema, name: name)

    assert {:error, _} =
             run([invalid], :prompted, :lenient, @schema, name: name, output_retries: 0)

    assert {:error, _} =
             run([~s({"amount":"13"})], :prompted, :lenient, DecimalOutput,
               name: name,
               output_retries: 0
             )

    refute_received {@event, _, _}

    assert {:ok, result} = run([converted], :prompted, :lenient, @schema, name: name)
    assert_received {@event, measures, metadata}
    assert measures == %{count: 1}

    assert metadata == %{
             agent: name,
             run_id: result.run_id,
             root_run_id: result.root_run_id,
             attempt_id: result.attempt_id,
             mode: :prompted,
             kinds: [:string_to_integer],
             repair_version: 1
           }

    refute_received {@event, _, _}
  end

  test "a volatile delegate reports its own run ID and its parent's root ID" do
    name = observe_repairs("child-repair")
    child = agent([~s({"count":"1"})], :native, :lenient, @schema, name: name)
    tool = ExAgent.Coordination.delegation_tool(child, name: "extract")
    call = %Part.ToolCall{tool_name: "extract", tool_call_id: "call", args: %{"prompt" => "go"}}
    model = %TestModel{script: [{:tool_calls, [call]}, "done"]}
    parent = ExAgent.new(model: model, tools: [tool])

    assert {:ok, %{output: "done", run_id: parent_id}} = ExAgent.run(parent, "extract the count")

    assert_received {@event, %{count: 1},
                     %{root_run_id: ^parent_id, run_id: child_id, mode: :native}}

    assert child_id != parent_id
    refute_received {@event, _, _}
  end

  test "host validator retry leaves the receipt on the attempt that produced it" do
    name = observe_repairs("validator-repair")
    first = ~s({"count":"1"})
    second = ~s({"count":2})

    validator = fn
      %{"count" => 1}, _ -> {:retry, "choose another value"}
      %{"count" => 2}, _ -> :ok
    end

    assert {:ok, result} =
             run([first, second], :native, :lenient, @schema,
               name: name,
               output_validators: [validator]
             )

    assert result.request_count == 2
    assert result.output == %{"count" => 2}
    assert result.output_repair == nil

    assert [^first, ^second] =
             for(%Response{} = response <- result.new_messages, do: Response.text(response))

    assert_received {@event, %{count: 1}, %{kinds: [:string_to_integer]}}
    refute_received {@event, _, _}
  end

  test "scanning a MiB of unbalanced braces uses linear reductions" do
    snapshot = fn count ->
      raw = :binary.copy("{", count)
      {:reductions, before} = Process.info(self(), :reductions)
      assert :error = OutputRepair.repair({:text, raw}, @schema)
      {:reductions, after_scan} = Process.info(self(), :reductions)
      after_scan - before
    end

    smaller = snapshot.(524_288)
    larger = snapshot.(1_048_576)
    assert larger <= smaller * 3
  end

  test "production has one repair entry point in finalize_object/4" do
    root = Path.expand("../../lib", __DIR__)

    references =
      for file <- Path.wildcard(Path.join(root, "**/*.ex")),
          source = File.read!(file),
          source =~ "OutputRepair",
          do: Path.relative_to(file, root)

    assert Enum.sort(references) == [
             "exagent/output_repair.ex",
             "exagent/output_repair/scanner.ex",
             "exagent/run/output.ex",
             "exagent/run/output_preview.ex"
           ]

    ast = root |> Path.join("exagent/run/output.ex") |> File.read!() |> Code.string_to_quoted!()

    {_, definitions} =
      Macro.prewalk(ast, [], fn
        {:defp, _, [{name, _, args}, [do: body]]} = node, definitions ->
          if Macro.to_string(body) =~ "OutputRepair.repair(",
            do: {node, [{name, length(args)} | definitions]},
            else: {node, definitions}

        node, definitions ->
          {node, definitions}
      end)

    assert definitions == [{:finalize_object, 4}]
    assert length(:binary.matches(Macro.to_string(ast), "OutputRepair.repair(")) == 1
  end

  property "generated repairs preserve data, are deterministic, and leave nothing to repair again" do
    check all(
            count <- integer(),
            note <- string(:printable, max_length: 40),
            amount <- integer(-500..500),
            mode <- member_of([:prompted, :native]),
            max_runs: 60
          ) do
      expected = %{
        "count" => count,
        "amount" => amount,
        "notes" => note,
        "state" => "ready",
        "tags" => [count],
        "extra" => %{"untouched" => Integer.to_string(count)}
      }

      changed = %{
        expected
        | "count" => to_string(count),
          "amount" => to_string(amount),
          "state" => "READY",
          "tags" => to_string(count)
      }

      text = "Result:\n" <> String.replace_suffix(Jason.encode!(changed), "}", ",}")

      assert {:ok, ^expected, receipt} = OutputRepair.repair({:text, text}, @schema)
      assert OutputRepair.repair({:text, text}, @schema) == {:ok, expected, receipt}

      assert OutputRepair.repair({:ok, expected}, @schema) ==
               {:ok, expected, %{kinds: [], repair_version: 1}}

      assert {:error, _} = run([text], mode, :none, @schema, output_retries: 0)

      assert {:ok, %{output: ^expected, output_repair: ^receipt, request_count: 1}} =
               run([text], mode, :lenient, @schema, output_retries: 0)
    end
  end

  property "generated strict successes and unrepairable failures are identical under lenient repair" do
    check all(count <- integer(), mode <- member_of([:prompted, :native]), max_runs: 60) do
      raw = Jason.encode!(%{"count" => count})

      for text <- [
            raw,
            "[" <> raw <> "]",
            "Draft: " <> raw <> "\nFinal: " <> raw,
            ~s({"tags":[1],})
          ] do
        strict = run([text, text], mode, :none, @schema)
        lenient = run([text, text], mode, :lenient, @schema)
        assert outcome(lenient) === outcome(strict)
      end
    end
  end

  def forward_repair(event, measures, %{agent: name} = metadata, {owner, name}),
    do: send(owner, {event, measures, metadata})

  def forward_repair(_, _, _, _), do: :ok

  defp observe_repairs(name) do
    id = {__MODULE__, make_ref()}
    :ok = :telemetry.attach(id, @event, &__MODULE__.forward_repair/4, {self(), name})
    on_exit(fn -> :telemetry.detach(id) end)
    name
  end

  defp run(script, mode, repair, output, opts \\ []),
    do: ExAgent.run(agent(script, mode, repair, output, opts), "Extract the record")

  defp agent(script, mode, repair, output, opts) do
    opts
    |> Keyword.merge(
      model: %TestModel{script: script, profile: @profile},
      output: output,
      output_mode: mode,
      output_repair: repair
    )
    |> ExAgent.new()
  end

  defp stream_result(agent, prompt) do
    case Enum.to_list(ExAgent.run_stream(agent, prompt)) |> List.last() do
      {:result, result} -> {:ok, result}
      {:error, %RunError{}} = error -> error
    end
  end

  defp outcome({:ok, %Result{output: output, request_count: requests}}),
    do: {:ok, output, requests}

  defp outcome({:error, %RunError{} = error}) do
    retries =
      for %Request{parts: parts} <- error.partial.new_messages,
          %Part.Retry{} = part <- parts,
          do: {part.content, part.tool_name, part.tool_call_id}

    reason =
      case error.reason do
        {:model_request_failed, %ExAgent.RequestError{reason: reason}} ->
          {:model_request_failed, reason}

        reason ->
          reason
      end

    {:error, reason, error.output_failure, error.partial.request_count, retries}
  end

  defp sha256(term) do
    bytes = :erlang.term_to_binary(term, [:deterministic, minor_version: 2])
    :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)
  end
end
