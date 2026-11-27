defmodule ExAgent.ToolSearchTest do
  use ExUnit.Case, async: true

  alias ExAgent.{Chat, Continuation, Message, Permissions, Store}
  alias ExAgent.Message.{Part, Request}
  alias ExAgent.Models.Test
  alias ExAgent.Tool
  alias ExAgent.Tool.Search

  defmodule ProjectSearchResult do
    use ExAgent.Capability
    defstruct [:content]

    def after_tool_call(hook, part, %{tool_name: "search_tools"}, _),
      do: {:ok, %{part | content: hook.content}}

    def after_tool_call(_, part, _, _), do: {:ok, part}
  end

  defmodule FilterTools do
    use ExAgent.Capability
    defstruct [:hidden]

    def before_model_request(filter, request, _context),
      do: {:ok, %{request | tools: Enum.reject(request.tools, &(&1.name == filter.hidden))}}
  end

  defp tool(name, description) do
    owner = self()

    Tool.new(
      name: name,
      description: description,
      parameters_json_schema: %{type: "object"},
      call: fn _ctx, _args ->
        send(owner, {:called, name})
        "#{name} ok"
      end
    )
  end

  defp catalogue do
    [
      tool("read_file", "Read a text file from the workspace."),
      tool("write_file", "Write text to a file in the workspace."),
      tool("list_issues", "List open issues in the tracker."),
      tool("create_invoice", "Create a customer invoice."),
      tool("sendEmail", "Send an email message to a contact.")
    ]
  end

  defp call(name, id, args \\ %{}),
    do: %Part.ToolCall{tool_name: name, tool_call_id: id, args: args}

  # Each model call reports the tool names it was offered.
  defp spy(script) do
    owner = self()

    %Test{
      script:
        Enum.map(script, fn item ->
          fn _messages, params ->
            send(owner, {:offered, Enum.map(params.function_tools, & &1.name)})
            item
          end
        end)
    }
  end

  defp offered(acc \\ []) do
    receive do
      {:offered, names} -> offered([names | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  test "bridge validation and refusals leave the model free to correct its call" do
    write = %{tool("save_note", "Save a note.") | parameters_json_schema: note_schema()}
    regular = tool("list_notes", "List notes.")
    search = Search.new(mode: :bridge, deferred: [write])

    steps = [
      bridge("missing-1", "missing", %{}),
      bridge("missing-2", "missing", %{}),
      bridge("outside", regular.name, %{}),
      call(write.name, "direct", %{"note" => "allowed"}),
      bridge("invalid", write.name, %{"note" => 7}),
      bridge("denied", write.name, %{"note" => "blocked"}),
      bridge("allowed", write.name, %{"note" => "allowed"})
    ]

    model = spy(Enum.map(steps, &{:tool_calls, [&1]}) ++ ["done"])

    policy =
      Permissions.new!(
        rules: [{"call_tool", :ask}, {write.name, :deny, args: %{"note" => "blocked"}}]
      )

    agent = ExAgent.new(model: model, tools: [regular], capabilities: [search])

    assert {:ok, %{output: "done", messages: messages}} =
             ExAgent.run(agent, "write", permissions: policy)

    assert offered() == List.duplicate(~w(list_notes search_tools describe_tool call_tool), 8)
    assert_receive {:called, "save_note"}
    refute_received {:called, _}

    assert [
             {"missing-1", "call_tool", :denied},
             {"missing-2", "call_tool", :denied},
             {"outside", "call_tool", :denied},
             {"direct", "save_note", :denied},
             {"invalid", "save_note", :validation_error},
             {"denied", "save_note", :denied},
             {"allowed", "save_note", :succeeded}
           ] =
             for(
               %Part.ToolReturn{} = part <- Message.parts(messages),
               do: {part.tool_call_id, part.tool_name, part.status}
             )
  end

  test "a capability after search can remove a deferred tool in both modes" do
    hidden = tool("save_note", "Save a note.")
    visible = tool("read_note", "Read a note.")

    for mode <- [:load, :bridge] do
      search = Search.new(mode: mode, deferred: [hidden, visible])
      invoke = if mode == :load, do: &call(&1, &2, %{}), else: &bridge(&2, &1, %{})

      model =
        spy([
          {:tool_calls, [call("search_tools", "find", %{"query" => "save_note read_note"})]},
          {:tool_calls, [invoke.(hidden.name, "hidden"), invoke.(visible.name, "visible")]},
          "done"
        ])

      agent =
        ExAgent.new(model: model, capabilities: [search, %FilterTools{hidden: hidden.name}])

      assert {:ok, %{output: "done", messages: messages}} = ExAgent.run(agent, "use tools")

      assert %{"hidden" => :validation_error, "visible" => :succeeded} ==
               Map.new(
                 for %Part.ToolReturn{tool_call_id: id, status: status} <- Message.parts(messages),
                     id in ["hidden", "visible"],
                     do: {id, status}
               )

      assert_receive {:called, "read_note"}
      refute_received {:called, "save_note"}

      case mode do
        :load ->
          assert offered() == [
                   ~w(search_tools),
                   ~w(search_tools read_note),
                   ~w(search_tools read_note)
                 ]

        :bridge ->
          assert offered() == List.duplicate(~w(search_tools describe_tool call_tool), 3)
      end
    end
  end

  test "bridge resumes a deferred write under the real descriptor without invoking it again" do
    owner = self()

    write =
      Tool.new(
        name: "save_note",
        parameters_json_schema: note_schema(),
        requires_deferral: true,
        call: fn ctx, args ->
          send(owner, {:dispatched, ctx.tool_name, ctx.tool_call_id, args})
          {:defer, %{"ticket" => "note-1"}}
        end
      )

    args = %{"note" => "sample"}
    bridges = ~w(search_tools describe_tool call_tool)
    model = %Test{script: [{:tool_calls, [bridge("save", write.name, args)]}, "done"]}

    agent =
      ExAgent.new(model: model, capabilities: [Search.new(mode: :bridge, deferred: [write])])

    assert {:error, %{reason: {:tool_requires_deferral, "save_note"}}} =
             ExAgent.run(agent, "save")

    refute_received {:dispatched, _, _, _}

    policy = Permissions.new!(rules: [{"save_note", :deny}])

    assert {:ok, %{output: "done", messages: denied}} =
             ExAgent.run(agent, "save", permissions: policy)

    assert [%Part.ToolReturn{tool_name: "save_note", status: :denied}] =
             for(%Part.ToolReturn{} = part <- Message.parts(denied), do: part)

    refute_received {:dispatched, _, _, _}

    start_supervised!({Store.ETS, name: __MODULE__})
    store = Store.scoped({Store.ETS, __MODULE__}, "search-bridge")
    ref = %{"id" => "search-bridge", "version" => "1"}

    opts = [
      continuation: %{
        store: store,
        id: "deferred",
        durability: :ephemeral,
        expires_at: nil,
        lease_ms: 60_000,
        definition: ref,
        policy: ref,
        model_ref: ref,
        model_codec: %{
          dump: fn model -> {:ok, %{"index" => model.index}} end,
          load: fn model, %{"index" => index} -> {:ok, %{model | index: index}} end
        }
      }
    ]

    model =
      spy([
        {:tool_calls, [bridge("not-found", "missing", %{})]},
        {:tool_calls, [bridge("save", write.name, args)]}
      ])

    # The resumed model sees the bridge call and result paired by the same ID.
    script =
      model.script ++
        [
          fn messages, params ->
            send(owner, {:resumed, messages, Enum.map(params.function_tools, & &1.name)})
            "done"
          end
        ]

    agent = %{agent | model: %{model | script: script}}
    assert {:ok, %{status: :paused}} = ExAgent.run(agent, "save", opts)
    assert offered() == [bridges, bridges]
    assert_received {:dispatched, "save_note", "save", ^args}

    assert {:ok, [%{tool_name: "save_note", args: ^args, kind: :external} = pending]} =
             Continuation.pending(store, "deferred")

    chat = Chat.put_controls(Chat.new(store.namespace, "deferred"), [], [pending], nil)
    assert [%{tool: "save_note", kind: :external}] = chat.deferrals

    assert {:ok, %{continuation: ready}} =
             Continuation.supply_result(store, pending, {:succeeded, "saved"},
               tool: write,
               actor: "operator",
               authorize: fn actor, :supply_result, _ -> {:ok, actor} end
             )

    assert {:ok, %{output: "done", messages: history}} = ExAgent.resume(agent, ready, opts)
    refute_received {:dispatched, _, _, _}
    assert_received {:resumed, messages, ^bridges}

    assert [
             %Part.ToolCall{
               tool_name: "call_tool",
               args: %{"name" => "save_note", "arguments" => ^args}
             },
             %Part.ToolReturn{tool_name: "call_tool", status: :succeeded, content: "saved"}
           ] = Enum.filter(Message.parts(messages), &(Map.get(&1, :tool_call_id) == "save"))

    assert [
             %Part.ToolCall{tool_name: "save_note", args: ^args},
             %Part.ToolReturn{tool_name: "save_note", status: :succeeded, content: "saved"}
           ] = Enum.filter(Message.parts(history), &(Map.get(&1, :tool_call_id) == "save"))
  end

  defp bridge(id, name, args), do: call("call_tool", id, %{"name" => name, "arguments" => args})

  defp note_schema do
    %{
      "type" => "object",
      "properties" => %{"note" => %{"type" => "string"}},
      "required" => ["note"],
      "additionalProperties" => false
    }
  end

  test "deferred tools are offered only after a search finds them" do
    search = Search.new(deferred: catalogue(), max_results: 2)
    lookup = tool("lookup_order", "Look up an order.")

    script = [
      {:tool_calls, [call("search_tools", "s1", %{"query" => "write files"})]},
      {:tool_calls, [call("write_file", "w1")]},
      {:tool_calls, [call("search_tools", "s2", %{"query" => "send email"})]},
      "done"
    ]

    agent =
      ExAgent.new(
        model: spy(script),
        tools: [lookup | Search.tools(search)],
        capabilities: [search]
      )

    assert {:ok, %{output: "done", messages: messages}} = ExAgent.run(agent, "save notes")
    assert_receive {:called, "write_file"}

    assert [
             ["lookup_order", "search_tools"],
             ["lookup_order", "search_tools", "write_file", "read_file"],
             ["lookup_order", "search_tools", "write_file", "read_file"],
             ["lookup_order", "search_tools", "write_file", "read_file", "sendEmail"]
           ] = offered()

    [first | _] =
      for %Request{parts: parts} <- messages,
          %Part.ToolReturn{tool_name: "search_tools"} = p <- parts,
          do: p

    assert [%{"name" => "write_file"}, %{"name" => "read_file"}] = first.content["tools"]

    # Loaded tools come from the history, so a later run keeps them.
    again =
      ExAgent.new(
        model: spy(["ok"]),
        tools: [lookup | Search.tools(search)],
        capabilities: [search]
      )

    assert {:ok, _} = ExAgent.run(again, "more", message_history: messages)
    assert [["lookup_order", "search_tools", "write_file", "read_file", "sendEmail"]] = offered()
  end

  test "a projected search result offers the same names before and after JSON restore" do
    search = Search.new(deferred: catalogue())
    find = call("search_tools", "s", %{"query" => "read_file write_file"})

    for {content, names} <- [
          {%{tools: [%{"name" => "write_file"}]}, ["write_file"]},
          {%{"tools" => [%{name: :write_file}, %{name: true}]}, ["write_file"]},
          {%{tools: []}, []}
        ] do
      agent =
        ExAgent.new(
          model: spy([{:tool_calls, [find]}, "done"]),
          tools: Search.tools(search),
          capabilities: [search, %ProjectSearchResult{content: content}]
        )

      assert {:ok, %{messages: messages}} = ExAgent.run(agent, "find files")
      expected = ["search_tools" | names]
      assert offered() == [["search_tools"], expected]

      assert {:ok, history} = ExAgent.Message.from_json(ExAgent.Message.to_json(messages))

      assert {:ok, _} =
               ExAgent.run(%{agent | model: spy(["ok"])}, "again", message_history: history)

      assert offered() == [expected]
    end
  end

  test "an output limit can preserve discovery while shortening a subsequently added tool" do
    parent = self()

    limit =
      ExAgent.Tool.OutputLimit.new(
        max_bytes: 256,
        tools: {:except, ["discover"]},
        on_truncate: fn info ->
          send(parent, {:shortened, info.tool_name})
          nil
        end
      )

    big = String.duplicate("receipt ", 120)
    later = %{tool("later_added", big) | call: fn _, _ -> big end}
    search = Search.new(name: "discover", deferred: [later])

    script = [
      {:tool_calls, [call("discover", "s", %{"query" => "later_added"})]},
      {:tool_calls, [call("later_added", "use")]},
      "done"
    ]

    agent =
      ExAgent.new(model: spy(script), tools: Search.tools(search), capabilities: [search, limit])

    assert {:ok, %{output: "done", messages: messages}} = ExAgent.run(agent, "find a receipt")

    assert [%{"tools" => [%{"name" => "later_added", "description" => ^big}]}, shortened] =
             for(
               %Request{parts: parts} <- messages,
               %Part.ToolReturn{content: value} <- parts,
               do: value
             )

    assert byte_size(shortened) <= 256 and shortened =~ "bytes omitted"
    assert_received {:shortened, "later_added"}
    refute_received {:shortened, "discover"}
  end

  test "atom-keyed searches load and restore tools from shortened results" do
    long = String.duplicate("Create a customer invoice with lines, taxes and due date. ", 8)
    invoices = tool("create_invoice", long)
    others = Enum.reject(catalogue(), &(&1.name == "create_invoice"))
    search = Search.new(deferred: [invoices | others], max_results: 2)
    limit = ExAgent.Tool.OutputLimit.new(max_bytes: 256)

    script = [
      {:tool_calls, [call("search_tools", "s1", %{query: "invoice for a customer"})]},
      {:tool_calls, [call("create_invoice", "c1")]},
      "done"
    ]

    agent =
      ExAgent.new(model: spy(script), tools: Search.tools(search), capabilities: [search, limit])

    assert {:ok, %{output: "done", messages: messages}} = ExAgent.run(agent, "bill them")

    assert [%Part.ToolReturn{content: shortened} | _] =
             for(%Request{parts: p} <- messages, %Part.ToolReturn{} = r <- p, do: r)

    assert is_binary(shortened)
    assert_receive {:called, "create_invoice"}
    assert [["search_tools"], ["search_tools", "create_invoice"], _] = offered()

    assert {:ok, _} =
             ExAgent.run(%{agent | model: spy(["ok"])}, "continue", message_history: messages)

    assert offered() == [~w(search_tools create_invoice)]

    collision = %{"query" => "read_file", query: "create_invoice"}
    assert {:error, _} = Tool.validate_args(search.tool, collision)
    assert {:error, _} = search.tool.call.(collision)
  end

  test "shortened results follow their own turn across repeated IDs, parallel calls and restore" do
    long = String.duplicate("long description ", 60)

    search =
      Search.new(deferred: [tool("alpha", long), tool("beta", long), tool("gamma", "short")])

    search_call = fn id, query -> call("search_tools", id, %{"query" => query}) end

    script = [
      {:tool_calls, [search_call.("shared", "alpha")]},
      {:tool_calls, [search_call.("shared", "beta")]},
      {:tool_calls, [search_call.("a", "alpha"), search_call.("b", "beta")]},
      {:tool_calls, [search_call.("shared", "gamma")]},
      "done"
    ]

    agent =
      ExAgent.new(
        model: spy(script),
        tools: Search.tools(search),
        capabilities: [search, ExAgent.Tool.OutputLimit.new(max_bytes: 256)]
      )

    assert {:ok, %{messages: messages}} = ExAgent.run(agent, "discover")
    all = ~w(search_tools alpha beta gamma)
    both = ~w(search_tools alpha beta)
    assert offered() == [~w(search_tools), ~w(search_tools alpha), both, both, all]

    returns =
      for %Request{parts: parts} <- messages,
          %Part.ToolReturn{content: content} <- parts,
          do: content

    assert [alpha, beta, parallel_a, parallel_b, %{"tools" => [%{"name" => "gamma"}]}] = returns
    assert Enum.all?([alpha, beta, parallel_a, parallel_b], &is_binary/1)

    assert {:ok, history} = ExAgent.Message.from_json(ExAgent.Message.to_json(messages))

    assert {:ok, _} =
             ExAgent.run(%{agent | model: spy(["ok"])}, "continue", message_history: history)

    assert offered() == [all]
  end

  test "a shortened return cannot borrow a future query, and failed searches do not load tools" do
    search = Search.new(deferred: catalogue())

    result = %Part.ToolReturn{
      tool_name: "search_tools",
      tool_call_id: "shared",
      status: :succeeded,
      content: "shortened"
    }

    messages = [
      ExAgent.Message.new_request([result]),
      ExAgent.Message.new_response([call("search_tools", "shared", %{"query" => "read_file"})]),
      ExAgent.Message.new_request([%{result | status: :failed}])
    ]

    tools = Search.tools(search)
    req = %{tools: tools, inventory: tools, history: messages}
    assert {:ok, %{tools: [tool]}} = Search.before_model_request(search, req, nil)
    assert tool == search.tool
  end

  test "restored shortened results consume one pending search and respect user boundaries" do
    search = Search.new(deferred: catalogue())

    batch =
      ExAgent.Message.new_response([
        call("search_tools", "a", %{"query" => "read_file"}),
        call("search_tools", "b", %{"query" => "write_file"})
      ])

    short = %Part.ToolReturn{tool_name: "search_tools", tool_call_id: "a", content: "preview"}
    retry = %Part.Retry{tool_name: "search_tools", tool_call_id: "a", content: "try again"}
    user = %Part.User{content: "next task"}

    explicit = %{
      short
      | tool_call_id: "unpaired",
        content: %{"tools" => [%{"name" => "list_issues"}]}
    }

    for {parts, inferred} <- [
          {[%{short | status: :failed}], ["write_file"]},
          {[retry], ["write_file"]},
          {[%{short | content: %{"tools" => []}}], ["write_file"]},
          {[user, short], []},
          {[short, user], ["read_file"]}
        ] do
      history = [
        batch,
        ExAgent.Message.new_request(parts),
        ExAgent.Message.new_request([short, %{short | tool_call_id: "b"}, explicit])
      ]

      assert {:ok, restored} = ExAgent.Message.from_json(ExAgent.Message.to_json(history))

      agent =
        ExAgent.new(model: spy(["done"]), tools: Search.tools(search), capabilities: [search])

      assert {:ok, %{request_count: 1}} =
               ExAgent.run(agent, "continue", message_history: restored)

      assert offered() == [["search_tools" | inferred] ++ ["list_issues"]]
    end
  end

  test "loaded names retain their order and prefer the first currently offered definition" do
    [read, write, issues, invoice, _] = deferred = catalogue()
    search = Search.new(deferred: deferred)
    lookup = tool("lookup", "")
    selected = %{read | description: "Selected by an earlier capability"}

    result = %Part.ToolReturn{
      tool_name: search.tool.name,
      tool_call_id: "s",
      status: :succeeded,
      content: %{"tools" => Enum.map([write, issues, read, invoice], &%{"name" => &1.name})}
    }

    req = %{
      tools: [invoice, search.tool, selected, lookup, read],
      inventory: [read, write, invoice, lookup, search.tool],
      history: [ExAgent.Message.new_request([result])]
    }

    assert {:ok, %{tools: tools}} = Search.before_model_request(search, req, nil)
    assert tools == [search.tool, lookup, write, selected, invoice]
  end

  test "an unloaded deferred tool cannot be called" do
    search = Search.new(deferred: catalogue())
    script = [{:tool_calls, [call("create_invoice", "c1")]}, "gave up"]

    agent =
      ExAgent.new(
        model: %Test{script: script},
        tools: Search.tools(search),
        capabilities: [search]
      )

    _ = ExAgent.run(agent, "bill them")
    refute_receive {:called, "create_invoice"}
  end

  test "ranking uses names, descriptions, exact names and plural folding" do
    search = Search.new(deferred: catalogue(), max_results: 3)
    run = fn query -> search.tool.call.(%{"query" => query}) end

    assert %{"tools" => [%{"name" => "list_issues"} | _]} = run.("issue")
    assert %{"tools" => [%{"name" => "create_invoice"}]} = run.("invoices for a customer")
    assert %{"tools" => [%{"name" => "sendEmail"}]} = run.("email")
    assert %{"tools" => [%{"name" => "read_file"}]} = run.("read_file")

    assert %{"tools" => [%{"name" => "read_file"}, %{"name" => "sendEmail"}]} =
             run.("sendEmail, read_file")

    assert %{"tools" => [], "message" => message} = run.("weather forecast")
    assert message =~ "read_file, write_file, list_issues, create_invoice, sendEmail"
  end

  test "commas and whitespace select exact tool names ahead of keyword matches" do
    catalogue = Enum.map(["read_write_file", "read_file", "write_file"], &tool(&1, ""))
    [lookup | _] = Search.tools(Search.new(deferred: catalogue, max_results: 2))

    for separator <- [" ", ",", "\t", "\n", ",\r\n", "\u00A0"] do
      result = lookup.call.(%{"query" => "read_file" <> separator <> "write_file"})
      assert Enum.map(result["tools"], & &1["name"]) == ["read_file", "write_file"]
    end

    result = lookup.call.(%{"query" => "missing,write_file,read_file,read_file,read_write_file"})
    assert Enum.map(result["tools"], & &1["name"]) == ["read_write_file", "read_file"]
  end

  test "a miss labels the first 200 suggestions only when more tools exist" do
    prefix = Enum.map(1..200, &tool("tool_#{&1}", "Read an entry"))
    names = Enum.map_join(prefix, ", ", & &1.name)
    large = prefix ++ [tool("x", "Read another entry")]

    for {catalogue, label} <- [
          {prefix, "Available tool names"},
          {large, "First 200 available tool names"}
        ] do
      [lookup | _] = Search.tools(Search.new(deferred: catalogue, max_results: 1))
      hint = "No tools matched. Try other keywords. #{label}: " <> names

      for query <- ["", "*", "unmatched"] do
        assert lookup.call.(%{"query" => query}) == %{"tools" => [], "message" => hint}
      end
    end

    [lookup | _] = Search.tools(Search.new(deferred: large, max_results: 1))
    assert %{"tools" => [%{"name" => "x"}]} = lookup.call.(%{"query" => "x"})
  end

  test "keywords separate acronym prefixes from words in operation names" do
    names = ~w(ListInstances DescribeDBInstances HTTPResponse OAuthLogin IPv6Lookup)
    search = Search.new(deferred: Enum.map(names, &tool(&1, "")), max_results: 1)
    [lookup | _] = Search.tools(search)

    for {query, expected} <- [
          {"DB instances", "DescribeDBInstances"},
          {"DBInstances", "DescribeDBInstances"},
          {"DescribeDBInstances", "DescribeDBInstances"},
          {"response", "HTTPResponse"},
          {"oauth", "OAuthLogin"},
          {"ipv6", "IPv6Lookup"}
        ] do
      assert %{"tools" => [%{"name" => ^expected}]} = lookup.call.(%{"query" => query})
    end
  end

  test "keyword search matches canonically equivalent accents and returns the original description" do
    composed = "revisión"
    decomposed = "revisio\u0301n"

    for {description, query} <- [{decomposed, composed}, {composed, decomposed}] do
      [lookup | _] = Search.tools(Search.new(deferred: [tool("audit_log", description)]))

      assert %{"tools" => [%{"name" => "audit_log", "description" => ^description}]} =
               lookup.call.(%{"query" => query})

      assert %{"tools" => []} = lookup.call.(%{"query" => "revision"})
    end
  end

  test "keywords split Unicode camelCase and preserve vowel signs and consonant clusters" do
    orders = %{
      tool("orders", "")
      | parameters_json_schema: %{properties: %{"fechaÚltimaCompra" => %{type: "string"}}}
    }

    search = Search.new(deferred: [orders, tool("lookup", "खोज प्रकार खो ो")])
    [lookup | _] = Search.tools(search)

    for {query, name} <- [
          {"última", "orders"},
          {String.normalize("última", :nfd), "orders"},
          {"खोज", "lookup"},
          {"प्रकार", "lookup"}
        ] do
      assert %{"tools" => [%{"name" => ^name}]} = lookup.call.(%{"query" => query})
    end

    for miss <- ["ultima", "खज", "ो", "खो"] do
      assert %{"tools" => []} = lookup.call.(%{"query" => miss})
    end
  end

  test "a search in Hindi makes the tool callable with a structured or shortened result" do
    search = Search.new(deferred: [tool("lookup", "खोज")])

    for capabilities <- [[search], [search, %ProjectSearchResult{content: "shortened"}]] do
      model =
        spy([
          {:tool_calls, [call("search_tools", "s", %{"query" => "खोज"})]},
          {:tool_calls, [call("lookup", "use")]},
          "done"
        ])

      agent = ExAgent.new(model: model, tools: Search.tools(search), capabilities: capabilities)
      assert {:ok, %{output: "done"}} = ExAgent.run(agent, "search")

      assert offered() == [
               ["search_tools"],
               ["search_tools", "lookup"],
               ["search_tools", "lookup"]
             ]

      assert_received {:called, "lookup"}
    end
  end

  test "root argument names fill an empty search and preserve existing matches" do
    catalog = [
      %{
        tool("first", "")
        | parameters_json_schema: %{
            "properties" => %{
              "maxResults" => %{
                "description" => "Width and depth in pixels",
                "enum" => ["unrelated"]
              }
            }
          }
      },
      %{
        tool("second", "")
        | parameters_json_schema: %{
            properties: %{maxResults: %{}, width: %{description: "Measured in pixels"}}
          }
      },
      %{tool("third", "Adjust width") | parameters_json_schema: true},
      %{
        tool("fourth", "")
        | parameters_json_schema: %{
            properties: %{depth: %{description: "Width in pixels up to maxResults"}}
          }
      }
    ]

    [lookup | _] = Search.tools(Search.new(deferred: catalog, max_results: 2))

    for {query, names} <- [
          {"maxResults", ["first", "second"]},
          {"max results", ["first", "second"]},
          {"width", ["third"]},
          {"depth", ["fourth"]},
          {"pixels", ["first", "second"]},
          {"unrelated", []}
        ] do
      assert Enum.map(lookup.call.(%{"query" => query})["tools"], & &1["name"]) == names
    end
  end

  test "a search by argument offers the matching tool on the next request" do
    resize = %{
      tool("resize", "Set the viewport")
      | parameters_json_schema: %{properties: %{width: %{type: "integer", description: "Pixels"}}}
    }

    search = Search.new(deferred: [resize])

    for query <- ["width", "pixels"] do
      model = spy([{:tool_calls, [call("search_tools", "s", %{"query" => query})]}, "done"])
      agent = ExAgent.new(model: model, tools: Search.tools(search), capabilities: [search])

      assert {:ok, %{output: "done"}} = ExAgent.run(agent, "Change the viewport")
      assert offered() == [["search_tools"], ["search_tools", "resize"]]
    end
  end

  test "invalid options are rejected" do
    [one | _] = catalogue()

    for opts <- [
          [],
          %{deferred: [one]},
          [:deferred],
          [deferred: []],
          [deferred: [one, one]],
          [deferred: [one], name: ""],
          [deferred: [one], name: %{}],
          [deferred: [one], name: "read_file"],
          [deferred: [one], max_results: 0],
          [deferred: [%Tool{name: "o", kind: :output}]]
        ] do
      assert_raise ArgumentError, fn -> Search.new(opts) end
    end
  end

  test "unknown and duplicate options identify the key without dumping the catalogue" do
    defaults = [deferred: catalogue(), name: "lookup", max_results: 5]

    for {key, value} <- [max_result: 1, max_results: 1, name: "lookup2", deferred: []] do
      message = "unknown or duplicate Tool.Search options: #{inspect([key])}"
      assert_raise ArgumentError, message, fn -> Search.new(defaults ++ [{key, value}]) end
    end
  end
end
