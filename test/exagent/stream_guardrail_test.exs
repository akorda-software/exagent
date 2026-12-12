defmodule ExAgent.StreamGuardrailTest do
  use ExUnit.Case, async: true

  alias ExAgent.{Fixture, Guardrail, Message, RequestError, RunError}
  alias ExAgent.Message.{Part, Usage}
  alias ExAgent.Models.Test

  @tag :tmp_dir
  test "veto closes the adapter and withholds the entire rejected window", %{tmp_dir: dir} do
    parent = self()
    usage = %Usage{input_tokens: 7, output_tokens: 3}

    rule =
      Guardrail.stream(
        "tripwire",
        fn
          %{text: "PRIVATE!"} -> {:tripwire, "test"}
          _ -> :ok
        end,
        max_bytes: 8
      )

    script =
      Test.stream(
        [
          text_delta: "approved",
          usage: usage,
          text_delta: "PRI",
          text_delta: "VATE!",
          await: fn -> send(parent, :pulled_after_veto) end
        ],
        {:finish,
         Message.new_response([%Part.Text{content: "unreachable"}], finish_reason: :stop)}
      )

    path = Path.join(dir, "stream.json")
    {:ok, fixture} = Fixture.open(path, mode: :record, stream_events: :verbatim)

    events =
      script
      |> agent([rule])
      |> ExAgent.run_stream("say it", fixture: fixture, estimate_cost: fn _ -> 42 end)
      |> Enum.to_list()

    assert [{:text_delta, %{text: "approved"}}] =
             Enum.filter(events, &match?({:text_delta, _}, &1))

    assert {:error,
            %RunError{reason: {:guardrail_tripped, "tripwire", :stream, "test"}, partial: partial}} =
             List.last(events)

    assert [%Part.Text{content: "approved"}] = partial.pending_response.parts
    assert partial.usage_status == :partial
    assert partial.cost_status == :unknown
    assert partial.usage.input_tokens == 7
    assert partial.usage.output_tokens == 3
    refute_received :pulled_after_veto
    refute inspect(events) =~ "PRIVATE"
    assert Fixture.close(fixture) == {:error, :not_written}
    refute File.exists?(path)
  end

  test "a stalled next pull cannot postpone review or delivery of the pending window" do
    parent = self()

    rule =
      Guardrail.stream(
        "timed",
        fn value ->
          send(parent, {:reviewed, value})
          :ok
        end,
        max_bytes: 64,
        max_ms: 100
      )

    script =
      Test.stream(
        [
          commentary_delta: "thinking aloud ",
          text_delta: "answer",
          await: fn ->
            send(parent, {:waiting, self()})
            receive do: (:continue -> :ok)
          end
        ],
        {:finish,
         Message.new_response(
           [
             %Part.Text{content: "thinking aloud ", phase: :commentary},
             %Part.Text{content: "answer"}
           ],
           finish_reason: :stop
         )}
      )

    task =
      Task.async(fn ->
        script
        |> agent([rule])
        |> ExAgent.run_stream("say it")
        |> Stream.each(&send(parent, {:event, &1}))
        |> Enum.to_list()
      end)

    assert_receive {:waiting, producer}, 1000

    try do
      assert_receive {:reviewed, %{text: "answer", commentary: "thinking aloud "}}, 500
      assert_receive {:event, {:commentary_delta, %{text: "thinking aloud "}}}, 500
      assert_receive {:event, {:text_delta, %{text: "answer"}}}, 500
    after
      send(producer, :continue)
    end

    assert {:result, %{output: "answer"}} = task |> Task.await() |> List.last()
    refute_received {:reviewed, _}
  end

  test "the narrowest byte limit splits a large delta on UTF-8 boundaries before either check" do
    parent = self()

    rules =
      for {name, bytes} <- [{"first", 12}, {"second", 4}] do
        Guardrail.stream(
          name,
          fn value ->
            send(parent, {name, value})
            :ok
          end,
          max_bytes: bytes
        )
      end

    text = "ab🙂cdEF"
    script = Test.stream([text_delta: text], {:finish, answer(text)})
    events = script |> agent(rules) |> ExAgent.run_stream("say it") |> Enum.to_list()

    assert for({:text_delta, %{text: text}} <- events, do: text) == ["ab", "🙂", "cdEF"]

    for chunk <- ["ab", "🙂", "cdEF"], name <- ["first", "second"] do
      assert_receive {^name, %{text: ^chunk, commentary: ""}}
    end

    refute_received {_, %{text: _, commentary: _}}
    assert {:result, %{output: ^text}} = List.last(events)
  end

  test "a terminal answer and an error partial cannot replace reviewed deltas without another check" do
    rule = reject_private()
    private = answer("PRIVATE")

    for terminal <- [
          {:finish, private},
          {:error, %RequestError{provider: :test, reason: :closed, partial_response: private}}
        ] do
      events =
        fn _, _ -> Test.stream([text_delta: "OK"], terminal) end
        |> agent([rule])
        |> ExAgent.run_stream("say it")
        |> Enum.to_list()

      assert {:error, %RunError{reason: {:guardrail_tripped, "tripwire", :stream, nil}}} =
               List.last(events)

      refute inspect(events) =~ "PRIVATE"
      refute Enum.any?(events, &match?({:model_response, _}, &1))
    end
  end

  test "terminal equivalence covers each phase across accepted windows" do
    parent = self()

    rule =
      Guardrail.stream(
        "phases",
        fn value ->
          send(parent, {:window, value})
          if value.commentary == "okSECRET", do: {:tripwire, nil}, else: :ok
        end,
        max_bytes: 8,
        max_ms: 1_000
      )

    deltas = [
      commentary_delta: "ok",
      text_delta: "SECRET",
      commentary_delta: "tail",
      text_delta: "end"
    ]

    matching =
      Message.new_response(
        [
          %Part.Text{phase: :commentary, content: "oktail"},
          %Part.Text{content: "SEC"},
          %Part.Text{content: "RETend"}
        ],
        finish_reason: :stop
      )

    changed =
      Message.new_response(
        [%Part.Text{phase: :commentary, content: "okSECRET"}, %Part.Text{content: "SECRETend"}],
        finish_reason: :stop
      )

    for {terminal, expected} <- [{matching, :result}, {changed, :error}] do
      events =
        fn _, _ -> Test.stream(deltas, {:finish, terminal}) end
        |> agent([rule])
        |> ExAgent.run_stream("say it")
        |> Enum.to_list()

      assert_receive {:window, %{text: "SECRET", commentary: "ok"}}
      assert_receive {:window, %{text: "end", commentary: "tail"}}

      case expected do
        :result ->
          assert {:result, %{output: "SECRETend"}} = List.last(events)

        :error ->
          assert_receive {:window, %{text: "", commentary: "okSECRET"}}

          assert {:error, %RunError{reason: {:guardrail_tripped, "phases", :stream, nil}}} =
                   List.last(events)
      end

      refute_received {:window, _}
      refute inspect(events) =~ "okSECRET"
    end
  end

  test "terminal equivalence includes the final bytes of each phase after a digest batch" do
    parent = self()

    rule =
      Guardrail.stream(
        "phases",
        fn value ->
          send(parent, {:window, value})
          :ok
        end,
        max_bytes: 32,
        max_ms: 1_000
      )

    deltas =
      for index <- 1..9, type <- [:text_delta, :commentary_delta] do
        {type, String.duplicate(if(type == :text_delta, do: "T", else: "C"), 31) <> "#{index}"}
      end

    text = deltas |> Keyword.get_values(:text_delta) |> Enum.join()
    commentary = deltas |> Keyword.get_values(:commentary_delta) |> Enum.join()

    terminal =
      Message.new_response(
        [%Part.Text{phase: :commentary, content: commentary}, %Part.Text{content: text}],
        finish_reason: :stop
      )

    events =
      Test.stream(deltas, {:finish, terminal})
      |> agent([rule])
      |> ExAgent.run_stream("say it")
      |> Enum.to_list()

    assert {:result, %{output: ^text}} = List.last(events)

    for {type, chunk} <- deltas do
      value =
        if type == :text_delta,
          do: %{text: chunk, commentary: ""},
          else: %{text: "", commentary: chunk}

      assert_received {:window, ^value}
    end

    refute_received {:window, _}
  end

  @tag :tmp_dir
  test "a recorded terminal is reviewed in both modes and on replay", %{tmp_dir: dir} do
    path = Path.join(dir, "stream.json")
    original = agent(fn _, _ -> answer("PRIVATE") end, [])
    {:ok, fixture} = Fixture.open(path, mode: :record, stream_events: :verbatim)

    assert {:result, %{output: "PRIVATE"}} =
             original |> ExAgent.run_stream("say it", fixture: fixture) |> Enum.at(-1)

    assert {:ok, %{recorded: 1}} = Fixture.close(fixture)
    {:ok, replay} = Fixture.open(path)
    guarded = %{original | capabilities: [reject_private()]}

    events = guarded |> ExAgent.run_stream("say it", fixture: replay) |> Enum.to_list()
    assert {:error, %RunError{reason: {:guardrail_tripped, _, :stream, nil}}} = List.last(events)
    refute inspect(events) =~ "PRIVATE"
    assert {:ok, %{hits: 1}} = Fixture.close(replay)

    {:ok, record} = Fixture.open(path, mode: :record)

    assert {:error, %RunError{reason: {:guardrail_tripped, _, :stream, nil}}} =
             ExAgent.run(guarded, "say it", fixture: record)

    assert Fixture.close(record) == {:error, :not_written}
    assert File.read!(path) =~ "PRIVATE"
  end

  @tag :tmp_dir
  test "cassette redactions provide no unreviewed text to the caller or the file", %{tmp_dir: dir} do
    path = Path.join(dir, "stream.json")
    guarded = agent(answer("reviewed"), [reject_private()])

    for opts <- [
          [redact_response: fn _ -> answer("PRIVATE") end],
          [stream_events: fn {:text_delta, _} -> {:text_delta, "PRIVATE"} end]
        ] do
      {:ok, fixture} = Fixture.open(path, [mode: :record] ++ opts)
      events = guarded |> ExAgent.run_stream("say it", fixture: fixture) |> Enum.to_list()

      assert {:error, %RunError{reason: {:guardrail_tripped, _, :stream, nil}}} =
               List.last(events)

      refute inspect(events) =~ "PRIVATE"
      assert Fixture.close(fixture) == {:error, :not_written}
      refute File.exists?(path)
    end
  end

  test "a broken stream check fails closed and keeps its returned text private" do
    check = Guardrail.stream("broken", fn %{text: text} -> {:error, text} end, max_bytes: 4)
    definition = agent(fn _, _ -> answer("PRIVATE") end, [check])
    events = definition |> ExAgent.run_stream("say it") |> Enum.to_list()

    assert {:error,
            %RunError{reason: {:capability_failed, Guardrail, :stream, :guardrail_check_failed}}} =
             List.last(events)

    refute inspect(events) =~ "PRIV"
  end

  defp reject_private do
    Guardrail.stream("tripwire", fn
      %{text: "PRIVATE"} -> {:tripwire, nil}
      _ -> :ok
    end)
  end

  defp answer(text), do: Message.new_response([%Part.Text{content: text}], finish_reason: :stop)

  defp agent(script, rules), do: ExAgent.new(model: %Test{script: [script]}, capabilities: rules)
end
