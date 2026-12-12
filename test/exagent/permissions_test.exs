defmodule ExAgent.PermissionsTest do
  use ExUnit.Case, async: true

  alias ExAgent.Message
  alias ExAgent.Message.Part
  alias ExAgent.Models.Test
  alias ExAgent.{Permissions, Tool}

  test "published name rules and the consolidated argument rules round trip" do
    published = %{"default" => "deny", "rules" => [["^read$", Regex.opts(~r/^read$/), "ask"]]}
    assert Permissions.dump(Permissions.load!(published)) == published
    assert Permissions.decide(Permissions.load!(published), "read") == :ask

    permissions =
      Permissions.new!(
        rules: [{"read", :allow, args: %{"name" => "*.txt", "path" => {:path, "/notes"}}}]
      )

    assert %{"version" => 2} = policy = Permissions.dump(permissions)
    assert Permissions.dump(Permissions.load!(policy)) == policy

    assert_raise FunctionClauseError, fn ->
      Permissions.load!(%{policy | "version" => 3})
    end
  end

  defmodule PrepareQuery do
    use ExAgent.Capability
    defstruct []

    def before_tool_call(_, %{tool_name: "sql", args: %{"query" => "prepared"}} = call, _),
      do: {:ok, %{call | args: %{"query" => "SELECT 1"}}}

    def before_tool_call(_, call, _), do: {:ok, call}
  end

  describe "new!/1 validates permission configuration" do
    test "URL domain rules identify their missing optional IDNA dependency" do
      script = ~S"""
      import ExUnit.Assertions
      alias ExAgent.Permissions

      refute Code.ensure_loaded?(:idna)

      assert_raise ArgumentError, ~r/\{:idna, "~> 8\.0"\}/, fn ->
        Permissions.new!(
          rules: [{"http", :allow, args: %{"url" => {:url, "https://example.test/items"}}}]
        )
      end

      policy =
        Permissions.new!(
          rules: [{"http", :allow, args: %{"url" => {:url, "https://[::1]/items"}}}]
        )

      assert :allow == Permissions.decide(policy, "http", %{"url" => "https://[::1]/items"})
      assert :deny == Permissions.decide(policy, "http", %{"url" => "https://example.test/items"})
      """

      beam = Application.app_dir(:exagent, "ebin")

      {output, status} =
        System.cmd(System.find_executable("elixir"), ["-pa", beam, "-e", script],
          env: [{"ERL_LIBS", nil}],
          stderr_to_stdout: true
        )

      assert status == 0, output
    end

    test "rejects unsupported default actions instead of allowing tools" do
      for action <- [:approve, :alow, nil, "deny", true] do
        assert_raise ArgumentError, fn -> Permissions.new!(default: action) end
      end
    end

    test "rejects unsupported rule actions even in currently shadowed rules" do
      for action <- [:approve, :alow, nil, "deny", true] do
        assert_raise ArgumentError, fn ->
          Permissions.new!(rules: [{"*", action}, {"*", :deny}])
        end
      end
    end

    test "rejects misspelled option names rather than falling back to allow" do
      assert_raise ArgumentError, fn -> Permissions.new!(defaut: :deny) end
      assert_raise ArgumentError, fn -> Permissions.new!(rule: [{"*", :deny}]) end
    end

    test "rejects malformed options and rules with an argument error" do
      for opts <- [
            %{},
            [:deny],
            [rules: nil],
            [rules: %{"*" => :deny}],
            [rules: [:deny]],
            [rules: [{:read, :deny}]],
            [rules: [{"*", :deny, :extra}]]
          ] do
        assert_raise ArgumentError, fn -> Permissions.new!(opts) end
      end
    end

    test "omitted configuration keeps the documented allow default" do
      assert Permissions.decide(Permissions.new!([]), "read") == :allow
    end
  end

  describe "decide/2 (glob rules, last match wins)" do
    test "name globs cover every byte and cannot ignore a final newline after a literal" do
      policy = Permissions.new!(rules: [{"*", :deny}, {"read", :allow}, {"ask?", :ask}])
      persisted = Permissions.dump(policy)

      for p <- [policy, Permissions.load!(persisted)] do
        assert Permissions.decide(p, "read") == :allow
        assert Permissions.decide(p, "read\n") == :deny
        assert Permissions.decide(p, "re\nad") == :deny
        assert {:ask, "rule-3-" <> _} = Permissions.match_rule(p, "ask\n", %{})
        assert Permissions.dump(p) == persisted
      end

      guarded = Permissions.new!(rules: [{"*", :deny, args: %{"kind" => "write"}}])
      assert Permissions.decide(guarded, "a\nb", %{kind: "write"}) == :deny
      assert Permissions.decide(guarded, "a\nb", %{kind: "read"}) == :allow
    end

    test "an exhausted name match cannot fall through to a permissive rule" do
      pattern = Regex.compile!("(*LIMIT_MATCH=1)^a.*a.*x$")
      policy = %Permissions{rules: [{pattern, :deny}, {~r/.*/, :allow}]}
      assert Permissions.match_rule(policy, "aaax", %{}) == {:deny, nil}
      assert Permissions.decide(policy, "aaax") == :deny

      guarded = %Permissions{rules: [{pattern, :allow, "guard", []}], default: :deny}
      refute Permissions.possible?(guarded, "aaax", :allow)
    end

    test "matches exact names" do
      perms = Permissions.new!(rules: [{"read", :allow}, {"write", :deny}])
      assert Permissions.decide(perms, "read") == :allow
      assert Permissions.decide(perms, "write") == :deny
    end

    test "wildcard * matches a run of characters; last match wins" do
      perms = Permissions.new!(rules: [{"*", :deny}, {"search_*", :allow}, {"bash", :ask}])

      assert Permissions.decide(perms, "write") == :deny
      assert Permissions.decide(perms, "search_web") == :allow
      assert Permissions.decide(perms, "bash") == :ask
    end

    test "falls back to :default when nothing matches" do
      perms = Permissions.new!(rules: [{"read", :allow}], default: :deny)
      assert Permissions.decide(perms, "read") == :allow
      assert Permissions.decide(perms, "anything_else") == :deny
    end

    test "? matches a single character" do
      perms = Permissions.new!(rules: [{"file_?", :allow}], default: :deny)
      assert Permissions.decide(perms, "file_a") == :allow
      assert Permissions.decide(perms, "file_ab") == :deny
    end

    test "an invalid action in a manually constructed struct fails closed" do
      assert Permissions.decide(%Permissions{default: :approve}, "delete") == :deny

      permissions = %Permissions{rules: [{~r/^delete$/, :approve}], default: :allow}
      assert Permissions.decide(permissions, "delete") == :deny
    end
  end

  describe "argument rules" do
    test "the last matching rule wins and absent or non-text arguments fall through" do
      rules = [{"shell", :deny}, {"shell", :allow, args: %{"command" => "git *"}}]
      policy = Permissions.new!(rules: rules)

      assert Permissions.decide(policy, "shell", %{"command" => "git status"}) == :allow

      assert Permissions.decide(policy, "shell", %{"command" => "rm -rf /tmp/example"}) ==
               :deny

      assert Permissions.decide(policy, "shell") == :deny

      both =
        Permissions.new!(rules: [{"shell", :deny}, {"shell", :allow, args: %{"command" => "*"}}])

      for args <- [
            %{},
            %{"command" => 1},
            %{"command" => nil},
            %{"command" => true},
            %{"command" => ["git status"]},
            %{"command" => <<255>>}
          ] do
        assert Permissions.decide(both, "shell", args) == :deny
      end

      assert Permissions.decide(both, "shell", %{"command" => ""}) == :allow
    end

    test "an argument glob matches bytes across a shell command separator" do
      rule = {"shell", :allow, args: %{"command" => "git *"}}
      args = %{"command" => "git status; printf sample"}
      assert Permissions.decide(Permissions.new!(rules: [rule]), "shell", args) == :allow

      deny = {"shell", :deny, args: %{"command" => "*;*"}}
      assert Permissions.decide(Permissions.new!(rules: [rule, deny]), "shell", args) == :deny
    end

    test "requires all HTTP conditions and matches the entire text" do
      policy =
        Permissions.new!(
          default: :deny,
          rules: [
            {"http", :allow,
             args: %{["request", "method"] => "GET", "url" => "https://example.test/items/?"}}
          ]
        )

      url = "https://example.test/items/a"

      assert Permissions.decide(policy, "http", %{request: %{method: "GET"}, url: url}) ==
               :allow

      for args <- [
            %{"request" => %{"method" => "POST"}, "url" => url},
            %{"request" => [%{"method" => "GET"}], "url" => url},
            %{"request.method" => "GET", "url" => url},
            %{"request" => %{"method" => "GET\n"}, "url" => url},
            %{"request" => %{"method" => "GET"}, "url" => url <> "b"}
          ] do
        assert Permissions.decide(policy, "http", args) == :deny
      end
    end

    test "rejects malformed argument predicates without exposing them" do
      for args <- [
            %{},
            %{command: "*"},
            %{"command" => fn -> :allow end},
            %{"query" => 1},
            %{[] => "*"},
            %{["request", :method] => "*"},
            %{"x" => "*", ["x"] => "y"}
          ] do
        assert_raise ArgumentError, ~r/invalid Permissions option :rules/, fn ->
          Permissions.new!(rules: [{"shell", :allow, args: args}])
        end
      end
    end

    test "sync and stream admit the same validated SQL and HTTP arguments" do
      owner = self()

      tools =
        for {name, param} <- [{"sql", "query"}, {"http", "method"}] do
          Tool.new(
            name: name,
            parameters_json_schema: %{
              "type" => "object",
              "properties" => %{param => %{"type" => "string"}},
              "required" => [param]
            },
            call: fn _, args ->
              send(owner, {:executed, name, args})
              "ok"
            end
          )
        end

      calls = [
        %Part.ToolCall{tool_name: "sql", tool_call_id: "read", args: %{"query" => "prepared"}},
        %Part.ToolCall{
          tool_name: "sql",
          tool_call_id: "write",
          args: %{"query" => "DELETE FROM demo"}
        },
        %Part.ToolCall{tool_name: "http", tool_call_id: "get", args: %{"method" => "GET"}},
        %Part.ToolCall{tool_name: "http", tool_call_id: "post", args: %{"method" => "POST"}},
        %Part.ToolCall{tool_name: "http", tool_call_id: "invalid", args: %{"method" => 11}}
      ]

      policy =
        Permissions.new!(
          default: :deny,
          rules: [
            {"sql", :allow, args: %{"query" => "SELECT *"}},
            {"http", :allow, args: %{"method" => "GET"}},
            {"http", :ask, args: %{"method" => "POST"}}
          ]
        )

      agent =
        ExAgent.new(
          model: %Test{script: [{:tool_calls, calls}, "done"]},
          capabilities: [%PrepareQuery{}],
          tools: tools
        )

      opts = [
        permissions: policy,
        approve: fn call ->
          send(owner, {:reviewed, call.tool_call_id, call.args})
          :deny
        end
      ]

      for mode <- [:sync, :stream] do
        result =
          case mode do
            :sync ->
              assert {:ok, result} = ExAgent.run(agent, "go", opts)
              result

            :stream ->
              assert {:result, result} =
                       ExAgent.run_stream(agent, "go", opts) |> Enum.take(-1) |> hd()

              result
          end

        assert Map.new(
                 for %Part.ToolReturn{} = part <- Message.parts(result.messages),
                     do: {part.tool_call_id, part.status}
               ) == %{
                 "read" => :succeeded,
                 "write" => :denied,
                 "get" => :succeeded,
                 "post" => :denied,
                 "invalid" => :validation_error
               }

        assert_received {:executed, "sql", %{"query" => "SELECT 1"}}
        assert_received {:executed, "http", %{"method" => "GET"}}
        assert_received {:reviewed, "post", %{"method" => "POST"}}
        refute_received {:executed, _, _}
        refute_received {:reviewed, _, _}
      end
    end

    test "a reviewer edit still passes hard argument permissions" do
      owner = self()
      original = %{"command" => "git status"}

      tool =
        Tool.new(
          name: "shell",
          call: fn _, args ->
            send(owner, {:shell, args})
            "ok"
          end
        )

      model = %Test{
        script: [
          {:tool_calls,
           [%Part.ToolCall{tool_name: "shell", tool_call_id: "review", args: original}]},
          "done"
        ]
      }

      agent = ExAgent.new(model: model, tools: [tool])

      policy =
        Permissions.new!(
          default: :deny,
          rules: [
            {"shell", :ask, args: %{"command" => "git *"}},
            {"shell", :ask, args: %{"command" => "npm *"}}
          ]
        )

      for {command, status} <- [
            {"git diff", :succeeded},
            {"npm publish", :denied},
            {"blocked", :denied}
          ] do
        opts = [
          permissions: policy,
          approve: fn %{args: ^original} -> {:approve, args: %{"command" => command}} end
        ]

        assert {:ok, result} = ExAgent.run(agent, "go", opts)

        assert [%Part.ToolReturn{status: ^status}] =
                 Enum.filter(Message.parts(result.messages), &is_struct(&1, Part.ToolReturn))
      end

      assert_received {:shell, %{"command" => "git diff"}}
      refute_received {:shell, _}
    end
  end

  describe "resolve/3 (:ask handling)" do
    test ":allow and :deny pass through" do
      assert Permissions.resolve(:allow, nil, nil) == :allow
      assert Permissions.resolve(:deny, nil, nil) == :deny
    end

    test ":ask without a callback fails closed" do
      assert Permissions.resolve(:ask, %{}, nil) == :deny
    end

    test ":ask with an approving callback becomes :allow" do
      assert Permissions.resolve(:ask, %{}, fn _ -> :approve end) == :allow
    end

    test ":ask with a denying callback becomes :deny" do
      assert Permissions.resolve(:ask, %{}, fn _ -> :nope end) == :deny
    end

    test "an unsupported action never resolves to an authorization" do
      for action <- [:approve, :alow, nil, "allow", true] do
        assert Permissions.resolve(action, %{}, fn _ -> flunk("must not ask") end) == :deny
      end
    end

    test ":ask with a non-callable or wrong-arity callback fails closed" do
      for approve <- [:approve, true, fn -> :approve end, fn _, _ -> :approve end] do
        assert Permissions.resolve(:ask, %{}, approve) == :deny
      end
    end
  end

  describe "integration with ExAgent.run/3" do
    defp tool(name, result) do
      owner = self()

      Tool.new(
        name: name,
        description: name,
        parameters_json_schema: %{type: "object", properties: %{}},
        takes_ctx: false,
        call: fn _ ->
          send(owner, {:permission_effect, name})
          {:ok, result}
        end
      )
    end

    defp find_return(messages, name) do
      Enum.find_value(messages, fn
        %Message.Request{parts: parts} ->
          Enum.find(parts, &match?(%Part.ToolReturn{tool_name: ^name}, &1))

        _ ->
          nil
      end)
    end

    test "a :deny rule blocks execution and tells the model" do
      model = %Test{
        script: [
          {:tool_calls, [%Part.ToolCall{tool_name: "delete", args: %{}}]},
          "done"
        ]
      }

      perms = Permissions.new!(rules: [{"*", :allow}, {"delete", :deny}])
      agent = ExAgent.new(model: model, tools: [tool("delete", "deleted!")])

      assert {:ok, %{messages: messages}} = ExAgent.run(agent, "go", permissions: perms)

      assert %Part.ToolReturn{content: content} = find_return(messages, "delete")
      assert content =~ "not permitted"
      refute content =~ "deleted"
      refute_received {:permission_effect, "delete"}
    end

    test "an :ask rule runs the tool when the approve callback approves" do
      model = %Test{
        script: [
          {:tool_calls, [%Part.ToolCall{tool_name: "bash", args: %{}}]},
          "done"
        ]
      }

      perms = Permissions.new!(rules: [{"bash", :ask}])
      agent = ExAgent.new(model: model, tools: [tool("bash", "executed")])

      assert {:ok, %{messages: messages}} =
               ExAgent.run(agent, "go", permissions: perms, approve: fn _call -> :approve end)

      assert find_return(messages, "bash").content == "executed"
      assert_received {:permission_effect, "bash"}
      refute_received {:permission_effect, "bash"}
    end

    test "an :ask rule fails closed without an approve callback" do
      model = %Test{
        script: [
          {:tool_calls, [%Part.ToolCall{tool_name: "bash", args: %{}}]},
          "done"
        ]
      }

      perms = Permissions.new!(rules: [{"bash", :ask}])
      agent = ExAgent.new(model: model, tools: [tool("bash", "executed")])

      assert {:ok, %{messages: messages}} = ExAgent.run(agent, "go", permissions: perms)
      assert find_return(messages, "bash").content =~ "not permitted"
      refute_received {:permission_effect, "bash"}
    end

    test "invalid actions and approvals cannot execute an effect through the core or Server" do
      counter = start_supervised!({Agent, fn -> 0 end})

      effect =
        Tool.new(
          name: "delete",
          takes_ctx: false,
          call: fn _ ->
            Agent.update(counter, &(&1 + 1))
            {:ok, "deleted"}
          end
        )

      agent =
        ExAgent.new(
          model: %Test{
            script: [
              {:tool_calls,
               [%Part.ToolCall{tool_name: "delete", tool_call_id: "delete-1", args: %{}}]},
              "done"
            ]
          },
          tools: [effect]
        )

      # A live positive control prevents a disconnected effect fixture from
      # making every deny assertion trivially green.
      assert {:ok, "deleted"} = effect.call.(%{})
      assert Agent.get(counter, & &1) == 1
      Agent.update(counter, fn _ -> 0 end)

      # A callback of the wrong shape is a static run option error.
      server = start_supervised!({ExAgent.Server, agent: agent})

      for approve <- [:approve, fn -> :approve end],
          request <- [
            &ExAgent.run(agent, "go", &1),
            &ExAgent.Server.chat(server, "go", &1)
          ] do
        assert_raise ArgumentError,
                     "invalid run option :approve: expected a function of arity 1",
                     fn ->
                       request.(permissions: Permissions.new!(default: :ask), approve: approve)
                     end
      end

      assert Agent.get(counter, & &1) == 0

      # A hand-built policy with an unknown action is denied while running.
      for permissions <- [
            %Permissions{default: :approve},
            %Permissions{rules: [{~r/^delete$/, :approve}]}
          ] do
        opts = [permissions: permissions]
        assert {:ok, result} = ExAgent.run(agent, "go", opts)
        assert find_return(result.messages, "delete").content =~ "not permitted"
        assert Agent.get(counter, & &1) == 0

        server = start_supervised!({ExAgent.Server, agent: agent})
        assert {:ok, result} = ExAgent.Server.chat(server, "go", opts)
        assert find_return(result.messages, "delete").content =~ "not permitted"
        assert Agent.get(counter, & &1) == 0
      end
    end
  end
end
