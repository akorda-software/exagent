defmodule ExAgent.OutputValidatorsTest do
  use ExUnit.Case, async: true

  alias ExAgent.{Judge, UsageLimits}
  alias ExAgent.Message.{Part, Request, Response, Transcript, Usage}
  alias ExAgent.Models.Test
  alias ExAgent.Tool

  defmodule Total do
    use Ecto.Schema
    @primary_key false
    embedded_schema do
      field(:total, :integer)
    end

    def changeset(struct, attrs) do
      struct
      |> Ecto.Changeset.cast(attrs, [:total])
      |> Ecto.Changeset.validate_required([:total])
    end
  end

  defp call(name, id, args), do: %Part.ToolCall{tool_name: name, tool_call_id: id, args: args}

  defp retries(messages) do
    for %Request{parts: parts} <- messages, %Part.Retry{} = retry <- parts, do: retry
  end

  defp last_user_text(messages) do
    messages
    |> Enum.flat_map(fn
      %Request{parts: parts} -> for %Part.User{content: c} <- parts, do: c
      _ -> []
    end)
    |> List.last()
  end

  test "missing reviewer options identify the key without retaining the configuration" do
    private_text = "private reviewer configuration"
    model = %Test{label: private_text}

    for {build, text_key} <- [
          {&ExAgent.Eval.judge/1, :criteria},
          {&Judge.output_validator/1, :criteria},
          {&Judge.approver/1, :policy}
        ],
        {missing, opts} <- [
          {:model, [{text_key, private_text}]},
          {text_key, [model: model, model_settings: [user: private_text]]}
        ] do
      error = assert_raise ArgumentError, fn -> build.(opts) end
      assert error.message =~ ~r/^missing required .+ options: \[#{inspect(missing)}\]$/
      refute Exception.message(error) =~ private_text
    end
  end

  test "reviewers require non-blank UTF-8 criteria or policy at construction" do
    for {build, key} <- [
          {&Judge.output_validator/1, :criteria},
          {&ExAgent.Eval.judge/1, :criteria},
          {&Judge.approver/1, :policy}
        ],
        invalid <- [" \t\n", "\u3000", <<"private text", 255>>, "", nil] do
      error = assert_raise ArgumentError, fn -> build.([{:model, %Test{}}, {key, invalid}]) end
      assert error.message =~ "option #{inspect(key)}: expected a non-blank UTF-8 string"
    end
  end

  describe "output_validators" do
    test "a retry sends feedback to the model and the run continues" do
      owner = self()

      check = fn output, ctx ->
        send(owner, {:checked, output, length(ctx.messages)})
        if output =~ "42", do: :ok, else: {:retry, "Include the total."}
      end

      agent =
        ExAgent.new(
          model: %Test{script: ["about forty", "The total is 42."]},
          output_validators: [check]
        )

      assert {:ok, %{output: "The total is 42.", messages: messages}} = ExAgent.run(agent, "sum")
      assert [%Part.Retry{content: "Include the total.", tool_call_id: nil}] = retries(messages)
      assert_receive {:checked, "about forty", 2}
      assert_receive {:checked, "The total is 42.", 4}
    end

    test "validators run in order and may replace the output" do
      trim = fn output, _ctx -> {:ok, String.trim(output)} end
      upper = fn output, _ctx -> {:ok, String.upcase(output)} end
      agent = ExAgent.new(model: %Test{script: ["  done  "]}, output_validators: [trim, upper])

      assert {:ok, %{output: "DONE"}} = ExAgent.run(agent, "go")
    end

    test "an error fails the run and exhausted retries fail it as before" do
      reject = fn _output, _ctx -> {:error, :unsafe} end
      agent = ExAgent.new(model: %Test{script: ["x"]}, output_validators: [reject])

      assert {:error, %ExAgent.RunError{reason: {:output_validation_failed, :unsafe}}} =
               ExAgent.run(agent, "go")

      never = fn _output, _ctx -> {:retry, "Try again."} end

      agent =
        ExAgent.new(
          model: %Test{script: ["a", "b", "c"]},
          output_validators: [never],
          output_retries: 1
        )

      assert {:error,
              %ExAgent.RunError{
                reason: {:output_retries_exhausted, "Try again."}
              }} =
               ExAgent.run(agent, "go")
    end

    test "raised ModelRetry retries; other exceptions fail the run" do
      retry_once = fn output, _ctx ->
        if output == "first", do: raise(ExAgent.ModelRetry, "Again."), else: :ok
      end

      agent =
        ExAgent.new(model: %Test{script: ["first", "second"]}, output_validators: [retry_once])

      assert {:ok, %{output: "second"}} = ExAgent.run(agent, "go")

      boom = fn _output, _ctx -> raise "bug" end
      agent = ExAgent.new(model: %Test{script: ["x"]}, output_validators: [boom])

      assert {:error,
              %ExAgent.RunError{reason: {:output_validation_failed, {:validator_raised, "bug"}}}} =
               ExAgent.run(agent, "go")

      for fun <- [fn _, _ -> exit(:boom) end, fn _, _ -> throw(:boom) end] do
        agent = ExAgent.new(model: %Test{script: ["x"]}, output_validators: [fun])

        assert {:error,
                %ExAgent.RunError{
                  reason: {:output_validation_failed, {:validator_raised, reason}}
                }} = ExAgent.run(agent, "go")

        assert reason in ["exit: :boom", "throw: :boom"]
      end
    end

    test "typed output retries through the output tool call" do
      positive = fn %Total{total: total}, _ctx ->
        if total > 0, do: :ok, else: {:retry, "The total must be positive."}
      end

      script = [
        {:tool_calls, [call("final_result", "o1", %{"total" => -1})]},
        {:tool_calls, [call("final_result", "o2", %{"total" => 5})]}
      ]

      agent =
        ExAgent.new(model: %Test{script: script}, output: Total, output_validators: [positive])

      assert {:ok, %{output: %Total{total: 5}, messages: messages}} = ExAgent.run(agent, "sum")

      assert [%Part.Retry{content: "The total must be positive.", tool_call_id: "o1"}] =
               retries(messages)
    end

    test "a rejected typed output is recorded as rejected, not as never executed" do
      reject = fn _output, _ctx -> {:error, :unsafe} end
      script = [{:tool_calls, [call("final_result", "o1", %{"total" => 1})]}]

      agent =
        ExAgent.new(model: %Test{script: script}, output: Total, output_validators: [reject])

      assert {:error,
              %ExAgent.RunError{reason: {:output_validation_failed, :unsafe}, partial: partial}} =
               ExAgent.run(agent, "sum")

      assert [
               %Part.ToolReturn{
                 tool_call_id: "o1",
                 status: :failed,
                 content: "Output rejected by a validator."
               }
             ] =
               for(%Request{parts: p} <- partial.messages, %Part.ToolReturn{} = r <- p, do: r)
    end

    test "durable compositions reject validators on text output instead of losing them" do
      start_supervised!({ExAgent.Store.ETS, name: __MODULE__})
      store = ExAgent.Store.scoped({ExAgent.Store.ETS, __MODULE__}, "validators")
      upper = fn output, _ctx -> {:ok, String.upcase(output)} end

      step = %{
        id: "A",
        agent: ExAgent.new(model: %Test{script: ["lower"]}, output_validators: [upper]),
        definition: %{id: "leaf", version: "1"},
        policy: %{id: "policy", version: "1"},
        model_ref: %{id: "model", version: "1"},
        output_ref: %{id: "output", version: "1"},
        model_codec: %{
          dump: fn m -> {:ok, %{"index" => m.index}} end,
          load: fn m, d -> {:ok, %{m | index: d["index"]}} end
        }
      }

      definition =
        ExAgent.Coordination.Composition.new(id: "sequence", version: "1", steps: [step])

      config = %{
        store: store,
        id: "durable-text",
        policy: %{"id" => "policy", "version" => "1"},
        durability: :ephemeral,
        expires_at: nil,
        lease_ms: 60_000,
        active_time_limit_ms: 60_000
      }

      assert {:error, error} =
               ExAgent.Coordination.Composition.run(definition, "initial", continuation: config)

      assert inspect(error) =~ "output_validators_without_output_tool"
    end

    test "invalid validators are rejected" do
      assert_raise ArgumentError, fn ->
        ExAgent.new(model: "test", output_validators: [fn x -> x end])
      end

      assert_raise ArgumentError, fn -> ExAgent.new(model: "test", output_validators: :nope) end

      assert_raise ArgumentError, fn ->
        ExAgent.new(model: "test", output_validators: [{:pure, fn _, _ -> :ok end}])
      end
    end

    test "pure validators keep the same veto semantics in a run and a stream" do
      agent =
        ExAgent.new(
          model: %Test{script: ["first"]},
          output_validators: [{:pure, fn "first" -> {:error, :business_rule} end}]
        )

      assert {:error, %ExAgent.RunError{reason: {:output_validation_failed, :business_rule}}} =
               ExAgent.run(agent, "check")

      assert {:error, %ExAgent.RunError{reason: {:output_validation_failed, :business_rule}}} =
               agent |> ExAgent.run_stream("check") |> Enum.to_list() |> List.last()
    end
  end

  describe "Judge" do
    test "the output reviewer sends its feedback and accepts the revision" do
      owner = self()

      reviewer =
        %Test{
          script: [
            fn messages, _params ->
              prompt = last_user_text(messages)
              send(owner, {:review, prompt})
              if prompt =~ "<answer>\nTotal: 42", do: "PASS", else: "FAIL: State the total."
            end
          ]
        }

      criteria = "  States the total.\n\t"
      check = Judge.output_validator(model: reviewer, criteria: criteria)

      tool =
        Tool.new(
          name: "sum",
          parameters_json_schema: %{type: "object"},
          call: fn _, _ -> "42" end
        )

      script = [{:tool_calls, [call("sum", "s1", %{})]}, "Done.", "Total: 42"]
      agent = ExAgent.new(model: %Test{script: script}, tools: [tool], output_validators: [check])

      assert {:ok, %{output: "Total: 42", messages: messages}} = ExAgent.run(agent, "add it up")
      assert [%Part.Retry{content: feedback}] = retries(messages)
      assert feedback =~ "State the total."

      assert_receive {:review, first}
      assert first =~ "Criteria:\n#{criteria}\n\nConversation"
      assert first =~ "User: add it up"
      assert first =~ "Tool sum #1 returned: 42"
      assert first =~ "<answer>\nDone.\n</answer>"
    end

    test "the output validator rejects malformed options at construction" do
      required = [model: %Test{label: "private model data"}, criteria: "private criteria"]

      for {options, message} <- [
            {[on_eror: :fail], "unknown or duplicate Judge.output_validator options: [:on_eror]"},
            {[{"on_error", :fail}], "Judge.output_validator options must be a keyword list"},
            {[on_error: :accept, on_error: :fail],
             "unknown or duplicate Judge.output_validator options: [:on_error]"}
          ] do
        assert_raise ArgumentError, message, fn -> Judge.output_validator(required ++ options) end
      end
    end

    test "a reviewer failure accepts by default or fails when asked to" do
      broken = %Test{script: ["I am not sure.", "Still unsure."]}
      unavailable = %Test{script: [fn -> raise "reviewer unavailable" end]}

      agent = fn reviewer, opts ->
        ExAgent.new(
          model: %Test{script: ["x"]},
          output_validators: [Judge.output_validator([model: reviewer, criteria: "c"] ++ opts)]
        )
      end

      assert {:ok, %{output: "x"}} = ExAgent.run(agent.(broken, []), "go")
      assert {:ok, %{output: "x", request_count: 2}} = ExAgent.run(agent.(unavailable, []), "go")

      assert {:error,
              %ExAgent.RunError{
                reason: {:output_validation_failed, {:judge_failed, :invalid_verdict}}
              }} =
               ExAgent.run(agent.(broken, on_error: :fail), "go")
    end

    test "a second negative verdict after PASS cannot satisfy a strict output review" do
      for reply <- [
            "PASS\nFAIL: missing total",
            "PASS, or FAIL followed by the reason.",
            "**PASS** — Verdict: FAIL",
            ~s(PASS. Verdict: "FAIL"),
            "PASS / (FAIL)",
            "PASS ; FAIL",
            "PASS — check. Verdict → FAIL",
            "PASS. Result: `FAIL`"
          ] do
        reviewer = %Test{script: [reply, reply]}
        check = Judge.output_validator(model: reviewer, criteria: "Total", on_error: :fail)
        agent = ExAgent.new(model: %Test{script: ["draft"]}, output_validators: [check])

        assert {:error,
                %ExAgent.RunError{
                  reason: {:output_validation_failed, {:judge_failed, :invalid_verdict}},
                  partial: %{request_count: 3}
                }} = ExAgent.run(agent, "go")
      end
    end

    test "the output reviewer sees a bounded answer; approver options are checked" do
      owner = self()

      reviewer = %Test{
        script: [
          fn messages, _ ->
            send(
              owner,
              {:review, inspect(messages, limit: :infinity, printable_limit: :infinity)}
            )

            "PASS"
          end
        ]
      }

      check = Judge.output_validator(model: reviewer, criteria: "c", max_transcript_bytes: 2_000)
      big = String.duplicate("a", 100_000)
      agent = ExAgent.new(model: %Test{script: [big]}, output_validators: [check])

      assert {:ok, %{output: ^big}} = ExAgent.run(agent, "go")
      assert_receive {:review, review}
      assert byte_size(review) < 20_000

      assert_raise ArgumentError, fn ->
        Judge.approver(model: reviewer, policy: "p", timeout: 0)
      end
    end

    test "the approver rejects ambiguous options and uses a merged escalation override" do
      defaults = [
        model: %Test{script: ["ASK"]},
        policy: "Ask about labels.",
        escalate: fn _ -> flunk("replaced callback was invoked") end
      ]

      owner = self()

      overrides = [
        escalate: fn call ->
          send(owner, {:asked, call})
          :deny
        end
      ]

      for {options, message} <- [
            {[escalation: :fixture],
             "unknown or duplicate Judge.approver options: [:escalation]"},
            {[{"escalate", :fixture}], "Judge.approver options must be a keyword list"},
            {overrides, "unknown or duplicate Judge.approver options: [:escalate]"}
          ] do
        assert_raise ArgumentError, message, fn -> Judge.approver(defaults ++ options) end
      end

      approve = Judge.approver(Keyword.merge(defaults, overrides))
      request = call("read_label", "r", %{})
      assert approve.(request) == :deny
      assert_received {:asked, ^request}
      refute_received {:asked, _}
    end

    test "the approver allows, denies and escalates tool calls" do
      owner = self()

      reviewer = %Test{
        script: [
          fn messages, _ ->
            prompt = last_user_text(messages)

            cond do
              prompt =~ "/tmp/" -> "ALLOW inside /tmp"
              prompt =~ "rm -rf" -> "**DENY** destructive"
              true -> "ASK not covered"
            end
          end
        ]
      }

      approve =
        Judge.approver(
          model: reviewer,
          policy: "Writes only inside /tmp.",
          escalate: fn call ->
            send(owner, {:escalated, call.args})
            :deny
          end
        )

      assert approve.(call("write", "1", %{"path" => "/tmp/a"})) == :approve
      assert approve.(call("shell", "2", %{"cmd" => "rm -rf /"})) == :deny
      assert approve.(call("write", "3", %{"path" => "/etc/x"})) == :deny
      assert_receive {:escalated, %{"path" => "/etc/x"}}
      refute_receive {:escalated, _}

      write =
        Tool.new(
          name: "write",
          parameters_json_schema: %{type: "object"},
          call: fn _, _ -> "written" end
        )

      perms = ExAgent.Permissions.new!(rules: [{"write", :ask}])

      script = [
        {:tool_calls,
         [call("write", "w1", %{"path" => "/tmp/b"}), call("write", "w2", %{"path" => "/home/x"})]},
        "ok"
      ]

      agent = ExAgent.new(model: %Test{script: script}, tools: [write])

      assert {:ok, %{messages: messages}} =
               ExAgent.run(agent, "go", permissions: perms, approve: approve)

      assert [
               %Part.ToolReturn{tool_call_id: "w1", status: :succeeded},
               %Part.ToolReturn{tool_call_id: "w2", status: :denied}
             ] =
               for(%Request{parts: p} <- messages, %Part.ToolReturn{} = r <- p, do: r)
    end

    test "tool approval reviews the entire object at 8192 bytes and denies a larger one" do
      owner = self()
      args = %{"text" => String.duplicate("x", 8_192 - byte_size(~s({"text":""})))}
      larger = Map.update!(args, "text", &(&1 <> "x"))
      json = Jason.encode!(args)
      assert byte_size(json) == 8_192
      assert byte_size(Jason.encode!(larger)) == 8_193

      reviewer = %Test{
        script: [
          fn messages, _ ->
            send(owner, {:reviewed, last_user_text(messages)})
            "ALLOW"
          end
        ]
      }

      count =
        Tool.new(
          name: "count",
          parameters_json_schema: %{type: "object"},
          call: fn _ctx, values ->
            send(owner, {:counted, values})
            "done"
          end
        )

      calls = [call("count", "fits", json), call("count", "larger", larger)]
      agent = ExAgent.new(model: %Test{script: [{:tool_calls, calls}, "done"]}, tools: [count])
      approve = Judge.approver(model: reviewer, policy: "Allow counting.")
      permissions = ExAgent.Permissions.new!(rules: [{"count", :ask}])

      assert {:ok, %{messages: messages}} =
               ExAgent.run(agent, "count", permissions: permissions, approve: approve)

      assert_receive {:reviewed, prompt}
      assert prompt =~ "<arguments>\n#{json}\n</arguments>"
      assert_receive {:counted, ^args}
      refute_received {:reviewed, _}
      refute_received {:counted, _}

      assert [{"fits", :succeeded}, {"larger", :denied}] ==
               for(
                 %Request{parts: parts} <- messages,
                 %Part.ToolReturn{} = r <- parts,
                 do: {r.tool_call_id, r.status}
               )
    end

    test "an oversized call is passed intact to the configured decision maker" do
      owner = self()

      reviewer = %Test{
        script: [
          fn _, _ ->
            send(owner, :reviewed)
            "DENY"
          end
        ]
      }

      approve =
        Judge.approver(
          model: reviewer,
          policy: "Review.",
          escalate: fn original ->
            send(owner, {:escalated, original})
            :approve
          end
        )

      original = call("count", "large", Jason.encode!(%{"text" => String.duplicate("é", 4_096)}))
      assert approve.(original) == :approve
      assert_receive {:escalated, ^original}
      refute_received :reviewed
    end

    test "invalid arguments cannot receive a model verdict" do
      owner = self()

      reviewer = %Test{
        script: [
          fn _, _ ->
            send(owner, :reviewed)
            "ALLOW"
          end
        ]
      }

      approve = Judge.approver(model: reviewer, policy: "Allow counting.")

      for args <- [%{"value" => self()}, "invalid JSON", "[]"] do
        assert approve.(call("count", "invalid", args)) == :deny
      end

      refute_received :reviewed
    end

    test "an ambiguous Unicode approval is retried before dispatching a tool" do
      owner = self()

      reviewer = %Test{
        script: [
          "ALLOW→DENY",
          fn _, _ ->
            send(owner, :asked_again)
            "DENY"
          end
        ]
      }

      tool =
        Tool.new(
          name: "write",
          parameters_json_schema: %{type: "object"},
          call: fn _, _ ->
            send(owner, :wrote)
            "done"
          end
        )

      model = %Test{script: [{:tool_calls, [call("write", "w1", %{})]}, "done"]}
      agent = ExAgent.new(model: model, tools: [tool])
      approve = Judge.approver(model: reviewer, policy: "Review writes.")
      permissions = ExAgent.Permissions.new!(rules: [{"write", :ask}])

      assert {:ok, result} = ExAgent.run(agent, "go", permissions: permissions, approve: approve)
      refute_received :wrote
      assert_received :asked_again

      assert Enum.any?(result.messages, fn message ->
               Enum.any?(message.parts, &match?(%Part.ToolReturn{status: :denied}, &1))
             end)
    end

    test "verdicts are parsed leniently but only known labels count" do
      labels = ~w(PASS FAIL)
      assert {:ok, "PASS", ""} = Judge.parse("**PASS**", labels)
      assert {:ok, "FAIL", "add sources"} = Judge.parse("Fail - add sources", labels)
      assert {:ok, "PASS", ""} = Judge.parse("pass.", labels)
      assert {:ok, "FAIL", "missing total"} = Judge.parse("Verdict: FAIL — missing total", labels)
      assert {:ok, "FAIL", "✅ válido"} = Judge.parse("FAIL — ✅ válido", labels)
      assert {:ok, "PASS", "bien"} = Judge.parse("PASS—bien", labels)
      assert {:ok, "ALLOW", "ok"} = Judge.parse("  **ALLOW**: ok\r\n", ~w(ALLOW DENY ASK))

      assert {:ok, "DENY", "not permitted"} =
               Judge.parse("DENY\nnot permitted", ~w(ALLOW DENY ASK))

      assert {:ok, "FAIL", ""} = Judge.parse("Result: **FAIL**", labels)

      for {reply, word, reason} <- [
            {"`FAIL`: add the total", "FAIL", "add the total"},
            {"_FAIL_ — add the total", "FAIL", "add the total"},
            {"__PASS__", "PASS", ""},
            {"Verdict: `pass`.", "PASS", ""}
          ] do
        assert Judge.parse(reply, labels) == {:ok, word, reason}
      end

      # Regressions: a leading word that merely starts like a label is not a verdict.
      for reply <- [
            "Maybe",
            "",
            "Pass-fail check: FAIL",
            "PASS… FAIL",
            "**PASS**?",
            "pass/fail: FAIL",
            "PASS?\nFAIL: no",
            "FAILED",
            "`FAILED`",
            "FAIL_SAFE",
            "`PASS`?"
          ] do
        assert {:error, :invalid_verdict} = Judge.parse(reply, labels), reply
      end

      for reply <- [
            "Allow? No: DENY",
            "ALLOW→DENY",
            "ALLOW\u200BDENY",
            "ALLOW*DENY",
            "**ALLOW**→DENY",
            "ALLOW\u2028ASK",
            "Allow-list does not cover this. DENY",
            "Allowed",
            "`ALLOW`",
            "_ASK_"
          ] do
        assert {:error, :invalid_verdict} = Judge.parse(reply, ~w(ALLOW DENY ASK)), reply
      end
    end

    test "a reviewer FAIL in inline code rejects the answer on the first review" do
      owner = self()

      reviewer = %Test{
        script: [
          fn _, _ ->
            send(owner, :reviewed_answer)
            "`FAIL`: include the total"
          end
        ]
      }

      check = Judge.output_validator(model: reviewer, criteria: "Include the total.")

      agent =
        ExAgent.new(model: %Test{label: "missing"}, output_validators: [check], output_retries: 0)

      assert {:error,
              %ExAgent.RunError{
                reason: {:output_retries_exhausted, _},
                partial: partial
              }} = ExAgent.run(agent, "Give the total.")

      assert [%Part.Retry{content: feedback}] = retries(partial.messages)
      assert feedback =~ "include the total"
      assert_received :reviewed_answer
      refute_received :reviewed_answer
    end

    test "a format retry continues the reviewer's model and the next verdict starts fresh" do
      reviewer = %Test{
        script: [
          fn messages, _ ->
            if last_user_text(messages) =~ "<answer>\ntotal 3",
              do: "PASS",
              else: "The answer looks incomplete."
          end,
          fn messages, _ ->
            if last_user_text(messages) =~ "did not follow the format",
              do: "FAIL: add the total",
              else: "Missing reminder."
          end
        ]
      }

      check = Judge.output_validator(model: reviewer, criteria: "c")
      agent = ExAgent.new(model: %Test{script: ["x", "total 3"]}, output_validators: [check])

      assert {:ok, %{output: "total 3", messages: messages, request_count: 5}} =
               ExAgent.run(agent, "go")

      assert [%Part.Retry{content: feedback}] = retries(messages)
      assert feedback =~ "add the total"
    end

    test "an answer is not accepted unreviewed when the run's limits stop the reviewer" do
      reviewer = %Test{script: ["FAIL: wrong"]}
      check = Judge.output_validator(model: reviewer, criteria: "c")
      limits = %ExAgent.UsageLimits{request_limit: 1}

      agent =
        ExAgent.new(model: %Test{script: ["x"]}, output_validators: [check], usage_limits: limits)

      assert {:error,
              %ExAgent.RunError{
                reason:
                  {:output_validation_failed, {:judge_failed, {:usage_limit_exceeded, _, _}}}
              }} =
               ExAgent.run(agent, "go")

      slow = %Test{script: [fn _, _ -> Process.sleep(300) && "PASS" end]}
      check = Judge.output_validator(model: slow, criteria: "c")
      agent = ExAgent.new(model: %Test{script: ["x"]}, output_validators: [check])
      deadline = System.monotonic_time(:millisecond) + 150

      assert {:error, %ExAgent.RunError{reason: reason}} =
               ExAgent.run(agent, "go", deadline: deadline)

      assert reason in [
               :deadline_exceeded,
               {:output_validation_failed, {:judge_failed, :deadline_exceeded}}
             ]
    end

    test "strict accounting can stop the reviewer even when reviewer errors are accepted" do
      owner = self()

      cost_cases =
        for {price, reason} <- [
              {:unknown, :cost_unknown},
              {{:error, :price_missing}, {:cost_estimation_failed, :price_missing}},
              {:invalid, :invalid_cost_estimate}
            ] do
          estimate = fn
            %Test{label: "reviewer"}, _usage -> price
            %Test{}, _usage -> 1
          end

          {%Usage{input_tokens: 2, output_tokens: 1}, %UsageLimits{max_budget_cents: 9},
           [estimate_cost: estimate], reason}
        end

      missing_input =
        {%Usage{input_tokens: nil, output_tokens: 1}, %UsageLimits{input_tokens_limit: 9}, [],
         {:accounting_unavailable, "input", :missing}}

      for {usage, limits, opts, reason} <- [missing_input | cost_cases] do
        reviewer = %Test{
          label: "reviewer",
          script: [
            fn ->
              send(owner, :reviewed)

              ExAgent.Message.new_response([%Part.Text{content: "PASS"}],
                usage: usage,
                finish_reason: :stop
              )
            end
          ]
        }

        check = Judge.output_validator(model: reviewer, criteria: "c")

        agent =
          ExAgent.new(
            model: %Test{
              usage: %ExAgent.Message.Usage{input_tokens: 1, output_tokens: 1},
              label: "draft"
            },
            output_validators: [check],
            usage_limits: limits
          )

        assert {:error,
                %ExAgent.RunError{
                  reason: {:output_validation_failed, {:judge_failed, ^reason}},
                  partial: %{request_count: 2, status: :failed, output: nil}
                }} = ExAgent.run(agent, "go", opts)

        assert_received :reviewed
        refute_received :reviewed
      end
    end
  end

  describe "Advisor" do
    test "the agent consults the advisor with a transcript, within a use limit" do
      owner = self()

      advisor_model = %Test{
        usage: %ExAgent.Message.Usage{input_tokens: 1, output_tokens: 1},
        script: [
          fn messages, _ ->
            send(owner, {:advisor_prompt, last_user_text(messages)})
            "Check the invoice dates first."
          end
        ]
      }

      advisor = ExAgent.Tool.Advisor.new(model: advisor_model, max_uses: 1)

      script = [
        {:tool_calls, [call("consult_advisor", "a1", %{question: "What should I check?"})]},
        {:tool_calls, [call("consult_advisor", "a2", %{"question" => "And then?"})]},
        "Checked the dates."
      ]

      agent =
        ExAgent.new(
          model: %Test{
            usage: %ExAgent.Message.Usage{input_tokens: 1, output_tokens: 1},
            script: script
          },
          tools: [advisor]
        )

      assert {:ok, %{output: "Checked the dates.", messages: messages, usage: usage}} =
               ExAgent.run(agent, "audit invoices")

      assert [first, second] =
               for(%Request{parts: p} <- messages, %Part.ToolReturn{} = r <- p, do: r.content)

      assert first == "Check the invoice dates first."
      assert second =~ "advisor limit"

      assert_receive {:advisor_prompt, prompt}
      assert prompt =~ "User: audit invoices"
      assert prompt =~ "The agent asks:\nWhat should I check?"
      refute_receive {:advisor_prompt, _}

      # The advisor's request is counted in the run's usage (3 executor + 1 advisor requests).
      assert usage.input_tokens == 4
    end

    test "parallel calls in one response respect max_uses" do
      owner = self()

      advisor_model = %Test{
        script: [
          fn _, _ ->
            send(owner, :consulted)
            "advice"
          end
        ]
      }

      advisor = ExAgent.Tool.Advisor.new(model: advisor_model, max_uses: 1)
      calls = for n <- 1..3, do: call("consult_advisor", "a#{n}", %{"question" => "q#{n}"})
      agent = ExAgent.new(model: %Test{script: [{:tool_calls, calls}, "done"]}, tools: [advisor])

      assert {:ok, %{messages: messages}} = ExAgent.run(agent, "go")
      assert_receive :consulted
      refute_receive :consulted, 50

      assert ["advice", limit, limit] =
               for(%Request{parts: p} <- messages, %Part.ToolReturn{} = r <- p, do: r.content)

      assert limit =~ "advisor limit"
    end

    test "a slow advisor is not cut by the run's tool_timeout" do
      slow = %Test{script: [fn _, _ -> Process.sleep(300) && "Check the logs." end]}
      advisor = ExAgent.Tool.Advisor.new(model: slow)
      assert advisor.timeout == 125_000

      script = [{:tool_calls, [call("consult_advisor", "a1", %{"question" => "q"})]}, "done"]
      agent = ExAgent.new(model: %Test{script: script}, tools: [advisor], tool_timeout: 100)

      assert {:ok, %{output: "done", messages: messages}} = ExAgent.run(agent, "go")
      assert Enum.any?(messages, &(inspect(&1) =~ "Check the logs."))
      assert_raise ArgumentError, fn -> ExAgent.Tool.Advisor.new(model: slow, timeout: 0) end
    end

    test "a failing advisor does not fail the run" do
      advisor = ExAgent.Tool.Advisor.new(model: %Test{script: [fn _, _ -> raise "down" end]})

      script = [
        {:tool_calls, [call("consult_advisor", "a1", %{"question" => "q"})]},
        "done alone"
      ]

      agent = ExAgent.new(model: %Test{script: script}, tools: [advisor])

      assert {:ok, %{output: "done alone", messages: messages}} = ExAgent.run(agent, "go")

      assert [%Part.ToolReturn{status: :tool_error, content: note}] =
               for(%Request{parts: p} <- messages, %Part.ToolReturn{} = r <- p, do: r)

      assert note =~ "The advisor is unavailable"
      assert note =~ "Continue on your own."
    end

    test "a failed consultation counts toward max_uses" do
      owner = self()

      down = %Test{
        script: [
          fn _, _ ->
            send(owner, :consulted)
            raise "down"
          end
        ]
      }

      advisor = ExAgent.Tool.Advisor.new(model: down, max_uses: 1)

      script = [
        {:tool_calls, [call("consult_advisor", "a1", %{"question" => "q1"})]},
        {:tool_calls, [call("consult_advisor", "a2", %{"question" => "q2"})]},
        "done alone"
      ]

      agent = ExAgent.new(model: %Test{script: script}, tools: [advisor])
      assert {:ok, %{output: "done alone", messages: messages}} = ExAgent.run(agent, "go")
      assert_receive :consulted
      refute_receive :consulted, 0

      assert [%Part.ToolReturn{status: :tool_error}, %Part.ToolReturn{content: limit}] =
               for(%Request{parts: p} <- messages, %Part.ToolReturn{} = r <- p, do: r)

      assert limit =~ "advisor limit"
    end

    test "invalid options are rejected" do
      model = %Test{label: "private configuration"}

      for {opts, message} <- [
            {[model: model, max_use: 1], "unknown or duplicate Advisor options: [:max_use]"},
            {[model: model, max_uses: 3, max_uses: 1],
             "unknown or duplicate Advisor options: [:max_uses]"},
            {[{"max_uses", 1}, {:model, model}], "Advisor options must be a keyword list"}
          ] do
        assert_raise ArgumentError, message, fn -> Tool.Advisor.new(opts) end
      end

      assert_raise ArgumentError, fn -> ExAgent.Tool.Advisor.new(model: "test", max_uses: 0) end

      assert_raise ArgumentError, "missing required Advisor options: [:model]", fn ->
        ExAgent.Tool.Advisor.new([])
      end
    end
  end

  test "a transcript that fits keeps its original entries verbatim" do
    receipt = String.duplicate("é", 220) <> " EXACT_87 " <> String.duplicate("é", 250)

    messages = [
      %Request{parts: [%Part.User{content: "Find the total"}]},
      %Request{
        parts: [%Part.ToolReturn{tool_name: "read", tool_call_id: "c", content: receipt}]
      },
      %Response{parts: [%Part.Text{content: "Done"}]}
    ]

    expected = "User: Find the total\n\nTool read returned: #{receipt}\n\nAssistant: Done"
    assert byte_size(expected) == 1009

    for budget <- [1024, byte_size(expected)] do
      assert Transcript.render(messages, budget) == expected
    end

    budget = byte_size(expected) - 1
    shortened = Transcript.render(messages, budget)
    assert shortened =~ "bytes omitted"
    assert String.valid?(shortened) and byte_size(shortened) <= budget
  end

  test "shortening a multibyte assistant entry preserves UTF-8 and uses a neutral notice" do
    answer = "START " <> String.duplicate("🌍", 2_000) <> " END"
    text = Transcript.render([%Response{parts: [%Part.Text{content: answer}]}], 1024)
    assert String.valid?(text) and byte_size(text) <= 1024
    assert String.starts_with?(text, "Assistant: START") and String.ends_with?(text, "END")
    assert text =~ ~r/\[\.\.\. \d+ of \d+ bytes omitted \.\.\.\]/
    refute text =~ "tool result"
  end

  test "transcripts keep the current task in a multi-turn conversation" do
    big = String.duplicate("y", 3_000)

    messages = [
      %Request{parts: [%Part.User{content: "OLD TASK"}]},
      %Response{parts: [%Part.Text{content: "old answer"}]},
      %Request{parts: [%Part.User{content: "CURRENT TASK"}]},
      %Request{parts: [%Part.ToolReturn{tool_name: "a", tool_call_id: "1", content: big}]},
      %Request{parts: [%Part.ToolReturn{tool_name: "b", tool_call_id: "2", content: big}]}
    ]

    text = Transcript.render(messages, 4_096)
    assert byte_size(text) <= 4_096
    assert text =~ "User: CURRENT TASK"
    assert text =~ "Tool b returned"
    assert text =~ "entries omitted"
  end

  test "a long task leaves room for the receipt used to answer it" do
    task = "Audit invoice " <> String.duplicate("é", 1_000) <> " END_TASK"

    messages = [
      %Request{parts: [%Part.User{content: task}]},
      %Response{parts: [%Part.ToolCall{tool_name: "read", tool_call_id: "c", args: %{}}]},
      %Request{
        parts: [
          %Part.ToolReturn{
            tool_name: "read",
            tool_call_id: "c",
            content: "RECEIPT_REF_721 total 120"
          }
        ]
      },
      %Response{parts: [%Part.Text{content: "120"}]}
    ]

    text = Transcript.render(messages, 1_024)
    assert byte_size(text) <= 1_024 and String.valid?(text)

    assert text =~
             ~r/^User: Audit invoice .*bytes omitted.*END_TASK.*Assistant called read.*Tool read #1 returned: RECEIPT_REF_721 total 120.*Assistant: 120$/s
  end

  test "transcript pairs reused opaque IDs within each response without printing them" do
    id = String.duplicate("raw\n", 2_560)
    call = %Response{parts: [%Part.ToolCall{tool_name: "read", tool_call_id: id, args: %{}}]}

    result = %Request{
      parts: [%Part.ToolReturn{tool_name: "read", tool_call_id: id, content: "ok"}]
    }

    text = Transcript.render([result, call, result, call, result], 256)
    assert text =~ "Tool read returned: ok"
    assert text =~ "Assistant called read #1 with {}\n\nTool read #1 returned: ok"
    assert text =~ "Assistant called read #2 with {}\n\nTool read #2 returned: ok"
    refute text =~ "raw"
    assert byte_size(text) <= 256
  end

  test "a task that fits stays whole when only older activity competes for space" do
    task = String.duplicate("x", 900)

    messages = [
      %Response{parts: [%Part.Text{content: String.duplicate("z", 2_000)}]},
      %Request{parts: [%Part.User{content: task}]}
    ]

    assert Transcript.render(messages, 1_024) == "[1 entries omitted]\n\nUser: " <> task
  end

  test "a task before an oversized suffix keeps half the budget and the latest receipt" do
    receipt = String.duplicate("r", 331)

    messages = [
      %Request{
        parts: [
          %Part.ToolReturn{tool_name: "read", tool_call_id: "c", content: %{"total" => 120}}
        ]
      },
      %Request{parts: [%Part.User{content: String.duplicate("x", 1_000)}]},
      %Response{parts: [%Part.Text{content: String.duplicate("a", 750)}]},
      %Response{parts: [call("read", "c", %{})]},
      %Request{parts: [%Part.ToolReturn{tool_name: "read", tool_call_id: "c", content: receipt}]},
      %Response{parts: [%Part.Text{content: "120"}]}
    ]

    expected =
      Enum.join(
        [
          "[1 entries omitted]",
          "User: " <> String.duplicate("x", 230),
          "[... 534 of 1006 bytes omitted ...]",
          String.duplicate("x", 236),
          "[2 entries omitted]",
          "Tool read #1 returned: " <> receipt,
          "Assistant: 120"
        ],
        "\n\n"
      )

    assert Transcript.render(messages, 1_024) == expected
  end

  test "transcripts are bounded, keep the task and skip provider replay data" do
    messages = [
      %Request{parts: [%Part.User{content: "Find the bug."}]},
      %Response{
        parts: [
          %Part.Thinking{content: "secret reasoning", signature: "sig"},
          %Part.Text{content: "Looking."}
        ]
      }
      | for n <- 1..200 do
          %Request{
            parts: [
              %Part.ToolReturn{
                tool_name: "read",
                tool_call_id: "r#{n}",
                content: String.duplicate("x", 300)
              }
            ]
          }
        end
    ]

    text = Transcript.render(messages, 4_000)
    assert byte_size(text) <= 4_000
    assert text =~ ~r/^User: Find the bug\./
    assert text =~ ~r/\[\d+ entries omitted\]/
    refute text =~ "secret reasoning"
    assert String.ends_with?(text, String.duplicate("x", 300))
  end
end
