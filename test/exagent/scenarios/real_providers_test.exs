defmodule ExAgent.Scenarios.RealProvidersTest do
  @moduledoc """
  Real wire-format checks against provider APIs. Excluded by default (`:integration`).

  Each provider runs only when it is selected *and* its key is in the environment;
  otherwise its tests skip with the reason. `EXAGENT_LIVE_PROVIDERS` is a comma list
  and defaults to `openai,anthropic`; Google and OpenRouter run only when they are
  listed explicitly.

  | Provider | Model | Profile | Key |
  |---|---|---|---|
  | `openai` | `openai:gpt-6-luna` (reasoning effort `low`) | `:openai_responses_v1` | `OPENAI_API_KEY` |
  | `anthropic` | `anthropic:claude-haiku-5-5` (reasoning disabled) | `:anthropic_messages_v1` | `ANTHROPIC_API_KEY` |
  | `google` | `google:gemini-3.5-flash-lite` (reasoning effort `low`) | `:gemini_v1` | `GOOGLE_API_KEY` |
  | `openrouter` | nine vendor slugs | `:openrouter_chat_tools_v1` | `OPENROUTER_API_KEY` |

  Prefer the runner, which loads only the selected keys from a 0600 dotenv and
  redacts them from the output:

      python3 test/support/live_qualification/run.py --live --suite integration \\
        --providers openai,anthropic --dotenv .env

  These tests catch wire and integration defects the offline fixtures cannot; they
  are not a substitute for the per-profile qualification in
  `test/support/live_qualification`.
  """

  use ExUnit.Case, async: true

  alias ExAgent.{Handoff, Message, Models, Tool, UsageLimits}
  alias ExAgent.Message.Part
  alias ExAgent.Test.{LiveCitations, TestingAuditCore, WAV}

  @moduletag :integration

  # Direct providers: no sampling controls (Responses rejects them; Claude Haiku 5.5
  # rejects a non-default temperature).
  @direct [
    %{
      provider: "openai",
      key: "OPENAI_API_KEY",
      model: "openai:gpt-6-luna",
      opts: [reasoning_effort: "low"],
      profile: :openai_responses_v1,
      mode: :enabled,
      native: true
    },
    %{
      provider: "anthropic",
      key: "ANTHROPIC_API_KEY",
      model: "anthropic:claude-haiku-5-5",
      opts: [reasoning_mode: :disabled],
      profile: :anthropic_messages_v1,
      mode: :disabled,
      native: false
    },
    %{
      provider: "google",
      key: "GOOGLE_API_KEY",
      model: "google:gemini-3.5-flash-lite",
      opts: [reasoning_effort: "low"],
      profile: :gemini_v1,
      mode: :enabled,
      native: false
    }
  ]

  @openrouter [
    "deepseek/deepseek-v4-flash",
    "minimax/minimax-m3",
    "xiaomi/mimo-v2.5",
    "anthropic/claude-haiku-4.5",
    "google/gemini-3.1-flash-lite",
    "openai/gpt-5.4-nano",
    "z-ai/glm-4.7-flash",
    "moonshotai/kimi-k2.7-code",
    "qwen/qwen3.7-plus"
  ]

  # `EXAGENT_LIVE_OPENROUTER_MODELS` (comma list) narrows the OpenRouter slugs.
  @openrouter_selected "EXAGENT_LIVE_OPENROUTER_MODELS"
                       |> System.get_env(Enum.join(@openrouter, ","))
                       |> String.split(",", trim: true)
                       |> Enum.map(&String.trim/1)

  @keys %{
    "openai" => "OPENAI_API_KEY",
    "anthropic" => "ANTHROPIC_API_KEY",
    "google" => "GOOGLE_API_KEY",
    "openrouter" => "OPENROUTER_API_KEY"
  }

  # Selection and keys are read when the file compiles, at the start of the run:
  # ExUnit cannot skip from `setup`.
  @selected "EXAGENT_LIVE_PROVIDERS"
            |> System.get_env("openai,anthropic")
            |> String.split(",", trim: true)
            |> Enum.map(&String.trim/1)

  skip_reason = fn provider ->
    key = Map.fetch!(@keys, provider)

    cond do
      provider not in @selected ->
        "#{provider} not selected (EXAGENT_LIVE_PROVIDERS=#{Enum.join(@selected, ",")})"

      System.get_env(key) in ["", nil] ->
        "#{key} not set"

      true ->
        nil
    end
  end

  # ---------------------------------------------------------------------------
  # Direct providers: the K7 profiles against their own APIs.
  # ---------------------------------------------------------------------------
  for spec <- @direct do
    @spec_data spec

    describe "#{spec.model}" do
      @describetag provider: spec.provider
      if reason = skip_reason.(spec.provider), do: @describetag(skip: reason)

      test "profile resolves offline" do
        model = direct_model(@spec_data)
        assert model.profile == @spec_data.profile
        assert model.reasoning_mode == @spec_data.mode
      end

      test "basic run, normalized usage and native continuation" do
        assert {:ok, result} = ExAgent.run(direct_agent(@spec_data), "Reply with exactly: pong")
        assert result.output =~ ~r/pong/i
        assert result.status == :succeeded
        assert result.usage.accounting["quality"] == "normalized"
        assert result.usage.input_tokens > 0 and result.usage.output_tokens > 0
        assert_native_continuations(result.messages, @spec_data)
      end

      for mode <- [:buffered, :streaming] do
        @tag :citations
        if System.get_env("EXAGENT_LIVE_CITATIONS") != "1",
          do: @tag(skip: "select the live qualification runner's citations suite")

        test "qualifies native document citations over #{mode}" do
          LiveCitations.qualify(@spec_data, unquote(mode))
        end
      end

      if spec.provider == "google" do
        @tag :gemini_audio
        test "streams the number of beeps in a synthetic WAV attachment" do
          agent = direct_agent(@spec_data, usage_limits: %UsageLimits{request_limit: 1})

          assert {:ok, %{output: answer, request_count: 1} = result} =
                   ExAgent.run(agent, beep_prompt(), stream_text: true)

          assert String.trim(answer) == "3"
          assert_native_continuations(result.messages, @spec_data)
        end

        @tag :gemini_audio_handoff
        if System.get_env("EXAGENT_LIVE_GEMINI_AUDIO_HANDOFF") != "1",
          do: @tag(skip: "set EXAGENT_LIVE_GEMINI_AUDIO_HANDOFF=1 to qualify the audio handoff")

        test "a Gemini specialist counts beeps in an authorized WAV handoff" do
          target =
            Handoff.new(
              id: "audio",
              description: "Answer questions about the attached audio",
              agent: direct_agent(@spec_data),
              share_audio: true,
              max_history_bytes: 131_072
            )

          call = %Part.ToolCall{tool_name: "transfer_to_audio", tool_call_id: "route", args: %{}}
          route = Message.new_response([call], finish_reason: :tool_calls)

          router =
            ExAgent.new(
              model: %Models.Test{script: [route]},
              handoffs: [target],
              usage_limits: %UsageLimits{request_limit: 2}
            )

          assert {:ok, %{output: answer, handoff_target: "audio", request_count: 2}} =
                   ExAgent.run(router, beep_prompt(), stream_text: true)

          assert String.trim(answer) == "3"
        end

        @tag :gemini_file_reference
        if System.get_env("EXAGENT_LIVE_GEMINI_PDF_REFERENCE") != "1",
          do: @tag(skip: "set EXAGENT_LIVE_GEMINI_PDF_REFERENCE=1 with a ready synthetic PDF")

        test "streams the invoice number from a Gemini Files API PDF reference" do
          uri = System.fetch_env!("EXAGENT_LIVE_GEMINI_PDF_URI")
          size = System.fetch_env!("EXAGENT_LIVE_GEMINI_PDF_SIZE_BYTES") |> String.to_integer()
          reference = Part.User.file_reference(:google, uri, "application/pdf", size)

          prompt = [
            %{type: :text, text: "Read the invoice number. Reply with only the invoice number."},
            reference
          ]

          agent = direct_agent(@spec_data, usage_limits: %UsageLimits{request_limit: 1})

          case ExAgent.run(agent, prompt, stream_text: true) do
            {:ok, result} ->
              assert result.request_count == 1
              assert String.trim(result.output) == "INV-2026-0042"
              assert_native_continuations(result.messages, @spec_data)

            {:error, error} ->
              flunk(Exception.message(error))
          end
        end
      end

      # The getting-started path: a catalogue string, the key read per request
      # from the provider's environment variable through `ReqLLM.Keys`.
      test "getting-started path: model string with the environment key" do
        agent = ExAgent.new(model: @spec_data.model, model_settings: [max_tokens: 1024])
        assert {:ok, result} = ExAgent.run(agent, "Reply with exactly: pong")
        assert result.output =~ ~r/pong/i
        assert result.usage.input_tokens > 0 and result.usage.output_tokens > 0
      end

      test "tool-call round-trip" do
        {:ok, counter} = Agent.start_link(fn -> 0 end)

        assert {:ok, result} =
                 ExAgent.run(
                   direct_agent(@spec_data, tools: [weather(counter)]),
                   "What's the weather in Madrid? You MUST call the get_weather tool."
                 )

        assert Agent.get(counter, & &1) == 1
        assert find_return(result.messages, "get_weather") =~ "22C"
        assert_native_continuations(result.messages, @spec_data)
      end

      # GPT-6 Luna dropped the mandatory envelope on parallel calls until Responses
      # sent qualifying schemas with `strict: true`.
      test "parallel tool calls keep the envelope" do
        {:ok, counter} = Agent.start_link(fn -> [] end)

        count_words =
          Tool.new(
            name: "count_words",
            description: "Count the words in a text.",
            parameters_json_schema: %{
              type: "object",
              properties: %{text: %{type: "string"}},
              required: ["text"]
            },
            takes_ctx: false,
            call: fn %{"text" => text} ->
              Agent.update(counter, &[text | &1])
              {:ok, length(String.split(text))}
            end
          )

        prompt = """
        Call count_words for each of these three phrases, all in the same turn, then
        reply with the three counts separated by commas.
        (a) Waterproof hiking boots with a lightweight sole
        (b) Organic cotton t-shirt in five colours
        (c) Stainless steel bottle keeps drinks cold for a day
        """

        assert {:ok, result} =
                 ExAgent.run(direct_agent(@spec_data, tools: [count_words]), prompt)

        assert length(Agent.get(counter, & &1)) == 3
        assert result.output =~ "7" and result.output =~ "6" and result.output =~ "9"
        assert_native_continuations(result.messages, @spec_data)
      end

      # K3: `{:tool_error, _}` goes back as an error result (`is_error` on Anthropic);
      # the provider accepts it and the model answers from it without a retry.
      test "tool error result continues the run" do
        {:ok, counter} = Agent.start_link(fn -> 0 end)

        lookup =
          Tool.new(
            name: "lookup_order",
            description: "Look up an order by id.",
            parameters_json_schema: %{
              type: "object",
              properties: %{id: %{type: "string"}},
              required: ["id"]
            },
            takes_ctx: false,
            call: fn %{"id" => _} ->
              Agent.update(counter, &(&1 + 1))
              {:tool_error, "Order archive offline; error code ARCH-503."}
            end
          )

        prompt =
          "Look up order A-17 with lookup_order once. If it fails, do not retry: " <>
            "reply with the error code only."

        assert {:ok, result} = ExAgent.run(direct_agent(@spec_data, tools: [lookup]), prompt)
        assert Agent.get(counter, & &1) == 1
        assert result.output =~ "ARCH-503"
        assert find_return_status(result.messages, "lookup_order") == :tool_error
        assert_native_continuations(result.messages, @spec_data)
      end

      test "history restored from JSON continues with its reasoning" do
        {:ok, counter} = Agent.start_link(fn -> 0 end)
        agent = direct_agent(@spec_data, tools: [weather(counter)])

        assert {:ok, first} =
                 ExAgent.run(agent, "Check the weather in Madrid with get_weather.")

        assert Agent.get(counter, & &1) >= 1
        assert {:ok, restored} = first.messages |> Message.to_json() |> Message.from_json()
        assert restored == first.messages

        assert {:ok, second} =
                 ExAgent.run(agent, "Which city did you check? Answer with the city name only.",
                   message_history: restored
                 )

        assert second.output =~ ~r/madrid/i
        assert_native_continuations(second.messages, @spec_data)
      end

      test "streaming deltas" do
        agent = direct_agent(@spec_data)

        events =
          agent
          |> ExAgent.run_stream("Reply with exactly: one two three four five")
          |> Enum.to_list()

        TestingAuditCore.assert_successful_text_stream(
          events,
          "one two three four five",
          ExAgent.Model.model_name(agent.model)
        )
      end

      test "structured output through the output tool" do
        assert {:ok, %{output: ticket}} =
                 ExAgent.run(
                   direct_agent(@spec_data, output: ExAgent.Test.Ticket, output_mode: :tool),
                   "Classify this support ticket: 'I was charged twice and want a refund.'"
                 )

        assert %ExAgent.Test.Ticket{category: category} = ticket
        assert category in ["billing", "bug", "feature", "other"]
      end

      # Anthropic rejects a data URL as an image URL source; it must travel inline.
      test "image input from a data URL" do
        prompt = [
          %{type: :text, text: "What colour fills this image? Answer with one lowercase word."},
          %{type: :image_url, url: "data:image/png;base64," <> Base.encode64(red_png())}
        ]

        assert {:ok, result} = ExAgent.run(direct_agent(@spec_data), prompt)
        assert result.output =~ ~r/red/i
      end

      test "PDF document input" do
        pdf = %{
          type: :file,
          data: Base.encode64(invoice_pdf()),
          media_type: "application/pdf",
          filename: "invoice.pdf"
        }

        prompt = [
          %{
            type: :text,
            text: "What total does this invoice state? Answer with the number only."
          },
          pdf
        ]

        assert {:ok, result} = ExAgent.run(direct_agent(@spec_data), prompt)
        assert result.output =~ "417"
        assert_native_continuations(result.messages, @spec_data)
      end

      # A stable policy above every provider's minimum cacheable prefix; a later
      # turn must read cached tokens (OpenAI with a routing key, Anthropic with
      # stock breakpoints, Gemini through its implicit cache).
      test "prompt cache reads the prefix of an earlier turn" do
        cache =
          case @spec_data.provider do
            "openai" -> [prompt_cache: [key: "exagent-live-cache"]]
            "anthropic" -> [prompt_cache: true]
            "google" -> []
          end

        model = Models.ReqLLM.new(direct_options(@spec_data) ++ cache)

        agent =
          ExAgent.new(
            model: model,
            instructions: cache_policy(),
            model_settings: [max_tokens: 1024]
          )

        prompts = ["What is rule 7? Quote it.", "What is rule 42?", "What is rule 99?"]

        {cached, _} =
          Enum.map_reduce(prompts, [], fn prompt, history ->
            assert {:ok, result} = ExAgent.run(agent, prompt, message_history: history)
            %Message.Response{usage: usage} = List.last(responses(result.messages))
            {usage.details["cached_tokens"] || 0, result.messages}
          end)

        assert Enum.any?(tl(cached), &(&1 > 0)),
               "no later turn read the cache: #{inspect(cached)}"
      end

      if spec.native do
        test "native structured output" do
          assert {:ok, %{output: ticket, messages: messages}} =
                   ExAgent.run(
                     direct_agent(@spec_data, output: ExAgent.Test.Ticket, output_mode: :native),
                     "Classify this support ticket: 'The export button crashes the app.'"
                   )

          assert %ExAgent.Test.Ticket{category: category} = ticket
          assert category in ["billing", "bug", "feature", "other"]
          assert Enum.flat_map(responses(messages), &Message.Response.tool_calls/1) == []
        end
      end
    end
  end

  # ---------------------------------------------------------------------------
  # OpenRouter: the same wire checks across vendors (explicit opt-in).
  # ---------------------------------------------------------------------------
  describe "openrouter" do
    @describetag provider: "openrouter"
    if reason = skip_reason.("openrouter"), do: @describetag(skip: reason)

    for slug <- @openrouter_selected do
      test "basic run + usage: #{slug}" do
        assert {:ok, %{output: text, usage: usage}} =
                 ExAgent.run(openrouter_agent(unquote(slug)), "Reply with exactly: pong")

        assert is_binary(text) and text != ""
        assert (usage.input_tokens || 0) > 0
        assert (usage.output_tokens || 0) > 0
      end

      test "tool-call round-trip: #{slug}" do
        {:ok, counter} = Agent.start_link(fn -> 0 end)

        assert {:ok, %{messages: messages}} =
                 ExAgent.run(
                   openrouter_agent(unquote(slug), tools: [weather(counter)]),
                   "What's the weather in Madrid? You MUST call the get_weather tool."
                 )

        assert find_return(messages, "get_weather") =~ "22C"
      end
    end

    for slug <- ["openai/gpt-5.4-nano", "anthropic/claude-haiku-4.5", "z-ai/glm-4.7-flash"],
        slug in @openrouter_selected do
      test "streaming deltas: #{slug}" do
        events =
          unquote(slug)
          |> openrouter_agent()
          |> ExAgent.run_stream("Reply with exactly: one two three four five")
          |> Enum.to_list()

        TestingAuditCore.assert_successful_text_stream(
          events,
          "one two three four five",
          unquote(slug)
        )
      end
    end

    if "anthropic/claude-haiku-4.5" in @openrouter_selected do
      test "structured output (Ecto schema): anthropic/claude-haiku-4.5" do
        agent = openrouter_agent("anthropic/claude-haiku-4.5", output: ExAgent.Test.Ticket)

        assert {:ok, %{output: ticket}} =
                 ExAgent.run(
                   agent,
                   "Classify this support ticket: 'I was charged twice and want a refund.'"
                 )

        assert %ExAgent.Test.Ticket{category: category} = ticket
        assert category in ["billing", "bug", "feature", "other"]
      end
    end
  end

  # ---------------------------------------------------------------------------
  # Helpers
  # ---------------------------------------------------------------------------

  defp beep_prompt do
    tone =
      for sample <- 0..6_399, into: <<>> do
        <<round(128 + 80 * :math.sin(2 * :math.pi() * 600 * sample / 8_000))>>
      end

    gap = :binary.copy(<<128>>, 6_400)
    wav = WAV.mono(tone <> gap <> tone <> gap <> tone)

    [
      %{
        type: "text",
        text: "Count the separate beeps in the attached clip. Reply with just the digit."
      },
      %{type: "file", data: Base.encode64(wav), media_type: "audio/wav"}
    ]
  end

  defp direct_model(spec), do: Models.ReqLLM.new(direct_options(spec))

  defp direct_options(spec),
    do: [model: spec.model, api_key: System.get_env(spec.key), total_timeout: 60_000] ++ spec.opts

  defp cache_policy do
    rules =
      for n <- 1..120,
          do: "Rule #{n}: orders in zone #{rem(n * 7, 13)} ship within #{rem(n, 5) + 1} days."

    Enum.join(["You answer questions about this store policy.", "Be concise." | rules], "\n")
  end

  defp direct_agent(spec, opts \\ []) do
    ExAgent.new(
      [
        model: direct_model(spec),
        instructions: "Be concise and direct.",
        model_settings: [max_tokens: 1024]
      ] ++ opts
    )
  end

  defp openrouter_agent(slug, opts \\ []) do
    # The catalogue string: an inline `%{provider:, id:}` spec declares no
    # capabilities, so ExAgent would refuse tools before IO.
    model =
      Models.ReqLLM.new(
        model: "openrouter:" <> slug,
        api_key: System.get_env("OPENROUTER_API_KEY")
      )

    ExAgent.new(
      model: model,
      instructions: "Be concise and direct.",
      tools: Keyword.get(opts, :tools, []),
      output: Keyword.get(opts, :output, :text),
      # Reasoning models consume tokens on internal thinking; 1024 leaves room
      # for both thinking and output instead of finishing with :length.
      model_settings: [max_tokens: 1024, temperature: 0.0]
    )
  end

  defp weather(counter) do
    Tool.new(
      name: "get_weather",
      description: "Get the current weather for a city.",
      parameters_json_schema: %{
        type: "object",
        properties: %{city: %{type: "string", description: "City name"}},
        required: ["city"]
      },
      takes_ctx: false,
      call: fn %{"city" => city} ->
        Agent.update(counter, &(&1 + 1))
        {:ok, "#{city}: 22C, clear"}
      end
    )
  end

  defp responses(messages), do: Enum.filter(messages, &match?(%Message.Response{}, &1))

  # Every response is native to this instance: v5 continuation with the resolved
  # profile and mode; Responses reasoning items keep their encrypted payload.
  defp assert_native_continuations(messages, spec) do
    for response <- responses(messages) do
      continuation = response.continuation
      assert continuation["version"] == 5
      assert continuation["profile"] == to_string(spec.profile)
      assert continuation["reasoning_mode"] == to_string(spec.mode)
      assert continuation["provider"] == spec.provider

      for %{"kind" => "responses_reasoning"} = item <- continuation["reasoning"] do
        assert is_binary(item["encrypted_content"])
      end
    end
  end

  # A 32x32 solid red RGB PNG.
  defp red_png do
    row = <<0>> <> :binary.copy(<<255, 0, 0>>, 32)

    chunk = fn type, data ->
      <<byte_size(data)::32, type::binary, data::binary, :erlang.crc32(type <> data)::32>>
    end

    <<137, 80, 78, 71, 13, 10, 26, 10>> <>
      chunk.("IHDR", <<32::32, 32::32, 8, 2, 0, 0, 0>>) <>
      chunk.("IDAT", :zlib.compress(:binary.copy(row, 32))) <>
      chunk.("IEND", "")
  end

  # A one-page PDF with a text layer: "Invoice INV-2026-0042" and a 417.00 EUR total.
  defp invoice_pdf do
    lines = ["Invoice INV-2026-0042", "Supplier: Northwind Paper", "Total due: 417.00 EUR"]

    content =
      lines
      |> Enum.with_index()
      |> Enum.map_join("\n", fn {line, i} ->
        "BT /F1 14 Tf 72 #{760 - i * 24} Td (#{line}) Tj ET"
      end)

    objects = [
      "<< /Type /Catalog /Pages 2 0 R >>",
      "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
      "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 595 842] /Contents 4 0 R " <>
        "/Resources << /Font << /F1 5 0 R >> >> >>",
      "<< /Length #{byte_size(content)} >>\nstream\n#{content}\nendstream",
      "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>"
    ]

    {body, offsets} =
      objects
      |> Enum.with_index(1)
      |> Enum.reduce({"%PDF-1.4\n", []}, fn {object, n}, {acc, offsets} ->
        {acc <> "#{n} 0 obj\n#{object}\nendobj\n", [byte_size(acc) | offsets]}
      end)

    xref =
      offsets
      |> Enum.reverse()
      |> Enum.map_join(&(String.pad_leading(Integer.to_string(&1), 10, "0") <> " 00000 n \n"))

    body <>
      "xref\n0 #{length(objects) + 1}\n0000000000 65535 f \n" <>
      xref <>
      "trailer\n<< /Size #{length(objects) + 1} /Root 1 0 R >>\nstartxref\n#{byte_size(body)}\n%%EOF\n"
  end

  defp find_return_status(messages, name) do
    Enum.find_value(messages, fn
      %Message.Request{parts: parts} ->
        Enum.find_value(parts, fn
          %Part.ToolReturn{tool_name: ^name, status: status} -> status
          _ -> nil
        end)

      _ ->
        nil
    end)
  end

  defp find_return(messages, name) do
    Enum.find_value(messages, fn
      %Message.Request{parts: parts} ->
        Enum.find_value(parts, fn
          %Part.ToolReturn{tool_name: ^name, content: c} -> c
          _ -> nil
        end)

      _ ->
        nil
    end)
  end
end

if config = System.get_env("EXAGENT_G3_W28") do
  dir = Path.expand("../../support/live_qualification", __DIR__)

  for file <- ~w(source.exs wave28.exs wave28_recovery.exs wave28_cases.exs),
      do: Code.require_file(file, dir)

  defmodule ExAgent.Wave28RealProvidersTest do
    use ExUnit.Case, async: false

    @moduletag :integration
    @moduletag :g3w28
    @moduletag timeout: 150_000
    @config Jason.decode!(config)

    setup_all do
      [run: G3.Wave28.prepare!(@config)]
    end

    for name <- @config["cases"] do
      test name, %{run: run} do
        G3.Wave28.run(run, unquote(name), &G3.Wave28.Cases.qualify/3)
      end
    end
  end
end
