defmodule ExAgent.ReqLLMProfilesTest do
  # K7.3 (Anthropic Messages) and K7.4 (OpenAI Responses) on stock ReqLLM,
  # offline. Every wire body below follows the provider's published Messages and
  # Responses formats (JSON and SSE) as stock 1.31 decodes them; a loopback HTTP
  # fixture serves them buffered, streamed one event per frame, or fragmented
  # into one-codepoint deltas split across HTTP chunks.
  use ExUnit.Case, async: false

  alias ExAgent.{
    Chat,
    Continuation,
    Message,
    Model,
    ModelRequestParameters,
    ModelSettings,
    Output,
    Permissions,
    RequestError,
    Server,
    Store,
    Tool
  }

  alias ExAgent.Chat.AGUI
  alias ExAgent.Message.Part
  alias ExAgent.Models.ReqLLM, as: Adapter
  alias ExAgent.Models.ReqLLM.HistoryCodec
  alias ExAgent.Models.ReqLLMEnvelope, as: Envelope
  alias ExAgent.Test.{MCPHTTPServer, StrictFunctionTools}

  @prefix_event [:exagent, :model, :reasoning_prefix, :reset]
  @modes [:buffered, :stream, :fragmented]
  @profiles [:anthropic_messages_v1, :openai_responses_v1]
  @empty %{"type" => "object", "properties" => %{}, "additionalProperties" => false}
  @object %{
    "type" => "object",
    "properties" => %{"value" => %{"type" => "integer"}},
    "required" => ["value"],
    "additionalProperties" => false
  }
  @nullable_schema %{
    "type" => "object",
    "properties" => %{
      "value" => %{"type" => "integer"},
      "note" => %{"anyOf" => [%{"type" => "string", "minLength" => 2}, %{"type" => "null"}]}
    },
    "required" => ["value"]
  }
  @nullable_output %{"value" => 5, "note" => nil}
  @bridge_schema %{
    "type" => "object",
    "properties" => %{"value" => %{"type" => "string"}},
    "required" => ["value"],
    "additionalProperties" => false
  }
  @invalid [
    "[]",
    "[{}]",
    "null",
    "\"text\"",
    "1",
    "true",
    "{}",
    "{\"arguments\":{}",
    "{\"arguments\":[]}",
    "{\"other\":{}}",
    "{\"arguments\":{},\"extra\":1}",
    "{\"arguments\":null}"
  ]

  defmodule Answer do
    use Ecto.Schema
    import Ecto.Changeset
    @primary_key false
    embedded_schema do
      field(:value, :integer)
    end

    def changeset(data, attrs), do: data |> cast(attrs, [:value]) |> validate_required([:value])
  end

  # Bounds Anthropic's constrained decoding cannot express (local only).
  defmodule Bounded do
    use Ecto.Schema
    import Ecto.Changeset
    @primary_key false
    embedded_schema do
      field(:value, :integer)
      field(:label, :string)
    end

    def changeset(data, attrs) do
      data
      |> cast(attrs, [:value, :label])
      |> validate_required([:value])
      |> validate_number(:value, less_than_or_equal_to: 100)
      |> validate_length(:label, max: 12)
    end
  end

  # --- fixtures ---------------------------------------------------------------

  defp model(profile, url, opts \\ [])

  defp model(:anthropic_messages_v1, url, opts),
    do: adapter([model: "anthropic:claude-sonnet-4-5", base_url: url], opts)

  defp model(:openai_responses_v1, url, opts),
    do: adapter([model: "openai:gpt-5.5", base_url: url <> "/v1"], opts)

  defp model(:openai_chat_v1, url, opts) do
    spec = %{
      provider: :openai,
      id: "strict-output-chat",
      extra: %{wire: %{protocol: "openai_chat"}},
      capabilities: %{tools: %{enabled: true}, reasoning: %{enabled: false}}
    }

    adapter([model: spec, base_url: url <> "/v1"], opts)
  end

  defp adapter(base, opts) do
    Adapter.new(
      [api_key: "synthetic", total_timeout: 8000, http_options: [receive_timeout: 5000]]
      |> Keyword.merge(base)
      |> Keyword.merge(opts)
    )
  end

  defp tool(schema \\ @object) do
    owner = self()

    Tool.new(
      name: "effect",
      description: "Synthetic effect",
      parameters_json_schema: schema,
      call: fn ctx, args ->
        send(owner, {:effect, ctx.tool_call_id, args})
        %{"done" => true}
      end
    )
  end

  # A provider-neutral assistant turn; `finish: :ok` is the natural terminal.
  defp turn(fields) do
    Map.merge(
      %{thinking: [], redacted: [], reasoning: [], text: nil, calls: [], finish: :ok},
      Map.new(fields)
    )
  end

  defp call(arguments, id \\ "call_1"), do: %{id: id, name: "effect", arguments: arguments}
  defp final(text \\ "done"), do: turn(text: text)

  defp serve(profile, mode, turns, opts \\ []) do
    owner = self()
    queue = start_supervised!({Agent, fn -> turns end}, id: make_ref())

    handler = fn request ->
      send(owner, {:wire, request.path, request.json})
      if observe = opts[:on_request], do: observe.(request.body)
      turn = Agent.get_and_update(queue, fn [next | rest] -> {next, rest} end)

      case if(is_function(turn, 1), do: turn.(request.json), else: turn) do
        {status, headers, body} -> {status, headers, body}
        turn -> render(profile, mode, turn)
      end
    end

    server = start_supervised!({MCPHTTPServer, owner: owner, handler: handler}, id: make_ref())
    String.replace_suffix(MCPHTTPServer.url(server), "/mcp", "")
  end

  defp run(agent, mode, opts \\ []),
    do: ExAgent.run(agent, "go", Keyword.put(opts, :stream_text, mode != :buffered))

  defp render(:openai_chat_v1, :buffered, turn) do
    body = %{
      id: "chat_fixture",
      model: "strict-output-chat",
      choices: [
        %{index: 0, message: %{role: "assistant", content: turn.text}, finish_reason: "stop"}
      ]
    }

    {200, [{"content-type", "application/json"}], Jason.encode!(body)}
  end

  defp render(:openai_chat_v1, :stream, turn) do
    frames =
      for {delta, finish} <- [{%{role: "assistant", content: turn.text}, nil}, {%{}, "stop"}] do
        chunk = %{
          id: "chat_fixture",
          object: "chat.completion.chunk",
          model: "strict-output-chat",
          choices: [%{index: 0, delta: delta, finish_reason: finish}]
        }

        "data: #{Jason.encode!(chunk)}\n\n"
      end

    {200, [{"content-type", "text/event-stream"}], Enum.join(frames) <> "data: [DONE]\n\n"}
  end

  defp render(profile, :buffered, turn) do
    body = if profile == :anthropic_messages_v1, do: anthropic(turn), else: responses(turn)
    {200, [{"content-type", "application/json"}], Jason.encode!(body)}
  end

  defp render(profile, mode, turn) do
    pieces = if mode == :fragmented, do: &String.codepoints/1, else: &List.wrap/1

    events =
      if profile == :anthropic_messages_v1,
        do: anthropic_events(turn, pieces),
        else: responses_events(turn, pieces)

    if mode == :stream do
      {200, [{"content-type", "text/event-stream"}], Enum.join(events)}
    else
      # Each SSE frame also arrives split across two HTTP chunks.
      {:stream, Enum.flat_map(events, &halves/1), :done}
    end
  end

  defp halves(bytes) do
    half = div(byte_size(bytes), 2)
    [binary_part(bytes, 0, half), binary_part(bytes, half, byte_size(bytes) - half)]
  end

  defp sse(event, data), do: "event: #{event}\ndata: #{Jason.encode!(data)}\n\n"

  # Anthropic Messages: https://docs.anthropic.com/en/api/messages and
  # .../messages-streaming (thinking, signature_delta, redacted_thinking).
  defp anthropic_blocks(turn) do
    Enum.map(turn.thinking, fn {text, signature} ->
      %{"type" => "thinking", "thinking" => text, "signature" => signature}
    end) ++
      Enum.map(turn.redacted, &%{"type" => "redacted_thinking", "data" => &1}) ++
      if(turn.text, do: [%{"type" => "text", "text" => turn.text}], else: []) ++
      Enum.map(turn.calls, fn call ->
        %{"type" => "tool_use", "id" => call.id, "name" => call.name, "raw" => call.arguments}
      end)
  end

  defp stop_reason(%{finish: :ok, calls: [_ | _]}), do: "tool_use"
  defp stop_reason(%{finish: :ok}), do: "end_turn"
  defp stop_reason(%{finish: :length}), do: "max_tokens"
  defp stop_reason(%{finish: :filter}), do: "refusal"
  defp stop_reason(%{finish: :pause}), do: "pause_turn"
  defp stop_reason(%{finish: :unknown}), do: "fixture_reason"
  defp stop_reason(%{finish: nil}), do: nil

  defp anthropic(turn) do
    content =
      Enum.map(anthropic_blocks(turn), fn
        %{"type" => "tool_use"} = block ->
          block |> Map.delete("raw") |> Map.put("input", Jason.decode!(block["raw"]))

        block ->
          block
      end)

    %{
      "id" => "msg_fixture",
      "type" => "message",
      "role" => "assistant",
      "model" => "claude-sonnet-4-5",
      "content" => content,
      "stop_reason" => stop_reason(turn),
      "stop_sequence" => nil
    }
    |> with_usage(turn, %{"input_tokens" => 11, "output_tokens" => 7})
  end

  # A buffered turn may carry its own `usage` block, or `:none` to omit it.
  defp with_usage(body, turn, default) do
    case Map.get(turn, :usage, default) do
      :none -> body
      usage -> Map.put(body, "usage", usage)
    end
  end

  defp anthropic_events(turn, pieces) do
    start =
      sse("message_start", %{
        "type" => "message_start",
        "message" => %{
          "id" => "msg_fixture",
          "type" => "message",
          "role" => "assistant",
          "model" => "claude-sonnet-4-5",
          "content" => [],
          "stop_reason" => nil,
          "stop_sequence" => nil,
          "usage" => %{"input_tokens" => 11, "output_tokens" => 1}
        }
      })

    blocks =
      turn
      |> anthropic_blocks()
      |> Enum.with_index()
      |> Enum.flat_map(fn {block, index} -> block_events(block, index, pieces) end)

    tail =
      case stop_reason(turn) do
        nil ->
          []

        reason ->
          [
            sse("message_delta", %{
              "type" => "message_delta",
              "delta" => %{"stop_reason" => reason, "stop_sequence" => nil},
              "usage" => %{"output_tokens" => 7}
            }),
            sse("message_stop", %{"type" => "message_stop"})
          ]
      end

    [start | blocks] ++ tail
  end

  defp block_events(block, index, pieces) do
    {open, deltas} =
      case block do
        %{"type" => "thinking"} ->
          {%{"type" => "thinking", "thinking" => ""},
           Enum.map(pieces.(block["thinking"]), &%{"type" => "thinking_delta", "thinking" => &1}) ++
             [%{"type" => "signature_delta", "signature" => block["signature"]}]}

        %{"type" => "text"} ->
          {%{"type" => "text", "text" => ""},
           Enum.map(pieces.(block["text"]), &%{"type" => "text_delta", "text" => &1})}

        %{"type" => "tool_use"} ->
          {%{"type" => "tool_use", "id" => block["id"], "name" => block["name"], "input" => %{}},
           Enum.map(
             pieces.(block["raw"]),
             &%{"type" => "input_json_delta", "partial_json" => &1}
           )}

        block ->
          {block, []}
      end

    [
      sse("content_block_start", %{
        "type" => "content_block_start",
        "index" => index,
        "content_block" => open
      })
    ] ++
      Enum.map(
        deltas,
        &sse("content_block_delta", %{
          "type" => "content_block_delta",
          "index" => index,
          "delta" => &1
        })
      ) ++ [sse("content_block_stop", %{"type" => "content_block_stop", "index" => index})]
  end

  # OpenAI Responses: https://platform.openai.com/docs/api-reference/responses
  # and its streaming events (output_item, function_call_arguments, completed).
  defp response_items(turn) do
    Enum.map(turn.reasoning, fn {id, encrypted, summary} ->
      %{
        "id" => id,
        "type" => "reasoning",
        "encrypted_content" => encrypted,
        "summary" => [%{"type" => "summary_text", "text" => summary}]
      }
    end) ++
      if(turn.text,
        do: [
          %{
            "id" => "msg_item",
            "type" => "message",
            "role" => "assistant",
            "status" => "completed",
            "content" => [%{"type" => "output_text", "text" => turn.text, "annotations" => []}]
          }
        ],
        else: []
      ) ++
      Enum.map(turn.calls, fn call ->
        %{
          "id" => "fc_" <> call.id,
          "type" => "function_call",
          "call_id" => call.id,
          "name" => call.name,
          "arguments" => call.arguments,
          "status" => "completed"
        }
      end)
  end

  defp responses(turn) do
    base = %{
      "id" => "resp_fixture",
      "object" => "response",
      "created_at" => 1_795_000_000,
      "model" => "gpt-5.5",
      "output" => response_items(turn)
    }

    base =
      with_usage(base, turn, %{"input_tokens" => 11, "output_tokens" => 7, "total_tokens" => 18})

    base =
      case turn[:input_transformations] do
        nil -> base
        changes -> Map.put(base, "input_transformations", changes)
      end

    case turn.finish do
      :ok -> Map.put(base, "status", "completed")
      :length -> incomplete(base, "max_output_tokens")
      :filter -> incomplete(base, "content_filter")
      :missing -> base
      status when is_binary(status) -> Map.put(base, "status", status)
    end
  end

  defp incomplete(body, reason),
    do:
      Map.merge(body, %{"status" => "incomplete", "incomplete_details" => %{"reason" => reason}})

  defp responses_events(turn, pieces) do
    items = response_items(turn)
    created = %{"id" => "resp_fixture", "object" => "response", "status" => "in_progress"}

    body =
      items
      |> Enum.with_index()
      |> Enum.flat_map(fn {item, index} -> item_events(item, index, pieces) end)

    tail =
      case turn.finish do
        nil ->
          []

        :ok ->
          [
            sse("response.completed", %{
              "type" => "response.completed",
              "response" => responses(turn)
            })
          ]

        finish ->
          [
            sse("response.incomplete", %{
              "type" => "response.incomplete",
              "response" => responses(%{turn | finish: finish})
            })
          ]
      end

    [sse("response.created", %{"type" => "response.created", "response" => created}) | body] ++
      tail
  end

  defp item_events(%{"type" => "function_call"} = item, index, pieces) do
    [
      sse("response.output_item.added", %{
        "type" => "response.output_item.added",
        "output_index" => index,
        "item" => %{item | "arguments" => "", "status" => "in_progress"}
      })
    ] ++
      Enum.map(pieces.(item["arguments"]), fn fragment ->
        sse("response.function_call_arguments.delta", %{
          "type" => "response.function_call_arguments.delta",
          "item_id" => item["id"],
          "output_index" => index,
          "delta" => fragment
        })
      end) ++
      [
        sse("response.function_call_arguments.done", %{
          "type" => "response.function_call_arguments.done",
          "item_id" => item["id"],
          "output_index" => index,
          "arguments" => item["arguments"]
        }),
        sse("response.output_item.done", %{
          "type" => "response.output_item.done",
          "output_index" => index,
          "item" => item
        })
      ]
  end

  defp item_events(%{"type" => "message"} = item, index, pieces) do
    [%{"text" => text}] = item["content"]

    [
      sse("response.output_item.added", %{
        "type" => "response.output_item.added",
        "output_index" => index,
        "item" => %{item | "content" => [], "status" => "in_progress"}
      })
    ] ++
      Enum.map(pieces.(text), fn fragment ->
        sse("response.output_text.delta", %{
          "type" => "response.output_text.delta",
          "item_id" => item["id"],
          "output_index" => index,
          "content_index" => 0,
          "delta" => fragment
        })
      end) ++
      [
        sse("response.output_text.done", %{
          "type" => "response.output_text.done",
          "item_id" => item["id"],
          "output_index" => index,
          "content_index" => 0,
          "text" => text
        }),
        sse("response.output_item.done", %{
          "type" => "response.output_item.done",
          "output_index" => index,
          "item" => item
        })
      ]
  end

  defp item_events(item, index, _pieces) do
    [
      sse("response.output_item.added", %{
        "type" => "response.output_item.added",
        "output_index" => index,
        "item" => Map.delete(item, "encrypted_content")
      }),
      sse("response.output_item.done", %{
        "type" => "response.output_item.done",
        "output_index" => index,
        "item" => item
      })
    ]
  end

  defp requests do
    receive do
      {:wire, path, json} -> [{path, json} | requests()]
    after
      0 -> []
    end
  end

  defp observe_prefix_resets do
    handler = make_ref()
    :ok = :telemetry.attach(handler, @prefix_event, &__MODULE__.capture_reset/4, self())
    on_exit(fn -> :telemetry.detach(handler) end)
  end

  def capture_reset(_name, measurements, metadata, owner),
    do: send(owner, {:prefix_reset, measurements, metadata})

  defp prefix_model(profile, url, opts \\ [])

  defp prefix_model(:anthropic_messages_v1, url, opts),
    do:
      model(
        :anthropic_messages_v1,
        url,
        [model: "anthropic:claude-haiku-5-5", reasoning_mode: :enabled, reasoning_effort: "low"] ++
          opts
      )

  defp prefix_model(:openai_responses_v1, url, opts),
    do:
      model(
        :openai_responses_v1,
        url,
        [model: "openai:gpt-6.2-sol", reasoning_effort: "low"] ++ opts
      )

  defp signed_turn(:anthropic_messages_v1, key, fields),
    do: turn([thinking: [{"", key}]] ++ fields)

  defp signed_turn(:openai_responses_v1, key, fields),
    do: turn([reasoning: [{"rs_" <> key, key, ""}]] ++ fields)

  defp replayed(%{"messages" => messages}) do
    for message <- messages,
        block <- List.wrap(message["content"]),
        is_map(block),
        block["type"] in ["thinking", "redacted_thinking"],
        do: block["signature"] || block["data"]
  end

  defp replayed(%{"input" => items}),
    do: for(%{"type" => "reasoning", "encrypted_content" => key} <- items, do: key)

  defp input(text, instructions \\ nil),
    do: Message.new_request([%Part.User{content: text}], instructions: instructions)

  defp direct(model, history, params \\ %ModelRequestParameters{}),
    do: Model.request(model, history, %ModelSettings{max_tokens: 512}, params)

  defp legacy_context(model, history, provider) do
    # Exercise the pre-change replay with the stock codec. The target is the
    # same, with no prefix admission metadata in its request profile.
    HistoryCodec.context!(
      history,
      %{
        profile: model.profile,
        provider: provider,
        model: Model.model_name(model),
        endpoint: model.base_url,
        routing: nil,
        reasoning_mode: model.reasoning_mode,
        reasoning_effort: model.reasoning_effort,
        catalogue_reasoning?: true,
        tool_profile?: true,
        image_tool_results?: false,
        input_modalities: [:text]
      },
      :reject,
      %{}
    )
  end

  defp discarded_prefix do
    [
      %{
        "id" => "rs_old",
        "type" => "reasoning",
        "action" => "removed",
        "reason" => "prefix_mismatch"
      }
    ]
  end

  defp changed_prefix(_provider, []), do: final("safe")

  defp changed_prefix(:openai, ["old"]),
    do: turn(text: "provider dropped the item", input_transformations: discarded_prefix())

  defp changed_prefix(:anthropic, ["old"]) do
    bad = %{
      "error" => %{
        "type" => "invalid_request_error",
        "message" => "thinking block is bound to a different conversation"
      }
    }

    {400, [{"content-type", "application/json"}], Jason.encode!(bad)}
  end

  defp legacy_request(model, context, provider) do
    ReqLLM.generate_text(model.model, context,
      api_key: "synthetic",
      base_url: model.base_url,
      max_tokens: 512,
      max_retries: 0,
      reasoning_effort: :low,
      provider_options: if(provider == :openai, do: [store: false], else: [])
    )
  end

  defp assert_legacy_loss(:anthropic, reply),
    do: assert({:error, %{status: 400}} = reply)

  defp assert_legacy_loss(:openai, reply) do
    assert {:ok, %{provider_meta: %{"input_transformations" => changes}}} = reply
    assert changes == discarded_prefix()
  end

  defp system_change_reason(:anthropic), do: [:system_changed]
  defp system_change_reason(:openai), do: [:history_changed]

  for {profile, provider} <- [
        {:anthropic_messages_v1, :anthropic},
        {:openai_responses_v1, :openai}
      ] do
    @bound_profile profile
    @bound_provider provider

    @tag :reasoning_prefix
    test "#{profile}: an edited system prompt breaks legacy replay and emits an observable reset" do
      observe_prefix_resets()

      provider = @bound_provider

      on_changed_prefix = fn body ->
        assert Jason.encode!(body) =~ "changed instructions"
        changed_prefix(provider, replayed(body))
      end

      url =
        serve(@bound_profile, :buffered, [
          signed_turn(@bound_profile, "old", text: "previous answer"),
          final("append worked"),
          on_changed_prefix,
          on_changed_prefix
        ])

      model = prefix_model(@bound_profile, url)
      assert Model.profile(model).reasoning_binding == :prefix

      initial = input("previous question", "original instructions")
      assert {:ok, response, _} = direct(model, [initial])
      refute Map.has_key?(response.continuation["message_metadata"], "anthropic_content_blocks")
      refute Map.has_key?(response.continuation["message_metadata"], "anthropic_content_snapshot")
      assert {:ok, [initial, response]} = Message.from_json(Message.to_json([initial, response]))

      followup = input("next question")

      assert {:ok, %Message.Response{} = appended, _} =
               direct(model, [initial, response, followup])

      assert Message.Response.text(appended) == "append worked"
      refute_received {:prefix_reset, _, _}

      changed = %{initial | instructions: "changed instructions"}
      history = [changed, response, followup]
      context = legacy_context(model, history, provider)
      assert_legacy_loss(provider, legacy_request(model, context, provider))

      assert :ok =
               Model.validate_resume(
                 model,
                 history,
                 %ModelSettings{max_tokens: 512},
                 %ModelRequestParameters{}
               )

      refute_received {:prefix_reset, _, _}
      assert {:ok, %Message.Response{} = fixed, _} = direct(model, history)
      assert Message.Response.text(fixed) == "safe"

      causes = system_change_reason(provider)
      assert_received {:prefix_reset, %{dropped_blocks: 1}, %{reasons: ^causes} = meta}
      assert Enum.sort(Map.keys(meta)) == [:model, :provider, :reasons]
      assert [{_, _}, {_, unchanged}, {_, legacy}, {_, adjusted}] = requests()
      assert replayed(unchanged) == ["old"]
      assert replayed(legacy) == ["old"]
      assert replayed(adjusted) == []

      refute Jason.encode!(adjusted) =~ "exagent_reasoning_prefix"
    end
  end

  @tag :reasoning_prefix
  test "prefix protection keeps the newest valid chain after a history rewrite" do
    observe_prefix_resets()
    profile = :openai_responses_v1

    url =
      serve(profile, :buffered, [
        signed_turn(profile, "a", text: "first"),
        signed_turn(profile, "b", text: "second"),
        signed_turn(profile, "c", text: "third"),
        final(),
        signed_turn(profile, "fresh", text: "reset"),
        final(),
        final()
      ])

    model = prefix_model(profile, url)
    first = input("first question")
    second = input("second question", "Use two sentences for this turn.")
    third = input("third question")
    final = input("final question")

    assert {:ok, a, _} = direct(model, [first])
    assert {:ok, b, _} = direct(model, [first, a, second])
    assert {:ok, c, _} = direct(model, [first, a, second, b, third])

    hole = put_in(b.continuation["reasoning"], [])
    assert {:ok, _, _} = direct(model, [first, a, second, hole, third, c, final])
    assert_received {:prefix_reset, %{dropped_blocks: 2}, %{reasons: [:reasoning_chain_changed]}}

    modified = %{second | parts: [%Part.User{content: "rewritten question"}]}
    changed = [first, a, modified, b, third]
    assert {:ok, fresh, _} = direct(model, changed)
    assert_received {:prefix_reset, %{dropped_blocks: 2}, %{reasons: [:history_changed]}}

    assert {:ok, _, _} = direct(model, changed ++ [fresh, final])
    # Losing the old prefix from a projection cannot make the newer block look
    # as if it were generated from it.
    assert {:ok, _, _} = direct(model, [first, a, third, fresh, final])

    assert [
             {_, _},
             {_, second_body},
             {_, third_body},
             {_, interrupted},
             {_, broken},
             {_, renewed},
             {_, cut}
           ] = requests()

    assert replayed(second_body) == ["a"]
    assert replayed(third_body) == ["a", "b"]
    assert replayed(interrupted) == []
    assert replayed(broken) == []
    assert replayed(renewed) == ["fresh"]
    assert replayed(cut) == []
  end

  @tag :reasoning_prefix
  test "switching strict function tool policy retires old bound reasoning with identical wire tools" do
    observe_prefix_resets()
    profile = :openai_responses_v1
    url = serve(profile, :buffered, [signed_turn(profile, "old", text: "first"), final()])
    model = prefix_model(profile, url)
    params = %ModelRequestParameters{function_tools: [tool()]}
    first = input("first question")
    assert {:ok, response, _} = direct(model, [first], params)

    assert {:ok, _, _} =
             direct(model, [first, response, input("next question")], %{
               params
               | strict_tools: true
             })

    assert [{_, before}, {_, after_switch}] = requests()
    assert before["tools"] == after_switch["tools"]
    assert [%{"strict" => true}] = before["tools"]
    assert replayed(after_switch) == []
    assert_received {:prefix_reset, %{dropped_blocks: 1}, %{reasons: [:tools_changed]}}
  end

  @tag :reasoning_prefix
  test "a GPT-6.2 SSE terminal reports a provider prefix drop and retires the chain" do
    observe_prefix_resets()
    profile = :openai_responses_v1

    url =
      serve(profile, :stream, [
        signed_turn(profile, "old", text: "original answer"),
        turn(text: "provider adjusted", input_transformations: discarded_prefix()),
        final()
      ])

    agent = ExAgent.new(model: prefix_model(profile, url))
    assert {:ok, %{messages: original}} = run(agent, :stream)

    assert {:ok, %{output: "provider adjusted", messages: changed}} =
             ExAgent.run(agent, "continue", message_history: original, stream_text: true)

    assert_received {:prefix_reset, %{dropped_blocks: 1}, %{reasons: [:provider_prefix_mismatch]}}

    assert {:ok, %{output: "done"}} =
             ExAgent.run(agent, "more", message_history: changed, stream_text: true)

    assert [{_, _}, {_, sent}, {_, next}] = requests()
    assert replayed(sent) == ["old"]
    assert replayed(next) == []
  end

  @tag :reasoning_prefix
  test "same-name tool schema changes retire reasoning without changing the R1.2 envelope" do
    observe_prefix_resets()
    profile = :openai_responses_v1

    url =
      serve(profile, :buffered, [signed_turn(profile, "old", text: "context"), final(), final()])

    model = prefix_model(profile, url)
    first = input("first")
    followup = input("next")
    params = %ModelRequestParameters{function_tools: [tool(@object)]}
    assert {:ok, response, _} = direct(model, [first], params)

    equivalent = %{params | function_tools: [tool(@object)]}
    assert {:ok, _, _} = direct(model, [first, response, followup], equivalent)
    refute_received {:prefix_reset, _, _}

    updated = %{params | function_tools: [tool(@empty)]}
    assert {:ok, _, _} = direct(model, [first, response, followup], updated)
    assert_received {:prefix_reset, %{dropped_blocks: 1}, %{reasons: [:tools_changed]}}

    assert [{_, _}, {_, same}, {_, changed}] = requests()
    assert replayed(same) == ["old"]
    assert replayed(changed) == []

    assert [%{"name" => "effect", "parameters" => %{"required" => ["arguments"]}}] =
             changed["tools"]
  end

  @tag :reasoning_prefix
  test "Fallback declares the restriction and reports a portable switch away from a bound model" do
    observe_prefix_resets()
    profile = :anthropic_messages_v1
    url = serve(profile, :buffered, [signed_turn(profile, "old", text: "original answer")])
    first = input("first")
    assert {:ok, response, _} = direct(prefix_model(profile, url), [first])

    denied =
      model(profile, url,
        model: "anthropic:claude-sonnet-5-5",
        reasoning_mode: :enabled,
        reasoning_effort: "low"
      )

    responses = :openai_responses_v1

    portable =
      model(responses, serve(responses, :buffered, [final()]),
        model: "openai:gpt-6-luna",
        foreign_history: :portable
      )

    fallback = ExAgent.Models.Fallback.new(models: [denied, portable])
    assert Model.profile(portable).reasoning_binding == :none
    assert Model.profile(fallback).reasoning_binding == :prefix

    assert {:ok, %Message.Response{} = switched, _} =
             direct(fallback, [first, response, input("continue")])

    assert Message.Response.text(switched) == "done"

    assert_received {:prefix_reset, %{dropped_blocks: 1},
                     %{reasons: [:foreign_history], provider: "openai"}}

    assert [{_, _}, {_, replay}] = requests()
    assert replayed(replay) == []
    assert Jason.encode!(replay) =~ "original answer"
  end

  for store <- [:ets, :postgres] do
    @prefix_store store
    @tag :reasoning_prefix
    if store == :postgres, do: @tag(:postgres)

    test "#{store}: C7 restores the signed prefix across approval and executes the tool once" do
      observe_prefix_resets()
      alias ExAgent.{Continuation, Store}
      store = prefix_store(@prefix_store)
      profile = :anthropic_messages_v1

      url =
        serve(profile, :buffered, [
          signed_turn(profile, "approved-thinking", calls: [call(~s({"arguments":{"value":7}}))]),
          final("approved")
        ])

      %Tool{} = effect = tool()
      model = prefix_model(profile, url)
      agent = ExAgent.new(model: model, tools: [%{effect | requires_approval: true}])
      reference = %{"id" => "prefix-fixture", "version" => "1"}

      config = %{
        store: store,
        id: "request",
        durability: Store.capabilities(store).durability,
        expires_at: nil,
        lease_ms: 60_000,
        definition: reference,
        policy: reference,
        model_ref: reference,
        model_codec: Adapter.codec()
      }

      assert {:ok, %{status: :paused}} = run(agent, :buffered, continuation: config)
      refute_received {:effect, _, _}
      assert {:ok, [approval]} = Continuation.pending(store, config.id)

      assert {:ok, %{continuation: ready}} =
               Continuation.decide(store, approval, :approve,
                 actor: "operator",
                 authorize: fn actor, :approve, _ -> {:ok, actor} end
               )

      assert {:ok, %{output: "approved", tool_calls: 1}} =
               ExAgent.resume(agent, ready, continuation: config)

      assert_received {:effect, "call_1", %{"value" => 7}}
      refute_received {:effect, _, _}
      refute_received {:prefix_reset, _, _}
      assert [{_, _}, {_, resumed}] = requests()
      assert replayed(resumed) == ["approved-thinking"]
    end
  end

  defp prefix_store(:ets) do
    start_supervised!({ExAgent.Store.ETS, name: __MODULE__})
    ExAgent.Store.scoped({ExAgent.Store.ETS, __MODULE__}, "reasoning-prefix")
  end

  defp prefix_store(:postgres),
    do: ExAgent.Store.scoped({ExAgent.Store.Postgres, ExAgent.TestRepo}, "reasoning-prefix")

  for backend <- [:ets, :postgres] do
    @tag :reasoning_prefix
    if backend == :postgres, do: @tag(:postgres)

    test "#{backend}: bridge preserves the raw tools array and adaptive thinking through C7" do
      observe_prefix_resets()
      owner = self()
      profile = :anthropic_messages_v1
      search = bridge_call("search_tools", "search", %{"query" => "effect"})
      describe = bridge_call("describe_tool", "describe", %{"name" => "effect"})
      logical = %{"value" => "approved-value"}
      wrapper = %{"name" => "effect", "arguments" => logical}
      dispatch = bridge_call("call_tool", "bridge", wrapper)

      url =
        serve(
          profile,
          :stream,
          [
            signed_turn(profile, "search-thinking", calls: [search]),
            signed_turn(profile, "describe-thinking", calls: [describe]),
            signed_turn(profile, "effect-thinking", calls: [dispatch]),
            final("approved")
          ],
          on_request: fn body -> send(owner, {:tools_bytes, exact_tools_bytes(body)}) end
        )

      [effect | _] = catalogue = bridge_mcp_tools(owner)
      reference = %{"id" => "bridge-fixture", "version" => "1"}
      store = prefix_store(unquote(backend))
      model = prefix_model(profile, url)

      assert Model.profile(model).reasoning_binding == :prefix

      agent =
        ExAgent.new(
          model: model,
          capabilities: [Tool.Search.new(mode: :bridge, deferred: catalogue)]
        )

      config = %{
        store: store,
        id: "bridge-request",
        durability: Store.capabilities(store).durability,
        expires_at: nil,
        lease_ms: 60_000,
        definition: reference,
        policy: reference,
        model_ref: reference,
        model_codec: Adapter.codec()
      }

      policy =
        Permissions.new!(
          rules: [
            {"call_tool", :deny},
            {"effect", :deny},
            {"effect", :ask, args: logical}
          ]
        )

      opts = [continuation: config]
      paused = Enum.to_list(ExAgent.run_stream(agent, "go", [permissions: policy] ++ opts))
      assert {:result, %{status: :paused}} = List.last(paused)
      refute_received {:effect, _, _}

      assert {:ok, [%{tool_name: "effect", args: ^logical, permission_rule: rule} = approval]} =
               Continuation.pending(store, config.id)

      assert {:ask, ^rule} = Permissions.match_rule(policy, "effect", logical)
      assert {:ok, %{record: record}} = Continuation.get(store, config.id, diagnostics: true)
      binding = get_in(record, ["execution", "progress", "approvals", approval.approval_id])
      assert {:ok, binding["schema_hash"]} == ExAgent.Continuation.Frame.fingerprint(effect)

      chat = Chat.put_controls(Chat.new(store.namespace, config.id), [], [approval], nil)
      assert [%{tool_name: "effect", args: ^logical}] = chat.approvals

      assert {:approval_requested, %{pending: [%{tool: "effect"}]}} =
               List.keyfind(paused, :approval_requested, 0)

      assert {:ok, %{continuation: ready}} =
               Continuation.decide(store, approval, :approve,
                 actor: "operator",
                 authorize: fn actor, :approve, _ -> {:ok, actor} end
               )

      resumed = Enum.to_list(ExAgent.resume_stream(agent, ready, opts))

      assert {:result, %{output: "approved", tool_calls: 3, messages: history}} =
               List.last(resumed)

      assert_received {:effect, "bridge", ^logical}
      refute_received {:effect, _, _}

      assert {:tool_call_started, %{tool: "effect", call: %{args: ^logical}}} =
               List.keyfind(resumed, :tool_call_started, 0)

      assert {:tool_call_finished, %{tool: "effect", return: %{status: :succeeded}}} =
               List.keyfind(resumed, :tool_call_finished, 0)

      assert [
               %Part.ToolCall{tool_name: "effect", args: ^logical},
               %Part.ToolReturn{tool_name: "effect", status: :succeeded}
             ] =
               Enum.filter(Message.parts(history), &(Map.get(&1, :tool_call_id) == "bridge"))

      [description] =
        for %Part.ToolReturn{tool_name: "describe_tool", content: value} <- Message.parts(history),
            do: value

      assert {:ok, %{"name" => "effect", "parameters" => @bridge_schema}} =
               Tool.JSON.normalize(description)

      assert {:ok, %{status: :completed, effects: effects}} = Continuation.get(store, config.id)

      assert [%{tool_name: "effect", effect: :write, status: :succeeded}] =
               Enum.filter(effects, &(&1.kind == :tool and &1.call_id == "bridge"))

      refute_received {:prefix_reset, _, _}
      assert [{_, first}, {_, second}, {_, third}, {_, fourth}] = requests()
      assert Enum.map(first["tools"], & &1["name"]) == ~w(search_tools describe_tool call_tool)
      assert_received {:tools_bytes, bytes}
      for _ <- 1..3, do: assert_received({:tools_bytes, ^bytes})
      assert replayed(second) == ["search-thinking"]
      assert replayed(third) == ["search-thinking", "describe-thinking"]
      assert replayed(fourth) == ["search-thinking", "describe-thinking", "effect-thinking"]
      assert %{"type" => "adaptive"} = first["thinking"]

      blocks = Enum.flat_map(fourth["messages"], &List.wrap(&1["content"]))

      assert Enum.any?(
               blocks,
               &match?(
                 %{
                   "type" => "tool_use",
                   "id" => "bridge",
                   "name" => "call_tool",
                   "input" => %{"arguments" => ^wrapper}
                 },
                 &1
               )
             )

      assert Enum.any?(blocks, &match?(%{"type" => "tool_result", "tool_use_id" => "bridge"}, &1))
    end
  end

  defp bridge_call(name, id, logical),
    do: %{name: name, id: id, arguments: Jason.encode!(%{"arguments" => logical})}

  defp exact_tools_bytes(body) do
    %Jason.OrderedObject{values: fields} = Jason.decode!(body, objects: :ordered_objects)
    {"tools", tools} = List.keyfind(fields, "tools", 0)
    bytes = Jason.encode!(tools)
    true = String.contains?(body, "\"tools\":" <> bytes)
    bytes
  end

  defp bridge_mcp_tools(owner) do
    reference = %{"id" => "bridge-mcp-fixture", "version" => "1"}

    {:ok, binding} =
      ExAgent.MCP.Binding.from_options(
        continuation_binding: %{endpoint: reference, principal: reference}
      )

    target =
      ExAgent.MCP.Protocol.to_tool(
        %{"name" => "effect", "inputSchema" => @bridge_schema},
        fn "effect", ctx, args ->
          send(owner, {:effect, ctx.tool_call_id, args})
          %{"done" => true}
        end,
        binding
      )

    other =
      for index <- 1..80 do
        ExAgent.MCP.Protocol.to_tool(
          %{"name" => "mcp_lookup_#{index}", "inputSchema" => @empty},
          fn _, _ -> {:error, "unrelated fixture tool"} end,
          binding
        )
      end

    [target | other]
  end

  for restore <- [:json, :server] do
    @tag :reasoning_prefix
    test "#{restore} restoration keeps the exact signed prefix with nested atom-keyed results" do
      observe_prefix_resets()
      profile = :anthropic_messages_v1

      url =
        serve(profile, :buffered, [
          signed_turn(profile, "call", calls: [call(~s({"arguments":{}}))]),
          signed_turn(profile, "answer", text: "measured"),
          final("continued")
        ])

      effect = tool(@empty)

      effect = %{
        effect
        | call: fn _, _ ->
            %{:note => "é", :ratio => 1.0, "items" => [%{:z => 1, "a" => 2}]}
          end
      }

      agent = ExAgent.new(model: prefix_model(profile, url), tools: [effect])

      case unquote(restore) do
        :json ->
          assert {:ok, %{messages: messages}} = run(agent, :buffered)
          assert {:ok, restored} = messages |> Message.to_json() |> Message.from_json()
          assert {:ok, %{output: "continued"}} = run(agent, :buffered, message_history: restored)

        :server ->
          start_supervised!({ExAgent.Store.ETS, name: __MODULE__})

          opts = [
            agent: agent,
            agent_id: "prefix-restore",
            store: {ExAgent.Store.ETS, __MODULE__}
          ]

          first = start_supervised!({ExAgent.Server, opts}, id: :first)
          assert {:ok, _} = ExAgent.Server.chat(first, "measure")
          stop_supervised!(:first)
          second = start_supervised!({ExAgent.Server, opts}, id: :second)
          assert {:ok, %{output: "continued"}} = ExAgent.Server.chat(second, "continue")
      end

      assert [{_, _}, {_, original}, {_, restored}] = requests()
      assert replayed(original) == ["call"]
      assert replayed(restored) == ["call", "answer"]
      refute_received {:prefix_reset, _, _}

      for body <- [original, restored] do
        assert [%{"content" => content}] =
                 for(
                   message <- body["messages"],
                   %{"type" => "tool_result"} = block <- List.wrap(message["content"]),
                   do: block
                 )

        assert content == ~s({"items":[{"a":2,"z":1}],"note":"é","ratio":1.0})
      end
    end
  end

  @tag :reasoning_prefix
  test "legacy signed history resets even when the next assistant emits no reasoning" do
    observe_prefix_resets()
    profile = :anthropic_messages_v1

    url =
      serve(profile, :buffered, [
        signed_turn(profile, "old", text: "first"),
        final(),
        final(),
        final()
      ])

    model = prefix_model(profile, url)
    first = input("question", "original")
    second = input("follow-up")

    assert {:ok, oldest, _} = direct(model, [first])

    legacy =
      update_in(
        oldest.continuation["message_metadata"],
        &Map.delete(&1, "exagent_reasoning_prefix")
      )

    retry = %ModelRequestParameters{idempotency_key: "existing-request"}

    assert {:error, %RequestError{reason: :retry_model_request_changed}} =
             direct(model, [first, legacy, second], retry)

    assert {:ok, _, _} = direct(model, [first, legacy, second])
    assert_received {:prefix_reset, %{dropped_blocks: 1}, %{reasons: [:unverified_history]}}

    changed = %{first | instructions: "update"}
    assert {:ok, reset, _} = direct(model, [changed, oldest, second])
    assert_received {:prefix_reset, %{dropped_blocks: 1}, %{reasons: [:system_changed]}}

    assert {:ok, _, _} = direct(model, [first, oldest, second, reset, input("again")])
    assert_received {:prefix_reset, %{dropped_blocks: 1}, %{reasons: [:reasoning_chain_changed]}}
    assert [{_, _}, {_, bare}, {_, edited}, {_, after_reset}] = requests()
    assert Enum.all?([bare, edited, after_reset], &(replayed(&1) == []))
  end

  for {capability, mode} <- [{:search, :stream}, {:skill, :buffered}] do
    @gating capability
    @gating_mode mode

    @tag :reasoning_prefix
    test "#{capability} unlocks tools and retires signed thinking without dropping the tool result" do
      observe_prefix_resets()
      profile = :anthropic_messages_v1
      %Tool{} = sample = tool()
      advertised = %{sample | name: "find_receipt"}

      {agent_opts, name, args} =
        case @gating do
          :search ->
            {[capabilities: [ExAgent.Tool.Search.new(deferred: [advertised])]], "search_tools",
             %{"query" => "find_receipt"}}

          :skill ->
            skill =
              ExAgent.Skill.new(
                name: "receipts",
                description: "Receipts",
                content: "Look up receipts.",
                tools: [advertised]
              )

            {[skills: [skill]], "load_skill", %{"name" => "receipts"}}
        end

      discovery = %{call(Jason.encode!(%{"arguments" => args}), "discover") | name: name}

      url =
        serve(profile, @gating_mode, [
          signed_turn(profile, "discovery-thinking", calls: [discovery]),
          fn body ->
            if replayed(body) == [] do
              final("unlocked")
            else
              {400, [{"content-type", "application/json"}],
               ~s({"error":{"message":"prefix mismatch"}})}
            end
          end
        ])

      agent = ExAgent.new([model: prefix_model(profile, url)] ++ agent_opts)
      assert {:ok, %{output: "unlocked", messages: history}} = run(agent, @gating_mode)

      assert_received {:prefix_reset, %{dropped_blocks: 1},
                       %{reasons: [:tools_changed], model_request_id: id}}

      assert is_binary(id)
      assert [{_, first}, {_, second}] = requests()
      assert Enum.map(first["tools"], & &1["name"]) == [name]
      assert Enum.map(second["tools"], & &1["name"]) == [name, "find_receipt"]

      assert [%{"type" => "tool_result", "tool_use_id" => "discover"}] =
               Enum.flat_map(second["messages"], &List.wrap(&1["content"]))
               |> Enum.filter(&match?(%{"type" => "tool_result"}, &1))

      assert Enum.any?(
               history,
               &match?(%Message.Response{continuation: %{"reasoning" => [_]}}, &1)
             )
    end
  end

  @tag :reasoning_prefix
  test "Summary pins the signed prefix by default and reports forced compaction" do
    observe_prefix_resets()
    owner = self()
    event = [:exagent, :compaction, :stop]
    handler = make_ref()

    :ok = :telemetry.attach(handler, event, &__MODULE__.capture_compaction/4, owner)
    on_exit(fn -> :telemetry.detach(handler) end)

    profile = :anthropic_messages_v1

    url =
      serve(profile, :buffered, [
        signed_turn(profile, "old", text: "first"),
        final(),
        final(),
        final()
      ])

    model = prefix_model(profile, url)

    old = [
      input(String.duplicate("old data ", 80)),
      Message.new_response([%Part.Text{content: "earlier answer"}])
    ]

    origin = old ++ [input("another question")]
    assert {:ok, response, _} = direct(model, origin)
    history = origin ++ [response]

    assert {:no_change} =
             ExAgent.Compaction.Summary.compact(
               history,
               [threshold_tokens: 100_000, summarize: fn _ -> flunk("under threshold") end],
               %{model: model}
             )

    for {options, expected} <- [
          {[], :kept},
          {[preserve_signed_prefix: false, keep_recent: 2], :rewritten},
          {[preserve_signed_prefix: false, keep_recent: 0], :removed}
        ] do
      opts =
        Keyword.merge(
          [
            threshold_tokens: 0,
            keep_recent: 0,
            summarize: fn messages ->
              send(owner, {:summarized, length(messages)})
              "short context"
            end
          ],
          options
        )

      capability = ExAgent.Compaction.capability(ExAgent.Compaction.Summary, opts)
      agent = ExAgent.new(model: model, capabilities: [capability])
      assert {:ok, %{output: "done"}} = run(agent, :buffered, message_history: history)

      case expected do
        :kept ->
          refute_received {:summarized, _}
          refute_received {:prefix_reset, _, _}
          assert_received {:compaction, %{status: :no_change, skip_reason: :protected_prefix}}

        :rewritten ->
          assert_received {:summarized, n} when n > 0
          assert_received {:prefix_reset, %{dropped_blocks: 1}, %{reasons: [:history_changed]}}

        :removed ->
          assert_received {:summarized, n} when n > 0
          assert_received {:prefix_reset, %{dropped_blocks: 1}, %{reasons: [:projection_removed]}}
      end
    end

    assert [{_, _}, {_, preserved}, {_, rewritten}, {_, removed}] = requests()
    assert replayed(preserved) == ["old"]
    assert replayed(rewritten) == []
    assert replayed(removed) == []
    assert Jason.encode!(rewritten) =~ "short context"
    assert Jason.encode!(removed) =~ "short context"
  end

  def capture_compaction(_, _, metadata, owner), do: send(owner, {:compaction, metadata})

  for {profile, list_key} <- [
        {:anthropic_messages_v1, "messages"},
        {:openai_responses_v1, "input"}
      ] do
    @profile profile
    @list_key list_key
    @tag :job_notice
    test "#{profile}: a restored job notice stays an unprivileged turn input" do
      notice = %Part.JobNotice{
        job_id: "job_fixture",
        tool_name: ~s(lookup "résumé"),
        status: :failed
      }

      text = Part.JobNotice.text(notice)
      url = serve(@profile, :buffered, [final("Observed"), final("Continued")])
      agent = ExAgent.new(model: model(@profile, url))
      server = start_supervised!({ExAgent.Server, agent: agent})

      assert {:ok, %{output: "Observed", messages: messages}} =
               ExAgent.Server.chat(server, notice)

      assert {:ok, [%Message.Request{parts: [^notice]}, %Message.Response{}] = restored} =
               messages |> Message.to_json() |> Message.from_json()

      assert {:ok, %{output: "Continued"}} =
               ExAgent.run(agent, "Carry on", message_history: restored)

      assert [{_, first}, {_, replay}] = requests()

      content =
        if @profile == :anthropic_messages_v1,
          do: text,
          else: [%{"type" => "input_text", "text" => text}]

      wire = %{"role" => "user", "content" => content}
      assert first[@list_key] == [wire]
      assert [^wire, %{"role" => "assistant"}, %{"role" => "user"}] = replay[@list_key]
      refute first["system"]
      refute replay["system"]
      refute first["instructions"]
      refute replay["instructions"]
    end
  end

  # --- R1.2 per profile (K7.3a, K7.4a) ----------------------------------------

  for profile <- @profiles, mode <- @modes do
    @profile profile
    @mode mode

    @tag :tool_images
    test "#{profile} #{mode}: a screenshot is nested in the matching tool output" do
      url = serve(@profile, @mode, [turn(calls: [call(~s({"arguments":{}}))]), final()])

      data =
        "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAAAAAA6fptVAAAACklEQVR4nGP4DwABAQEAsTj2FAAAAABJRU5ErkJggg=="

      parts = [
        %{"type" => "text", "text" => "screen"},
        %{"type" => "image", "media_type" => "image/png", "data" => data}
      ]

      tool = %{tool(@empty) | result_mode: :multimodal, call: fn _, _ -> {:content, parts} end}

      assert {:ok, %{output: "done", tool_calls: 1}} =
               run(ExAgent.new(model: model(@profile, url), tools: [tool]), @mode)

      assert [_, {_, body}] = requests()
      assert_image_output(@profile, body, data)
    end

    @tag :sandbox_capture
    test "#{profile} #{mode}: a scoped sandbox capture uses the stock image result route" do
      id = "tool-" <> String.duplicate("a", 64)
      args = Jason.encode!(%{"arguments" => %{"operation_id" => id}})
      capture = %{call(args) | name: "sandbox_capture"}
      url = serve(@profile, @mode, [turn(calls: [capture]), final()])
      model = model(@profile, url)
      {tool, ^id} = ExAgent.Test.Image.sandbox_capture!(model)

      assert {:ok, %{output: "done", tool_calls: 1}} =
               run(ExAgent.new(model: model, tools: [tool]), @mode)

      assert [_, {_, body}] = requests()
      data = ExAgent.Test.Image.png_base64()

      if @profile == :openai_responses_v1 do
        assert [%{"call_id" => "call_1", "output" => [image]}] =
                 Enum.filter(body["input"], &(&1["type"] == "function_call_output"))

        assert image == %{
                 "type" => "input_image",
                 "image_url" => "data:image/png;base64," <> data
               }
      else
        assert %{"content" => [%{"tool_use_id" => "call_1", "content" => [image]}]} =
                 List.last(body["messages"])

        assert image == %{
                 "type" => "image",
                 "source" => %{"type" => "base64", "media_type" => "image/png", "data" => data}
               }
      end
    end

    test "#{profile} #{mode}: zero retries and invalid envelopes prevent tool execution" do
      # A buffered Messages body carries `input` as parsed JSON, so truncation
      # only exists on the streamed wire.
      cases =
        if @profile == :anthropic_messages_v1 and @mode == :buffered,
          do: Enum.filter(@invalid, &match?({:ok, _}, Jason.decode(&1))),
          else: @invalid

      url = serve(@profile, @mode, Enum.map(cases, &turn(calls: [call(&1)])))
      agent = ExAgent.new(model: model(@profile, url), tools: [%{tool(@empty) | max_retries: 0}])

      for arguments <- cases do
        assert {:error, %ExAgent.RunError{}} = run(agent, @mode),
               "#{inspect(arguments)} was accepted"

        refute_receive {:effect, _, _}, 0
      end

      assert length(requests()) == length(cases)
    end

    test "#{profile} #{mode}: empty and non-empty envelopes execute exactly once" do
      for {schema, args, nested} <- [
            {@empty, %{}, @empty},
            {@object, %{"value" => 7}, @object},
            {%{}, %{"extra" => 1}, %{"type" => "object"}}
          ] do
        wire = Jason.encode!(%{"arguments" => args})
        url = serve(@profile, @mode, [turn(calls: [call(wire)]), final()])
        agent = ExAgent.new(model: model(@profile, url), tools: [tool(schema)])

        assert {:ok, %{output: "done", tool_calls: 1}} = run(agent, @mode)
        assert_receive {:effect, "call_1", ^args}
        refute_receive {:effect, _, _}, 0
        assert [{_, first}, {_, _second}] = requests()
        assert [definition] = first["tools"]
        parameters = definition["input_schema"] || definition["parameters"]
        # Responses strict mode spells out an empty `required`.
        assert Map.delete(parameters["properties"]["arguments"], "required") ==
                 Map.delete(nested, "required")

        assert Map.get(parameters["properties"]["arguments"], "required", []) ==
                 Map.get(nested, "required", [])

        assert parameters["required"] == ["arguments"]
      end
    end

    test "#{profile} #{mode}: complete arguments cannot authorize an incomplete terminal" do
      finishes =
        case {@profile, @mode} do
          {:anthropic_messages_v1, :buffered} ->
            [:length, :filter, :pause, :unknown, nil]

          {:anthropic_messages_v1, _} ->
            [:length, :filter, :pause, :unknown, nil]

          {:openai_responses_v1, :buffered} ->
            [:length, :filter, "failed", "cancelled", "in_progress", "queued", :missing]

          {:openai_responses_v1, _} ->
            [:length, :filter, nil]
        end

      calls = [call(Jason.encode!(%{"arguments" => %{}}))]
      url = serve(@profile, @mode, Enum.map(finishes, &turn(calls: calls, finish: &1)))
      agent = ExAgent.new(model: model(@profile, url), tools: [tool(@empty)])

      for finish <- finishes do
        assert {:error, %ExAgent.RunError{reason: reason}} = run(agent, @mode),
               "terminal #{inspect(finish)} was accepted"

        if finish == "cancelled", do: assert(reason == {:incomplete_response, :cancelled})

        refute_receive {:effect, _, _}, 0
      end
    end
  end

  test "stock Responses sends an explicit summary preference and AG-UI only shows the reviewed summary" do
    for mode <- @modes do
      turn =
        turn(text: "Done", reasoning: [{"rs_summary", "HIDDEN ENCRYPTED", "Provider summary"}])

      url = serve(:openai_responses_v1, mode, [turn])

      model =
        model(:openai_responses_v1, url,
          reasoning_mode: :enabled,
          provider_options: [reasoning_summary: :auto]
        )

      agent = ExAgent.new(model: model)
      server = start_supervised!({Server, agent: agent}, id: make_ref())
      assert {:ok, %{agent_id: agent_id}} = Server.health(server)
      assert {:ok, page} = Server.history_page(server, projection: :chat, include_draft: true)
      {chat, _} = Chat.apply_page(Chat.new(nil, agent_id), page)

      assert {:ok, %{run_id: id, output: "Done"}} =
               Server.chat(server, "go", stream_text: mode != :buffered)

      assert_receive {:wire, "/v1/responses",
                      %{"reasoning" => %{"summary" => "auto"}, "store" => false}}

      assert {:ok, %{items: events}} = Server.events_since(server, chat.cursor)
      redact = fn :reasoning_summary, "Provider summary" -> {:ok, "Reviewed"} end
      encoder = AGUI.new(chat, id, reasoning: redact)

      {encoded, final} =
        Enum.flat_map_reduce(events, encoder, fn event, enc ->
          {enc, emitted} = AGUI.push(enc, event)
          {emitted, enc}
        end)

      assert AGUI.finished?(final)

      assert [%{"delta" => "Reviewed"}] =
               Enum.filter(encoded, &(&1["type"] == "REASONING_MESSAGE_CONTENT"))

      refute Jason.encode!(encoded) =~ "HIDDEN ENCRYPTED"
      refute Jason.encode!(encoded) =~ "Provider summary"
    end
  end

  test "Responses status is authoritative for buffered text as well as tools" do
    for {status, reason} <- [{"cancelled", :cancelled}, {:missing, :incomplete}] do
      url = serve(:openai_responses_v1, :buffered, [turn(text: "draft", finish: status)])
      model = model(:openai_responses_v1, url, model: "openai:gpt-4o-mini", profile: :text_v1)
      agent = ExAgent.new(model: model)

      assert {:error,
              %ExAgent.RunError{reason: {:incomplete_response, ^reason}, partial: partial}} =
               ExAgent.run(agent, "go")

      assert %{input_tokens: 11, output_tokens: 7} = partial.usage
      refute Enum.any?(partial.messages, &is_struct(&1, Message.Response))
    end
  end

  # --- usage evidence and request telemetry (K5 cut 7, K7) --------------------

  defp observe_requests do
    owner = self()
    handler = "profiles-usage-#{System.unique_integer([:positive])}"

    :telemetry.attach_many(
      handler,
      [[:exagent, :model, :request, :stop], [:exagent, :model, :request, :exception]],
      fn [_, _, _, kind], measurements, metadata, _ ->
        send(owner, {:request, kind, Map.delete(measurements, :duration), metadata})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)
  end

  defp accounting(result), do: List.last(result.messages).usage.accounting

  for profile <- @profiles, mode <- @modes do
    @profile profile
    @mode mode

    test "#{profile} #{mode}: unreported cache and reasoning are unavailable, never zero" do
      observe_requests()
      thinking = if @profile == :anthropic_messages_v1, do: [{"Plan.", "sig-usage"}], else: []
      url = serve(@profile, @mode, [turn(text: "done", thinking: thinking)])
      model = model(@profile, url, reasoning_mode: :enabled)

      assert {:ok, result} = run(ExAgent.new(model: model), @mode)
      assert_receive {:request, :stop, measurements, _}
      assert measurements == %{input_tokens: 11, output_tokens: 7}

      accounting = accounting(result)
      assert accounting["availability"]["cache_read"] == "unavailable"
      assert accounting["availability"]["cache_write"] == "unavailable"
      assert accounting["availability"]["reasoning"] == "unavailable"
      assert accounting["reasoning_semantics"] == "included_in_output"

      assert accounting["input_semantics"] ==
               if(@profile == :anthropic_messages_v1, do: "exclusive_cache", else: "inclusive")

      # The catalogue prices cache tokens these counts did not cover.
      assert accounting["cost"]["cents"] == nil
      assert accounting["cost"]["availability"] in ~w(partial unavailable)
    end

    test "#{profile} #{mode}: an incomplete terminal is a request stop with its tokens" do
      observe_requests()
      url = serve(@profile, @mode, [turn(text: "trunc", finish: :length)])

      assert {:error, %ExAgent.RunError{reason: {:incomplete_response, :length}}} =
               run(ExAgent.new(model: model(@profile, url)), @mode)

      assert_receive {:request, :stop, measurements, %{finish_reason: :length} = metadata}
      assert measurements == %{input_tokens: 11, output_tokens: 7}
      assert metadata.usage_status == :complete
      refute_receive {:request, :exception, _, _}, 0
    end
  end

  test "anthropic: prompt_cache marks the last tool, the system and the newest message" do
    url =
      serve(:anthropic_messages_v1, :buffered, [
        turn(calls: [call(~s({"arguments":{"value":1}}))]),
        final()
      ])

    model = model(:anthropic_messages_v1, url, prompt_cache: [ttl: "1h"])
    agent = ExAgent.new(model: model, instructions: "Stable policy.", tools: [tool()])
    assert {:ok, %{output: "done"}} = run(agent, :buffered)
    control = %{"type" => "ephemeral", "ttl" => "1h"}

    assert [{_, first}, {_, second}] = requests()
    assert length(second["messages"]) == 3

    for body <- [first, second] do
      assert List.last(body["tools"])["cache_control"] == control
      # The last system block (after the envelope instruction) carries the mark.
      assert %{"text" => "Stable policy.", "cache_control" => ^control} =
               List.last(body["system"])

      assert Enum.count(body["system"], &Map.has_key?(&1, "cache_control")) == 1
      assert List.last(List.last(body["messages"])["content"])["cache_control"] == control
      # Stock adds one breakpoint per section, within Anthropic's limit of four.
      assert length(Regex.scan(~r/"cache_control"/, Jason.encode!(body))) == 3
    end

    # Only the newest message moves; the earlier prefix is resent unchanged.
    assert [%{"role" => "user", "content" => "go"} | _] = second["messages"]

    # `true` keeps the default TTL, and caching stays outside the binding.
    url = serve(:anthropic_messages_v1, :buffered, [final()])
    cached = model(:anthropic_messages_v1, url, prompt_cache: true)
    assert {:ok, _} = run(ExAgent.new(model: cached, instructions: "Stable policy."), :buffered)
    assert [{_, body} | _] = requests()
    assert [%{"cache_control" => %{"type" => "ephemeral"} = default}] = body["system"]
    refute Map.has_key?(default, "ttl")

    assert Model.continuation_binding(cached) ==
             Model.continuation_binding(model(:anthropic_messages_v1, url))

    for cache <- [[key: "tenant"], [ttl: "2h"], [ttl: "1h", ttl: "1h"]] do
      assert_raise ArgumentError, ~r/:prompt_cache: expected .* for :anthropic/, fn ->
        model(:anthropic_messages_v1, url, prompt_cache: cache)
      end
    end
  end

  test "anthropic: reported cache counts, zero included, are available; thinking never is" do
    observe_requests()

    usage = %{
      "input_tokens" => 11,
      "output_tokens" => 7,
      "cache_read_input_tokens" => 0,
      "cache_creation_input_tokens" => 3,
      "output_tokens_details" => %{"thinking_tokens" => 5}
    }

    url =
      serve(:anthropic_messages_v1, :buffered, [
        turn(text: "done", thinking: [{"Plan.", "sig-usage"}], usage: usage)
      ])

    model = model(:anthropic_messages_v1, url, reasoning_mode: :enabled)
    assert {:ok, result} = run(ExAgent.new(model: model), :buffered)
    assert_receive {:request, :stop, measurements, _}

    assert measurements == %{
             input_tokens: 11,
             output_tokens: 7,
             cache_read_tokens: 0,
             cache_write_tokens: 3
           }

    assert accounting(result)["availability"]["reasoning"] == "unavailable"
  end

  test "responses: reported cached and reasoning details are available" do
    observe_requests()

    usage = %{
      "input_tokens" => 11,
      "output_tokens" => 7,
      "total_tokens" => 18,
      "input_tokens_details" => %{"cached_tokens" => 2},
      "output_tokens_details" => %{"reasoning_tokens" => 5}
    }

    url = serve(:openai_responses_v1, :buffered, [turn(text: "done", usage: usage)])
    assert {:ok, _} = run(ExAgent.new(model: model(:openai_responses_v1, url)), :buffered)
    assert_receive {:request, :stop, measurements, _}

    assert measurements == %{
             input_tokens: 11,
             output_tokens: 7,
             cache_read_tokens: 2,
             reasoning_tokens: 5
           }
  end

  for profile <- @profiles do
    @profile profile

    test "#{profile}: a response without a usage block measures nothing" do
      observe_requests()
      url = serve(@profile, :buffered, [turn(text: "done", usage: :none)])
      assert {:ok, result} = run(ExAgent.new(model: model(@profile, url)), :buffered)

      assert_receive {:request, :stop, measurements,
                      %{usage_status: :unknown, usage_quality: nil}}

      assert measurements == %{}
      accounting = accounting(result)
      assert Enum.all?(Map.values(accounting["availability"]), &(&1 == "unavailable"))
      assert accounting["cost"]["availability"] == "unavailable"
    end
  end

  # --- K7.3 Anthropic Messages -------------------------------------------------

  @signature "EqQBCkYIBxgCKkB+/x9ZpQ==é"
  @redacted "RVJSOk5ldmVyIHJlYWQgdGhpcw=="

  for mode <- @modes do
    @mode mode

    test "anthropic #{mode}: turn two replays signed and redacted thinking and the same input" do
      args = %{"value" => 7}

      first =
        turn(
          thinking: [{"Plan the call.", @signature}],
          redacted: [@redacted],
          text: "Calling.",
          calls: [call(Jason.encode!(%{"arguments" => args}), "toolu_1")]
        )

      url = serve(:anthropic_messages_v1, @mode, [first, final()])
      model = model(:anthropic_messages_v1, url, reasoning_mode: :enabled)
      agent = ExAgent.new(model: model, tools: [tool()])

      assert {:ok, %{output: "done"} = result} = run(agent, @mode)
      assert_receive {:effect, "toolu_1", ^args}
      assert [{"/v1/messages", one}, {"/v1/messages", two}] = requests()
      assert one["thinking"] == %{"type" => "enabled", "budget_tokens" => 2048}

      assert [_user, %{"role" => "assistant", "content" => replayed}, _result] = two["messages"]

      assert replayed == [
               %{"type" => "thinking", "thinking" => "Plan the call.", "signature" => @signature},
               %{"type" => "redacted_thinking", "data" => @redacted},
               %{"type" => "text", "text" => "Calling."},
               %{
                 "type" => "tool_use",
                 "id" => "toolu_1",
                 "name" => "effect",
                 "input" => %{"arguments" => args}
               }
             ]

      # The persisted continuation is the authority: a JSON round trip replays
      # the same bytes on a later request.
      assert [_, response | _] = result.messages
      assert response.continuation["version"] == 5
      assert response.continuation["profile"] == "anthropic_messages_v1"

      assert response.continuation["reasoning"] == [
               %{
                 "kind" => "anthropic_thinking",
                 "text" => "Plan the call.",
                 "signature" => @signature
               },
               %{"kind" => "anthropic_redacted", "data" => @redacted}
             ]

      # The visible part carries the text; the continuation keeps the signature.
      assert [%Part.Thinking{content: "Plan the call."}] =
               Enum.filter(response.parts, &match?(%Part.Thinking{}, &1))

      assert {:ok, restored} = result.messages |> Message.to_json() |> Message.from_json()

      assert :ok =
               Model.validate_resume(model, restored, nil, %ModelRequestParameters{
                 function_tools: [tool()]
               })
    end
  end

  test "anthropic: required output with thinking keeps auto tool choice and the thinking" do
    output =
      turn(
        thinking: [{"Answer with the tool.", @signature}],
        calls: [
          %{id: "toolu_out", name: "final_result", arguments: ~s({"arguments":{"value":3}})}
        ]
      )

    url = serve(:anthropic_messages_v1, :buffered, [output])
    model = model(:anthropic_messages_v1, url, reasoning_mode: :enabled)

    assert {:ok, %{output: %Answer{value: 3}} = result} =
             run(ExAgent.new(model: model, output: Answer), :buffered)

    assert [{_, payload}] = requests()
    assert payload["tool_choice"] == %{"type" => "auto"}
    assert payload["thinking"] == %{"type" => "enabled", "budget_tokens" => 2048}
    assert [_, response | _] = result.messages
    assert [%Part.Thinking{content: "Answer with the tool."} | _] = response.parts

    assert response.continuation["reasoning"] == [
             %{
               "kind" => "anthropic_thinking",
               "text" => "Answer with the tool.",
               "signature" => @signature
             }
           ]

    # Without thinking the same output is forced, as in 2.x.
    url = serve(:anthropic_messages_v1, :buffered, [%{output | thinking: []}])
    model = model(:anthropic_messages_v1, url)
    assert model.reasoning_mode == :disabled

    assert {:ok, %{output: %Answer{value: 3}}} =
             run(ExAgent.new(model: model, output: Answer), :buffered)

    assert [{_, payload}] = requests()
    assert payload["tool_choice"] == %{"type" => "any"}
    refute Map.has_key?(payload, "thinking")
  end

  @tag :forced_tool_choice
  test "required output keeps the provider's supported tool choice and thinking mode" do
    output = turn(calls: [%{call(~s({"arguments":{"value":3}})) | name: "final_result"}])

    for {profile, id, wire} <- [
          {:anthropic_messages_v1, "anthropic:claude-haiku-5-5", %{"type" => "any"}},
          {:openai_responses_v1, "openai:gpt-5.5", "required"},
          {:anthropic_messages_v1, "anthropic:claude-sonnet-5-5", %{"type" => "auto"}}
        ] do
      url = serve(profile, :buffered, [output])
      agent = ExAgent.new(model: model(profile, url, model: id), output: Answer)
      assert {:ok, %{output: %Answer{value: 3}}} = run(agent, :buffered)
      assert [{_, body}] = requests()
      assert body["tool_choice"] == wire

      case id do
        "anthropic:claude-haiku-5-5" -> assert body["thinking"] == %{"type" => "disabled"}
        "anthropic:claude-sonnet-5-5" -> assert body["thinking"] == %{"type" => "between_tools"}
        _ -> refute Map.has_key?(body, "thinking")
      end
    end
  end

  @tag :forced_tool_choice
  test "a text answer from Sonnet retries through the typed output contract and can exhaust it" do
    profile = :anthropic_messages_v1
    output = turn(calls: [%{call(~s({"arguments":{"value":3}})) | name: "final_result"}])

    for next <- [output, final()] do
      url = serve(profile, :buffered, [final(), next])
      adapter = model(profile, url, model: "anthropic:claude-sonnet-5-5")
      agent = ExAgent.new(model: adapter, output: Answer, output_retries: 1)
      result = run(agent, :buffered)

      if next == output do
        assert {:ok, %{output: %Answer{value: 3}, request_count: 2}} = result
      else
        assert {:error, %ExAgent.RunError{partial: %{request_count: 2}} = error} = result
        assert match?({:output_retries_exhausted, _}, error.reason)
      end

      assert [{_, first}, {_, retry}] = requests()
      assert first["tool_choice"] == %{"type" => "auto"}
      assert retry["tool_choice"] == %{"type" => "auto"}
      assert length(retry["messages"]) > length(first["messages"])
    end
  end

  @tag :forced_tool_choice
  test "the catalogue capability and inline overrides cover normal and final named choices" do
    profile = :anthropic_messages_v1
    output = turn(calls: [%{call(~s({"arguments":{"value":3}})) | name: "final_result"}])
    {:ok, sonnet} = ReqLLM.model("anthropic:claude-sonnet-5-5")
    {:ok, haiku} = ReqLLM.model("anthropic:claude-haiku-5-5")

    for {spec, forced?} <- [
          {sonnet, false},
          {put_in(sonnet.capabilities[:tools][:forced_choice], true), true},
          {put_in(haiku.capabilities[:tools][:forced_choice], false), false},
          {"anthropic:claude-fable-5-2", false},
          {"anthropic:claude-opus-5-5", false}
        ] do
      url = serve(profile, :buffered, [output])
      adapter = model(profile, url, model: spec)
      assert Map.get(Model.profile(adapter), :forced_tool_choice) == forced?
      fallback = ExAgent.Models.Fallback.new(models: [adapter, model(profile, url)])
      assert Map.get(Model.profile(fallback), :forced_tool_choice) == forced?
      agent = ExAgent.new(model: adapter, output: Answer, max_steps: 1, on_max_steps: :final)
      assert {:ok, %{output: %Answer{value: 3}}} = run(agent, :buffered)
      assert [{_, body}] = requests()

      expected =
        if forced?, do: %{"type" => "tool", "name" => "final_result"}, else: %{"type" => "auto"}

      assert body["tool_choice"] == expected
    end
  end

  test "fragmented stock Anthropic and Responses arguments preview the logical output" do
    for profile <- @profiles do
      call = %{call(~s({"arguments":{"value":7,"label":"later"}})) | name: "final_result"}
      url = serve(profile, :fragmented, [turn(calls: [call])])
      agent = ExAgent.new(model: model(profile, url), output: Bounded)
      elements = Enum.to_list(ExAgent.run_stream(agent, "go"))
      assert {:result, %{output: %Bounded{value: 7, label: "later"}}} = List.last(elements)

      assert Enum.any?(
               elements,
               &match?({:output_partial, %{step: 1, output: %Bounded{value: 7}}}, &1)
             )

      refute Enum.any?(elements, &match?({:tool_call_delta, _}, &1))
    end
  end

  test "anthropic: a thinking budget that does not fit max_tokens rejects before IO" do
    url = serve(:anthropic_messages_v1, :stream, [])
    model = model(:anthropic_messages_v1, url, reasoning_mode: :enabled, reasoning_effort: "high")

    assert [{:error, %RequestError{reason: {:unsupported, :thinking_budget}}}] =
             model
             |> Model.request_stream([prompt()], %ModelSettings{}, %ModelRequestParameters{})
             |> Enum.to_list()

    assert requests() == []
  end

  test "anthropic: thinking deltas are provisional events and the chunk limit stops effects" do
    thinking = "Weighing it."

    url =
      serve(:anthropic_messages_v1, :fragmented, [
        turn(thinking: [{thinking, @signature}], calls: [call(~s({"arguments":{}}))])
      ])

    model = model(:anthropic_messages_v1, url, reasoning_mode: :enabled)
    params = %ModelRequestParameters{function_tools: [tool(@empty)]}
    events = model |> Model.request_stream([prompt()], %ModelSettings{}, params) |> Enum.to_list()

    deltas = for {:thinking_delta, text} <- events, do: text
    assert Enum.join(deltas) == thinking and length(deltas) == String.length(thinking)
    assert {:response, response, _} = List.last(events)
    assert [%Part.ToolCall{args: %{}}] = Message.Response.tool_calls(response)
    _ = requests()

    # More public chunks than the stream admits (thinking deltas count like
    # any other): an incomplete terminal with zero effects, even though a
    # complete tool call follows.
    url =
      serve(:anthropic_messages_v1, :fragmented, [
        turn(
          thinking: [{thinking, @signature}],
          text: String.duplicate("x", 4096),
          calls: [call(~s({"arguments":{}}))]
        )
      ])

    agent =
      ExAgent.new(
        model: model(:anthropic_messages_v1, url, reasoning_mode: :enabled),
        tools: [tool(@empty)]
      )

    assert {:error,
            %ExAgent.RunError{
              reason: {:model_request_failed, %RequestError{reason: {:stream_limit, :chunks}}}
            }} = run(agent, :fragmented)

    refute_receive {:effect, _, _}, 0
  end

  # --- K7.4 OpenAI Responses ---------------------------------------------------

  @encrypted "gAAAAABpZ2VuY3J5cHRlZC1yZWFzb25pbmc+/=="

  defp assert_image_output(:openai_responses_v1, body, data) do
    assert [%{"call_id" => "call_1", "output" => [caption, image]}] =
             Enum.filter(body["input"], &(&1["type"] == "function_call_output"))

    assert caption == %{"type" => "input_text", "text" => "screen"}
    assert image == %{"type" => "input_image", "image_url" => "data:image/png;base64," <> data}
  end

  defp assert_image_output(:anthropic_messages_v1, body, data) do
    assert %{
             "role" => "user",
             "content" => [
               %{
                 "type" => "tool_result",
                 "tool_use_id" => "call_1",
                 "content" => [caption, image]
               }
             ]
           } = List.last(body["messages"])

    assert caption == %{"type" => "text", "text" => "screen"}

    assert image == %{
             "type" => "image",
             "source" => %{"type" => "base64", "media_type" => "image/png", "data" => data}
           }
  end

  for mode <- @modes do
    @mode mode

    test "responses #{mode}: turn two resends encrypted reasoning statelessly" do
      args = %{"value" => 7}

      first =
        turn(
          reasoning: [{"rs_1", @encrypted, "Plan."}],
          calls: [call(Jason.encode!(%{"arguments" => args}))]
        )

      url = serve(:openai_responses_v1, @mode, [first, final()])
      model = model(:openai_responses_v1, url)
      assert model.reasoning_mode == :enabled

      assert {:ok, %{output: "done"} = result} =
               run(ExAgent.new(model: model, tools: [tool()]), @mode)

      assert_receive {:effect, "call_1", ^args}
      assert [{"/v1/responses", one}, {"/v1/responses", two}] = requests()

      for payload <- [one, two] do
        assert payload["store"] == false
        assert payload["include"] == ["reasoning.encrypted_content"]
        refute Map.has_key?(payload, "previous_response_id")
      end

      assert [reasoning] = Enum.filter(two["input"], &(&1["type"] == "reasoning"))
      assert reasoning["id"] == "rs_1" and reasoning["encrypted_content"] == @encrypted
      assert [replayed_call] = Enum.filter(two["input"], &(&1["type"] == "function_call"))
      assert replayed_call["call_id"] == "call_1"
      assert Jason.decode!(replayed_call["arguments"]) == %{"arguments" => args}
      assert [output] = Enum.filter(two["input"], &(&1["type"] == "function_call_output"))
      assert output["call_id"] == "call_1"

      assert [_, response | _] = result.messages

      assert response.continuation["reasoning"] == [
               %{
                 "kind" => "responses_reasoning",
                 "id" => "rs_1",
                 "encrypted_content" => @encrypted,
                 "summary" => [%{"type" => "summary_text", "text" => "Plan."}]
               }
             ]
    end
  end

  test "responses: strict only where OpenAI strict mode keeps the envelope schema" do
    url = serve(:openai_responses_v1, :buffered, [final()])
    model = model(:openai_responses_v1, url, model: "openai:gpt-4o-mini")
    {:ok, resolved} = ReqLLM.model("openai:gpt-4o-mini")
    assert resolved.capabilities.tools.strict == true
    assert model.reasoning_mode == :disabled

    # Stock strict mode would require `note` and close `open`: both stay non-strict.
    optional = %{
      "type" => "object",
      "properties" => %{"value" => %{"type" => "integer"}, "note" => %{"type" => "string"}},
      "required" => ["value"]
    }

    open = %{"type" => "object", "properties" => %{"value" => %{"type" => "integer"}}}

    closed = %{
      "type" => "object",
      "properties" => %{
        "items" => %{
          "type" => "array",
          "minItems" => 1,
          "items" => %{
            "anyOf" => [%{"type" => "string", "pattern" => "^[a-z]+$"}, %{"enum" => [nil]}]
          }
        },
        "level" => %{"type" => ["integer", "null"], "minimum" => 0, "description" => "Level"}
      },
      "required" => ["level", "items"],
      "additionalProperties" => false
    }

    tools =
      for {name, schema} <- [
            {"object", @object},
            {"closed", closed},
            {"implicit", Map.delete(closed, "additionalProperties")},
            {"optional", optional},
            {"open", open},
            {"formatted",
             put_in(@object, ["properties", "value"], %{"type" => "string", "format" => "date"})}
          ],
          do: %{tool(schema) | name: name}

    assert {:ok, %{output: "done"}} = run(ExAgent.new(model: model, tools: tools), :buffered)
    assert [{_, payload}] = requests()
    strict = Map.new(payload["tools"], &{&1["name"], &1["strict"]})

    assert strict == %{
             "object" => true,
             "closed" => true,
             "implicit" => false,
             "optional" => false,
             "open" => false,
             "formatted" => false
           }

    # A qualifying schema reaches the wire unchanged apart from the closed objects.
    object = Enum.find(payload["tools"], &(&1["name"] == "object"))
    assert object["parameters"]["properties"]["arguments"] == @object
    assert object["parameters"]["required"] == ["arguments"]
    assert payload["store"] == false
    refute Map.has_key?(payload, "include")
  end

  test "responses: a strict call without the envelope fails with zero retries" do
    url = serve(:openai_responses_v1, :buffered, [turn(calls: [call(~s({"value":7}))])])

    agent =
      ExAgent.new(model: model(:openai_responses_v1, url), tools: [%{tool() | max_retries: 0}])

    assert {:error, %ExAgent.RunError{reason: {:model_request_failed, error}}} =
             run(agent, :buffered)

    assert error.reason == :invalid_tool_arguments
    assert [{_, payload}] = requests()
    assert [%{"strict" => true}] = payload["tools"]
    refute_receive {:effect, _, _}, 0
  end

  test "Responses strict limits include the envelope, sibling properties and anyOf branches" do
    object = fn props ->
      %{
        "type" => "object",
        "properties" => props,
        "required" => Map.keys(props),
        "additionalProperties" => false
      }
    end

    wrap = fn schema -> object.(%{"arguments" => schema}) end
    enum = fn n -> %{"type" => "integer", "enum" => Enum.to_list(1..n)} end
    combined = fn n -> wrap.(object.(%{"a" => enum.(500), "b" => %{"anyOf" => [enum.(n)]}})) end
    assert Envelope.strict?(combined.(500))
    refute Envelope.strict?(combined.(501))

    agent = ExAgent.new(model: %ExAgent.Models.Test{}, output: object.(%{"code" => enum.(1001)}))
    {_, tools, _, _} = ExAgent.Run.Output.output_config(agent)
    refute Envelope.strict?(Envelope.prepare!(tools)["final_result"].wire)
    refute Envelope.strict?(wrap.(%{"type" => "object", "properties" => %{}}))

    text = %{"type" => "string"}
    props = Map.new(1..4999, &{Integer.to_string(&1), text})
    assert Envelope.strict?(wrap.(object.(props)))
    refute Envelope.strict?(wrap.(object.(Map.put(props, "more", text))))
    nested = Enum.reduce(1..9, text, fn _, sub -> object.(%{"v" => sub}) end)
    assert Envelope.strict?(wrap.(nested))
    refute Envelope.strict?(wrap.(wrap.(nested)))

    # "arguments" consumes nine characters of the shared string budget.
    name = String.duplicate("π", 119_991)
    assert Envelope.strict?(wrap.(object.(%{name => text})))
    refute Envelope.strict?(wrap.(object.(%{(name <> "x") => text})))

    small = Enum.map(1..250, &Integer.to_string/1)
    remaining = 15_000 - Enum.sum(Enum.map(small, &byte_size/1))
    final = String.duplicate("π", remaining)
    limit = fn value -> wrap.(%{"type" => "string", "enum" => [value | small]}) end
    assert Envelope.strict?(limit.(final))
    refute Envelope.strict?(limit.(final <> "π"))
  end

  test "Anthropic and Responses map schemas use each stock wire mode" do
    schema = put_in(@object, ["properties", "value", "minimum"], 2)

    for profile <- @profiles, mode <- [:tool, :native, :prompted] do
      turns =
        for n <- [1, 7] do
          if mode == :tool do
            c = call(Jason.encode!(%{arguments: %{value: n}}), "call_#{n}")
            turn(calls: [%{c | name: "final_result"}])
          else
            final(Jason.encode!(%{value: n}))
          end
        end

      url = serve(profile, :stream, turns)
      opts = if profile == :openai_responses_v1, do: [model: "openai:gpt-4o-mini"], else: []
      agent = ExAgent.new(model: model(profile, url, opts), output: schema, output_mode: mode)
      assert {:ok, %{output: %{"value" => 7}, request_count: 2}} = run(agent, :stream)
      assert [{_, first}, {_, _}] = requests()

      if mode == :native do
        if profile == :openai_responses_v1 do
          assert first["text"]["format"]["schema"] == schema
        else
          assert first["output_config"]["format"]["schema"] == @object
        end
      end
    end
  end

  test "native map schemas outside the qualified profile fail at construction" do
    for profile <- @profiles do
      adapter = model(profile, "http://127.0.0.1:1")
      schema = Map.put(@object, "$defs", %{"child" => %{"type" => "string"}})

      assert_raise ArgumentError, ~r/cannot express/, fn ->
        ExAgent.new(model: adapter, output: schema, output_mode: :native)
      end
    end

    assert_raise ArgumentError, ~r/additionalProperties/, fn ->
      ExAgent.new(
        model: model(:anthropic_messages_v1, "http://127.0.0.1:1"),
        output: %{"type" => "object"},
        output_mode: :native
      )
    end

    fallback =
      ExAgent.Models.Fallback.new(models: Enum.map(@profiles, &model(&1, "http://127.0.0.1:1")))

    assert_raise ArgumentError, ~r/additionalProperties/, fn ->
      ExAgent.new(model: fallback, output: %{"type" => "object"}, output_mode: :native)
    end

    collision = %{
      type: "object",
      properties: %{x: %{oneOf: [%{type: "integer"}], anyOf: [%{type: "integer"}]}}
    }

    assert_raise ArgumentError, ~r/oneOf/, fn ->
      ExAgent.new(
        model: model(:anthropic_messages_v1, "http://127.0.0.1:1"),
        output: collision,
        output_mode: :native
      )
    end
  end

  test "Anthropic native map checks scalar choices and projected complexity before IO" do
    adapter = model(:anthropic_messages_v1, "http://127.0.0.1:1")
    field = %{"type" => ["integer", "null"]}
    many = fn n, type -> Map.new(1..n, &{Integer.to_string(&1), type}) end

    for {properties, keyword} <- [
          {%{"x" => %{"enum" => [%{"a" => 1}]}}, "enum"},
          {%{"x" => %{"const" => ["literal"]}}, "const"},
          {%{"x" => %{"allOf" => [%{"type" => "string"}, %{"type" => "integer"}]}}, "allOf"},
          {many.(25, %{"type" => "integer"}), "optional properties"},
          {many.(17, field), "union types"}
        ] do
      schema = %{"type" => "object", "properties" => properties}

      error =
        assert_raise ArgumentError, fn ->
          ExAgent.new(model: adapter, output: schema, output_mode: :native)
        end

      assert error.message =~ keyword
    end

    fields = Map.merge(many.(24, %{"type" => "integer"}), many.(16, field))

    assert %ExAgent{} =
             ExAgent.new(
               model: adapter,
               output: %{"type" => "object", "properties" => fields},
               output_mode: :native
             )
  end

  test "responses: native output round-trips through text.format and history" do
    url = serve(:openai_responses_v1, :buffered, [final(~s({"value":5})), final(~s({"value":6}))])
    model = model(:openai_responses_v1, url, model: "openai:gpt-4o-mini")
    agent = ExAgent.new(model: model, output: Answer, output_mode: :native)

    assert {:ok, %{output: %Answer{value: 5}} = first} = run(agent, :buffered)
    assert {:ok, history} = first.messages |> Message.to_json() |> Message.from_json()

    assert {:ok, %{output: %Answer{value: 6}}} =
             run(agent, :buffered, message_history: history)

    assert [{_, one}, {_, two}] = requests()

    for payload <- [one, two] do
      assert %{
               "type" => "json_schema",
               "name" => "final_result",
               "strict" => false,
               "schema" => schema
             } =
               payload["text"]["format"]

      assert schema["properties"]["value"]["type"] == "integer"
      refute Map.has_key?(payload, "tools")
    end

    assert Enum.any?(two["input"], &(&1["role"] == "assistant"))
  end

  for mode <- [:buffered, :stream] do
    @strict_mode mode

    test "responses #{@strict_mode}: strict function tools preserve parallel calls and logical validation" do
      invalid = %{call(~s({"arguments":{"note":"x"}}), "invalid") | name: "describe_note"}
      note = %{call(~s({"arguments":{"note":null}}), "note") | name: "describe_note"}
      count = %{call(~s({"arguments":{"count":3}}), "count") | name: "double_count"}

      url =
        serve(:openai_responses_v1, @strict_mode, [
          turn(calls: [invalid]),
          turn(calls: [count, note]),
          final()
        ])

      agent =
        ExAgent.new(
          model: model(:openai_responses_v1, url, model: "openai:gpt-4o-mini"),
          tools: StrictFunctionTools.pair(),
          strict_tools: true
        )

      assert {:ok, %{output: "done", messages: messages, request_count: 3}} =
               run(agent, @strict_mode, deps: self())

      refute_received {:strict_tool_called, :describe_note, "x"}
      assert_received {:strict_tool_called, :double_count, 3}
      assert_received {:strict_tool_called, :describe_note, nil}

      assert [%{"note" => "x"}, %{"note" => nil}] =
               for(
                 %Part.ToolCall{tool_name: "describe_note", args: args} <-
                   Message.parts(messages),
                 do: args
               )

      assert [_, _, _] = wires = requests()

      for {path, body} <- wires do
        assert path == "/v1/responses"
        if @strict_mode == :stream, do: assert(body["stream"] == true)
        assert [describe, double] = Enum.sort_by(body["tools"], & &1["name"])

        for entry <- [double, describe] do
          assert entry["strict"] == true
          assert Envelope.strict?(entry["parameters"])
        end

        assert describe["name"] == "describe_note"
        assert double["name"] == "double_count"

        assert %{"required" => ["note"], "properties" => %{"note" => note}} =
                 get_in(describe, ~w(parameters properties arguments))

        assert note == %{"anyOf" => [%{"type" => "string"}, %{"enum" => [nil]}]}
      end
    end

    test "responses #{@strict_mode}: native strict output preserves nullable branches on the wire" do
      url = serve(:openai_responses_v1, @strict_mode, [final(Jason.encode!(@nullable_output))])

      agent =
        ExAgent.new(
          model: model(:openai_responses_v1, url, model: "openai:gpt-4o-mini"),
          output: @nullable_schema,
          output_mode: :native,
          output_strict: true
        )

      assert {:ok, %{output: @nullable_output}} = run(agent, @strict_mode)

      assert {:ok, %{output: %{strict: true, wire_schema: wire}}} =
               ExAgent.preview_request(agent, "go")

      assert wire == projected_nullable_schema(["note", "value"])
      assert [{"/v1/responses", payload}] = requests()
      if @strict_mode == :stream, do: assert(payload["stream"] == true)

      assert payload["text"] == %{
               "format" => %{
                 "type" => "json_schema",
                 "name" => "final_result",
                 "strict" => true,
                 "schema" => wire
               }
             }
    end

    test "anthropic #{@strict_mode}: native strict output uses the constrained JSON format" do
      url = serve(:anthropic_messages_v1, @strict_mode, [final(Jason.encode!(@nullable_output))])

      agent =
        ExAgent.new(
          model: model(:anthropic_messages_v1, url, reasoning_mode: :disabled),
          output: @nullable_schema,
          output_mode: :native,
          output_strict: true
        )

      assert {:ok, %{output: @nullable_output}} = run(agent, @strict_mode)

      assert {:ok, %{output: %{strict: true, wire_schema: wire}}} =
               ExAgent.preview_request(agent, "go")

      assert wire == projected_nullable_schema(["value"])
      assert [{"/v1/messages", payload}] = requests()
      if @strict_mode == :stream, do: assert(payload["stream"] == true)

      assert payload["output_config"] == %{
               "format" => %{"type" => "json_schema", "schema" => wire}
             }
    end

    test "openai chat #{@strict_mode}: native strict response_format preserves the projected schema" do
      url = serve(:openai_chat_v1, @strict_mode, [final(Jason.encode!(@nullable_output))])

      agent =
        ExAgent.new(
          model: model(:openai_chat_v1, url),
          output: @nullable_schema,
          output_mode: :native,
          output_strict: true
        )

      assert {:ok, %{output: @nullable_output}} = run(agent, @strict_mode)

      assert {:ok, %{output: %{strict: true, wire_schema: wire}}} =
               ExAgent.preview_request(agent, "go")

      assert wire == projected_nullable_schema(["note", "value"])
      assert [{"/v1/chat/completions", payload}] = requests()
      if @strict_mode == :stream, do: assert(payload["stream"] == true)

      assert payload["response_format"] == %{
               "type" => "json_schema",
               "json_schema" => %{"name" => "final_result", "strict" => true, "schema" => wire}
             }
    end

    test "responses #{@strict_mode}: strict output tool branches keep R1.2 and function tool schemas" do
      result = call(Jason.encode!(%{"arguments" => @nullable_output}), "result")
      reply = turn(calls: [%{result | name: "render"}])
      url = serve(:openai_responses_v1, @strict_mode, [reply, reply])
      model = model(:openai_responses_v1, url, model: "openai:gpt-4o-mini")
      explicit = Output.tool(@nullable_schema, name: "report")

      function =
        Output.function("render", @nullable_schema, fn data, _ -> {:ok, %{"rendered" => data}} end)

      open = tool(@nullable_schema)
      closed = %{tool(@object) | name: "closed"}

      opts = [model: model, output: [explicit, function], tools: [open, closed]]
      default = ExAgent.new(opts)
      strict = ExAgent.new([output_strict: true] ++ opts)

      for agent <- [default, strict] do
        assert {:ok, %{output: %{"rendered" => @nullable_output}, output_name: "render"}} =
                 run(agent, @strict_mode)
      end

      assert {:ok, %{output: %{strict: true, wire_schema: schemas, tools: tools}}} =
               ExAgent.preview_request(strict, "go")

      assert Enum.all?(tools, &(&1.parameters_json_schema == @nullable_schema))
      assert [{"/v1/responses", before}, {"/v1/responses", after_strict}] = requests()

      if @strict_mode == :stream do
        assert before["stream"] == true
        assert after_strict["stream"] == true
      end

      before_tools = Map.new(before["tools"], &{&1["name"], &1})
      strict_tools = Map.new(after_strict["tools"], &{&1["name"], &1})

      for name <- ~w(effect closed), do: assert(before_tools[name] == strict_tools[name])
      assert strict_tools["effect"]["strict"] == false
      assert strict_tools["closed"]["strict"] == true

      for name <- ~w(report render) do
        assert before_tools[name]["strict"] == false
        assert before_tools[name]["parameters"]["properties"]["arguments"] == @nullable_schema
        assert strict_tools[name]["strict"] == true
        assert strict_tools[name]["parameters"] == schemas[name]
        assert schemas[name]["required"] == ["arguments"]
        assert schemas[name]["additionalProperties"] == false

        assert schemas[name]["properties"]["arguments"] ==
                 projected_nullable_schema(["note", "value"])
      end
    end
  end

  test "responses: default and explicit false preserve the previous function tool wire" do
    owner = self()

    url =
      serve(:openai_responses_v1, :buffered, [final(), final()],
        on_request: &send(owner, {:raw_wire, &1})
      )

    opts = [
      model: model(:openai_responses_v1, url, model: "openai:gpt-4o-mini"),
      tools: StrictFunctionTools.pair()
    ]

    for agent <- [ExAgent.new(opts), ExAgent.new([strict_tools: false] ++ opts)] do
      assert {:ok, %{output: "done"}} = run(agent, :buffered)
    end

    assert [{"/v1/responses", one}, {"/v1/responses", two}] = requests()
    assert_received {:raw_wire, raw}
    assert_received {:raw_wire, ^raw}

    golden = %{
      "double_count" =>
        {"Double an integer.",
         %{
           "type" => "object",
           "properties" => %{"count" => %{"type" => "integer"}},
           "required" => ["count"]
         }},
      "describe_note" =>
        {"Return the supplied note.",
         %{
           "type" => "object",
           "properties" => %{
             "note" => %{
               "anyOf" => [%{"type" => "string", "minLength" => 2}, %{"enum" => [nil]}]
             }
           },
           "required" => []
         }}
    }

    assert one["tools"] == two["tools"]
    assert length(one["tools"]) == map_size(golden)

    for wire <- one["tools"] do
      {description, schema} = Map.fetch!(golden, wire["name"])

      assert wire == %{
               "type" => "function",
               "name" => wire["name"],
               "description" => description,
               "parameters" => Envelope.wrap(schema),
               "strict" => false
             }
    end
  end

  test "responses: strict function tools leave the output tool policy independent" do
    result = %{call(Jason.encode!(%{"arguments" => @nullable_output})) | name: "final_result"}
    url = serve(:openai_responses_v1, :buffered, [turn(calls: [result])])

    agent =
      ExAgent.new(
        model: model(:openai_responses_v1, url, model: "openai:gpt-4o-mini"),
        tools: StrictFunctionTools.pair(),
        output: @nullable_schema,
        output_mode: :tool,
        strict_tools: true
      )

    assert {:ok, %{output: @nullable_output}} = run(agent, :buffered)
    assert [{"/v1/responses", body}] = requests()
    {outputs, functions} = Enum.split_with(body["tools"], &(&1["name"] == "final_result"))
    assert [%{"strict" => false, "parameters" => output_schema}] = outputs
    assert output_schema == Envelope.wrap(@nullable_schema)
    assert length(functions) == 2
    assert Enum.all?(functions, &(&1["strict"] == true))
  end

  test "responses: a late schema that cannot project is rejected before either transport" do
    url = serve(:openai_responses_v1, :buffered, [])
    model = model(:openai_responses_v1, url)
    params = %ModelRequestParameters{strict_tools: true, function_tools: [tool(%{})]}
    messages = [input("go")]
    reason = {:unsupported, {:strict_tools, "effect", "/"}}

    assert {:error, %RequestError{reason: ^reason}} = direct(model, messages, params)

    assert {:error, %RequestError{reason: ^reason}} =
             Adapter.request_stream(model, messages, %ModelSettings{}, params)

    assert requests() == []
  end

  test "local chat providers leave both strict policies disabled before loopback IO" do
    url = serve(:openai_chat_v1, :buffered, [])

    for provider <- [:ollama, :lmstudio, :vllm] do
      opts = [model: "#{provider}:fixture-local", base_url: url]
      model = Adapter.new(if provider == :ollama, do: opts, else: [api_key: "synthetic"] ++ opts)

      assert %{
               supports_json_schema_output: false,
               strict_output_modes: [],
               strict_tools: false
             } = Model.profile(model)

      assert_raise ArgumentError, ~r/:output_strict/, fn ->
        ExAgent.new(model: model, output: @object, output_mode: :native, output_strict: true)
      end

      assert_raise ArgumentError, ~r/:strict_tools/, fn ->
        ExAgent.new(model: model, tools: [tool()], strict_tools: true)
      end
    end

    assert requests() == []
  end

  test "responses: a provider refusal is a typed error under strict output" do
    message = %{
      "id" => "refusal_item",
      "type" => "message",
      "role" => "assistant",
      "status" => "completed",
      "content" => [%{"type" => "refusal", "refusal" => "synthetic refusal"}]
    }

    body = %{responses(turn([])) | "output" => [message]}
    reply = {200, [{"content-type", "application/json"}], Jason.encode!(body)}
    url = serve(:openai_responses_v1, :buffered, [reply, reply])
    model = model(:openai_responses_v1, url, model: "openai:gpt-4o-mini")

    for mode <- [:native, :tool] do
      agent =
        ExAgent.new(
          model: model,
          output: @nullable_schema,
          output_mode: mode,
          output_strict: true
        )

      assert {:error,
              %ExAgent.RunError{
                reason:
                  {:model_request_failed,
                   %RequestError{
                     reason: {:unsupported, :refused_output},
                     partial_response: %{usage: %{input_tokens: 11, output_tokens: 7}}
                   }},
                partial: %{request_count: 1, output: nil}
              }} = run(agent, :buffered)
    end

    assert [{"/v1/responses", _}, {"/v1/responses", _}] = requests()
  end

  test "responses: the default native output retains the 3.0 reasoning-prefix format digest" do
    raw = Jason.encode!(@nullable_output)
    reply = signed_turn(:openai_responses_v1, @encrypted, text: raw)
    url = serve(:openai_responses_v1, :buffered, [reply, reply])
    model = prefix_model(:openai_responses_v1, url)
    opts = [model: model, output: @nullable_schema, output_mode: :native]

    format = %{
      type: "json_schema",
      json_schema: %{name: "final_result", strict: false, schema: @nullable_schema}
    }

    digest =
      :sha256
      |> :crypto.hash(:erlang.term_to_binary(format, [:deterministic]))
      |> Base.encode16(case: :lower)

    for agent <- [ExAgent.new(opts), ExAgent.new([output_strict: false] ++ opts)] do
      assert {:ok, %{messages: [_, response]}} = run(agent, :buffered)

      assert get_in(response.continuation, ~w(message_metadata exagent_reasoning_prefix format)) ==
               digest
    end

    assert [{_, payload}, {_, repeated}] = requests()
    assert repeated == payload
    assert payload["text"]["format"]["strict"] == false
    assert payload["text"]["format"]["schema"] == @nullable_schema
  end

  defp projected_nullable_schema(required) do
    @nullable_schema
    |> put_in(["properties", "note", "anyOf"], [%{"type" => "string"}, %{"type" => "null"}])
    |> Map.put("required", required)
    |> Map.put("additionalProperties", false)
  end

  test "anthropic: native output sends output_config.format and replays its history" do
    for mode <- [:buffered, :stream, :fragmented], reasoning <- [:disabled, :enabled] do
      thinking = if reasoning == :enabled, do: [{"Plan.", "sig-#{mode}"}], else: []

      url =
        serve(:anthropic_messages_v1, mode, [
          turn(thinking: thinking, text: ~s({"value":5,"label":"five"})),
          turn(thinking: thinking, text: ~s({"value":6,"label":"six"}))
        ])

      model = model(:anthropic_messages_v1, url, reasoning_mode: reasoning)
      agent = ExAgent.new(model: model, output: Bounded, output_mode: :native)

      assert {:ok, %{output: %Bounded{value: 5, label: "five"}} = first} = run(agent, mode)
      assert {:ok, history} = first.messages |> Message.to_json() |> Message.from_json()

      assert {:ok, %{output: %Bounded{value: 6}}} = run(agent, mode, message_history: history)
      assert [{_, one}, {_, two}] = requests()

      for payload <- [one, two] do
        assert %{"format" => %{"type" => "json_schema", "schema" => schema}} =
                 payload["output_config"]

        refute Map.has_key?(payload, "tools") or Map.has_key?(payload, "output_format")

        # Bounds leave the wire schema; objects close their properties.
        assert schema["additionalProperties"] == false
        assert schema["properties"]["value"] == %{"type" => "integer"}

        assert %{"anyOf" => [%{"type" => "string"}, %{"type" => "null"}]} =
                 schema["properties"]["label"]
      end

      # The second request replays the first answer, with its signed thinking.
      assert [_, %{"role" => "assistant", "content" => content} | _] = two["messages"]

      if reasoning == :enabled,
        do: assert(Enum.any?(content, &(&1["type"] == "thinking" and &1["signature"] =~ "sig-")))
    end
  end

  test "anthropic: prompted output is a text request with the schema in the system prompt" do
    for mode <- @modes do
      url =
        serve(:anthropic_messages_v1, mode, [final("```json\n" <> ~s({"value":5}) <> "\n```")])

      model = model(:anthropic_messages_v1, url)
      agent = ExAgent.new(model: model, output: Answer, output_mode: :prompted)

      assert {:ok, %{output: %Answer{value: 5}}} = run(agent, mode)
      assert [{_, payload}] = requests()
      refute Map.has_key?(payload, "tools") or Map.has_key?(payload, "output_config")
      assert inspect(payload["system"]) =~ "matches this JSON Schema"
    end
  end

  test "anthropic: the reasoning effort and the native format share output_config" do
    url = serve(:anthropic_messages_v1, :buffered, [final(~s({"value":5}))])

    model =
      model(:anthropic_messages_v1, url,
        model: "anthropic:claude-opus-5-5",
        reasoning_mode: :enabled,
        reasoning_effort: "high"
      )

    agent = ExAgent.new(model: model, output: Bounded, output_mode: :native)
    assert {:ok, %{output: %Bounded{value: 5}}} = run(agent, :buffered)
    assert [{_, payload}] = requests()

    assert %{"effort" => "high", "format" => %{"type" => "json_schema"}} =
             payload["output_config"]
  end

  test "anthropic: native output keeps the full schema local and asks for a correction" do
    url =
      serve(:anthropic_messages_v1, :buffered, [
        final(~s({"value":500,"label":"big"})),
        final(~s({"value":50,"label":"fine"}))
      ])

    agent =
      ExAgent.new(
        model: model(:anthropic_messages_v1, url),
        output: Bounded,
        output_mode: :native
      )

    assert {:ok, %{output: %Bounded{value: 50}, messages: messages}} = run(agent, :buffered)

    assert [%Part.Retry{content: retry}] =
             for(%Message.Request{parts: p} <- messages, %Part.Retry{} = r <- p, do: r)

    assert retry =~ "100"
  end

  for mode <- [:buffered, :fragmented] do
    @file_mode mode

    test "Anthropic #{@file_mode} sends stock Files API IDs from v1 history" do
      url = serve(:anthropic_messages_v1, @file_mode, [final("read"), final("read again")])
      anthropic = model(:anthropic_messages_v1, url)

      refs =
        for mime <- ~w(application/pdf text/plain image/png) do
          Part.User.file_reference(:anthropic, "file_fixture", mime, 71)
        end

      advertised = Model.profile(anthropic).file_references
      assert Enum.all?(refs, &({"anthropic", &1["media_type"]} in advertised))

      messages = [Message.new_request([%Part.User{content: refs}])]
      assert {:ok, ^messages} = messages |> Message.to_json() |> Message.from_json()

      agent = ExAgent.new(model: anthropic)
      options = [stream_text: @file_mode != :buffered]
      assert {:ok, first} = ExAgent.run(agent, refs, options)

      assert {:ok, %{output: "read again"}} =
               ExAgent.run(agent, "Read again", [message_history: first.messages] ++ options)

      assert_receive {:wire, _, %{"messages" => [%{"content" => compact} | _]}}
      assert_receive {:wire, _, %{"messages" => [%{"content" => replayed} | _]}}
      assert compact == replayed

      expected =
        for type <- ~w(document document image) do
          %{"type" => type, "source" => %{"type" => "file", "file_id" => "file_fixture"}}
        end

      assert compact == expected

      for _ <- 1..2 do
        assert_receive {:mcp_request, _, _, %{headers: %{"anthropic-beta" => features}}}
        assert features =~ "files-api-2025-04-14"
      end
    end
  end

  test "Anthropic checks the reference provider, profile, MIME and catalogue before IO" do
    url = serve(:anthropic_messages_v1, :buffered, [])
    anthropic = model(:anthropic_messages_v1, url)
    pdf = Part.User.file_reference(:anthropic, "file_fixture", "application/pdf", 71)
    {:ok, resolved} = ReqLLM.model(anthropic.model)
    text_only = put_in(resolved.modalities[:input], [:text])

    for {adapter, ref, reason} <- [
          {anthropic, %{pdf | "provider" => "google"}, :file_reference_provider_mismatch},
          {anthropic, %{pdf | "media_type" => "video/mp4"}, {:unsupported, :file_reference}},
          {%{anthropic | model: text_only}, pdf, {:unsupported, :file_reference}},
          {%{anthropic | profile: :text_v1}, pdf, {:unsupported, :file_reference}}
        ] do
      assert {:error, %{reason: {:model_request_failed, %RequestError{reason: ^reason}}}} =
               ExAgent.run(ExAgent.new(model: adapter), [ref])
    end

    refute_received {:wire, _, _}
  end

  test "a data URL image is sent inline: Anthropic base64 source, Responses data URL" do
    png = <<137, 80, 78, 71, 13, 10, 26, 10>>
    data_url = "data:image/png;base64," <> Base.encode64(png)

    prompt = [
      %{type: :text, text: "Describe"},
      %{type: :image_url, url: data_url},
      %{type: :image_url, url: "https://example.com/a.png"}
    ]

    url = serve(:anthropic_messages_v1, :buffered, [final()])

    assert {:ok, _} =
             ExAgent.run(ExAgent.new(model: model(:anthropic_messages_v1, url)), prompt)

    assert [{_, anthropic}] = requests()
    assert [%{"content" => [_text, inline, remote]}] = anthropic["messages"]

    assert inline == %{
             "type" => "image",
             "source" => %{
               "type" => "base64",
               "media_type" => "image/png",
               "data" => Base.encode64(png)
             }
           }

    assert remote["source"] == %{"type" => "url", "url" => "https://example.com/a.png"}

    url = serve(:openai_responses_v1, :buffered, [final()])
    assert {:ok, _} = ExAgent.run(ExAgent.new(model: model(:openai_responses_v1, url)), prompt)
    assert [{_, responses}] = requests()
    assert [%{"content" => [_text, inline, _remote]}] = responses["input"]
    assert inline["type"] == "input_image" and inline["image_url"] == data_url

    # Only base64 image data URLs are inline images; anything else rejects before IO.
    for bad <- ["data:image/png,raw", "data:text/plain;base64,QQ==", "data:image/png;base64,***"] do
      agent = ExAgent.new(model: model(:anthropic_messages_v1, url))
      prompt = [%{type: :text, text: "Describe"}, %{type: :image_url, url: bad}]

      assert {:error, %ExAgent.RunError{reason: {:model_request_failed, error}}} =
               ExAgent.run(agent, prompt)

      assert error.reason == :invalid_image_url
    end

    assert requests() == []
  end

  test "responses: a PDF part is sent as a stock input_file; other OpenAI profiles reject it" do
    pdf = %{
      type: :file,
      data: Base.encode64("%PDF-1.4 fixture"),
      media_type: "application/pdf",
      filename: "report.pdf"
    }

    prompt = [%{type: :text, text: "Summarize"}, pdf]
    url = serve(:openai_responses_v1, :buffered, [final()])
    model = model(:openai_responses_v1, url)

    assert {:ok, %{output: "done"}} = ExAgent.run(ExAgent.new(model: model), prompt)
    assert [{_, payload}] = requests()
    assert [%{"role" => "user", "content" => content}] = payload["input"]

    assert [
             %{"type" => "input_text", "text" => "Summarize"},
             %{"type" => "input_file", "filename" => "report.pdf", "file_data" => data}
           ] = content

    assert data == "data:application/pdf;base64," <> Base.encode64("%PDF-1.4 fixture")

    # The same catalogue model on the text profile has no qualified document wire.
    text = model(:openai_responses_v1, url, profile: :text_v1)

    assert {:error, %ExAgent.RunError{reason: {:model_request_failed, error}}} =
             ExAgent.run(ExAgent.new(model: text), prompt)

    assert error.reason == {:unsupported, :modality}
    assert requests() == []
  end

  test "responses: prompted unions allow text output instead of sending tool_choice required" do
    first = %{
      type: "object",
      properties: %{code: %{type: "string"}},
      required: ["code"],
      additionalProperties: false
    }

    second = %{
      type: "object",
      properties: %{question: %{type: "string"}},
      required: ["question"],
      additionalProperties: false
    }

    union = [Output.tool(first, name: "answer"), Output.tool(second, name: "clarify")]
    tool = Tool.new(name: "lookup", takes_ctx: false, call: fn _ -> {:ok, "found"} end)
    reply = turn(text: ~s({"answer":{"code":"ok"}}))
    url = serve(:openai_responses_v1, :buffered, [reply, reply])
    model = model(:openai_responses_v1, url, model: "openai:gpt-4o-mini")

    for tools <- [[], [tool]] do
      agent =
        ExAgent.new(
          model: model,
          output: union,
          output_mode: :prompted,
          tools: tools
        )

      assert {:ok, %{output: %{"code" => "ok"}, output_name: "answer"}} =
               ExAgent.run(agent, "go")
    end

    assert [{"/v1/responses", no_tools}, {"/v1/responses", with_tools}] = requests()
    assert no_tools["tool_choice"] != "required"
    assert with_tools["tool_choice"] == "auto"
  end

  defp prompt, do: Message.new_request([%Part.User{content: "go"}])
end
