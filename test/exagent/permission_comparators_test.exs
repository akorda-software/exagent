defmodule ExAgent.PermissionComparatorsTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias ExAgent.Permissions

  test "command prefixes compare complete words and accept text or a single argv" do
    policy = allow({:command, ["git", "status"]})

    for value <- ["git status", "  git\tstatus --short ", ["git", "status", "two words", ""]] do
      assert decide(policy, value) == :allow, inspect(value)
    end

    for value <- ["git", "git status-extra", "git-status", ["git status"], ["git", "diff"]] do
      assert decide(policy, value) == :deny, inspect(value)
    end
  end

  test "shell syntax and invalid argv fail closed even with an unconditional fallback" do
    policy = with_fallback({:command, "git status"})

    for value <- [
          "git status; printf sample",
          "git status && printf sample",
          "git status || printf sample",
          "git status | printf sample",
          "git status &",
          "git status $(printf sample)",
          "git status `printf sample`",
          "git status > sample",
          "git status < sample",
          "git status\nprintf sample",
          "git status\rprintf sample",
          "git status\u2028printf sample",
          "git status 'filename'",
          "git status sample\\ name",
          "git status #comment",
          "git status *.txt",
          ["git", "status", "x;y"],
          ["git", "status", "x\0y"],
          ["git", "status", <<255>>],
          [["git", "status"]],
          ["git", 1],
          ["git" | "status"],
          [],
          "",
          nil
        ] do
      assert Permissions.match_rule(policy, "tool", %{"value" => value}) == {:deny, nil},
             inspect(value)
    end

    assert decide(policy, "git diff") == :allow
    assert Permissions.decide(policy, "tool", %{}) == :allow
  end

  property "generated command syntax cannot pass a permitted prefix in either representation" do
    dangerous = member_of([";", "&", "|", "$()", "`x`", "<", ">", "\n", "\r", "\u0085", "\\"])

    check all(prefix <- word(), suffix <- word(), syntax <- dangerous) do
      policy = allow({:command, ["git", "status", prefix]})
      assert decide(policy, ["git", "status", prefix, suffix]) == :allow
      assert decide(policy, "git status #{prefix} #{suffix}") == :allow
      assert decide(policy, ["git", "status", prefix, suffix <> syntax]) == :deny
      assert decide(policy, "git status #{prefix} #{suffix}#{syntax}") == :deny
    end
  end

  property "Unicode separators fail closed in command text and argv" do
    separators =
      member_of(
        Enum.map(
          [0x85, 0xA0, 0x1680, 0x200B, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000, 0xFEFF] ++
            Enum.to_list(0x2000..0x200A),
          &<<&1::utf8>>
        )
      )

    check all(suffix <- word(), separator <- separators) do
      policy = with_fallback({:command, ["git", "status"]})

      for value <- ["git status#{separator}#{suffix}", ["git", "status", separator <> suffix]] do
        assert Permissions.match_rule(policy, "tool", %{"value" => value}) == {:deny, nil}
      end
    end
  end

  test "URL prefixes compare canonical HTTP origins and whole path segments" do
    policy = allow({:url, "HTTPS://BÜCHER.example.test:443/api//v1/"})

    for url <- [
          "https://bücher.example.test/api/v1",
          "https://XN--BCHER-KVA.example.test./api/v1/items",
          "https://xn--bcher-kva.example.test:443//api/next/../v1/items",
          "https://xn--bcher-kva.example.test/api/%2E/%76%31?next=other#section"
        ] do
      assert decide(policy, url) == :allow, url
    end

    for url <- [
          "http://bücher.example.test:443/api/v1",
          "https://bücher.example.test:8443/api/v1",
          "https://bücher.example.test.attacker.test/api/v1",
          "https://bücher.example.test/api/v10",
          "https://bücher.example.test/api/v1/../private",
          "https://bücher.example.test/api/v1//.%2e/private"
        ] do
      assert decide(policy, url) == :deny, url
    end

    ipv6 = allow({:url, "http://[2001:db8::1]:8080/"})
    assert decide(ipv6, "http://[2001:0DB8:0:0:0:0:0:1]:8080/path") == :allow
    assert decide(ipv6, "http://[2001:db8::1]/path") == :deny
  end

  test "ambiguous URL syntax fails closed even with an unconditional fallback" do
    policy = with_fallback({:url, "https://api.example.test/v1"})

    for url <- [
          "https://user:secret@api.example.test/v1",
          "https://@api.example.test/v1",
          "https://api.example.test@other.test/v1",
          "https://api.example.test%40other.test/v1",
          "https://api.example.test:/v1",
          "https://api.example.test:0/v1",
          "https://api.example.test:65536/v1",
          "https://./v1",
          "https://api.example.test.123/v1",
          "https://0177.0.0.1/v1",
          "https://127.1/v1",
          "https://0x7f000001/v1",
          "https://api.example.test\\other.test/v1",
          "https://api.example.test/v1\n",
          "https://api.example.test/v1/%",
          "https://api.example.test/v1/%2Foutside",
          "https://api.example.test/v1/%5coutside",
          "https://api.example.test/v1/%252e%252e",
          "https://api.example.test/v1/..;/outside",
          "https://api.example.test/v1/..%3B/outside",
          "https://api.example.test/v1/%00",
          "https://api.example.test/v1/%c0%af",
          "//api.example.test/v1",
          "ftp://api.example.test/v1"
        ] do
      assert Permissions.match_rule(policy, "tool", %{"value" => url}) == {:deny, nil},
             url
    end

    assert decide(policy, "https://other.test/v1") == :allow
  end

  property "generated URL paths cannot escape an origin or a segment prefix" do
    check all(prefix <- word(), segment <- word(), dotdot <- member_of(["..", ".%2e", "%2E%2e"])) do
      origin = "https://api.example.test"
      policy = allow({:url, origin <> "/" <> prefix})

      assert decide(policy, "#{origin}//#{prefix}/a/#{dotdot}/#{segment}") == :allow
      assert decide(policy, "#{origin}/#{prefix}//#{dotdot}/outside-#{segment}") == :deny
      assert decide(policy, "#{origin}/#{prefix}-other/#{segment}") == :deny
      assert decide(policy, "#{origin}.other.test/#{prefix}/#{segment}") == :deny
      assert decide(policy, "#{origin}:8443/#{prefix}/#{segment}") == :deny
    end
  end

  test "path prefixes compare expanded components and reject NUL bytes" do
    policy = allow({:path, "/srv/demo/../data/"})
    fallback = with_fallback({:path, "/srv/data"})

    for path <- ["/srv/data", "/srv//data/./item", "/srv/data/reports/../item"] do
      assert decide(policy, path) == :allow, path
    end

    for path <- ["/srv/database", "/srv/data/../../demo", "../sibling", "/srv/DATA/file"] do
      assert decide(policy, path) == :deny, path
    end

    for path <- ["item", "/srv/data/report\0.log", ["/srv/data/item", "/srv/data/report\0.log"]] do
      assert Permissions.match_rule(fallback, "tool", %{"value" => path}) == {:deny, nil}
    end
  end

  property "generated filesystem paths and lists stay within their base or fail the rule" do
    check all(component <- word(), basename <- word()) do
      root = "/srv/data/#{component}"
      policy = allow({:path, root})

      assert decide(policy, ["#{root}/./#{basename}", "#{root}/dir/../#{basename}"]) == :allow
      assert decide(policy, ["#{root}/./#{basename}", "#{root}/../sibling-#{basename}"]) == :deny
      assert decide(policy, "#{root}-other/#{basename}") == :deny
    end
  end

  test "allow and ask require every list member and deny applies to any member" do
    for {comparator, base, inside, outside} <- [
          {:url, "https://api.example.test/private", "https://api.example.test/private/item",
           "https://api.example.test/public"},
          {:path, "/srv/private", "/srv/private/item", "/srv/public"}
        ] do
      predicate = {comparator, base}
      assert decide(allow(predicate), [inside, base]) == :allow

      ask = Permissions.new!(default: :deny, rules: [rule(:ask, predicate)])
      assert decide(ask, [inside, base]) == :ask
      assert decide(ask, [inside, outside]) == :deny

      deny = Permissions.new!(rules: [rule(:deny, predicate)])
      assert decide(deny, [outside, inside]) == :deny
      assert decide(deny, [outside]) == :allow
      assert decide(deny, [outside, nil]) == :deny
      assert decide(deny, []) == :deny
    end
  end

  test "malformed comparator configuration is rejected without quoting it" do
    for predicate <- [
          {:command, []},
          {:command, ["git", "status; printf sample"]},
          {:command, ["git" | "status"]},
          {:url, "https://user:password@api.example.test/v1"},
          {:url, "https://api.example.test/v1?filter=one"},
          {:url, "https://api.example.test/v1#part"},
          {:url, ["https://api.example.test"]},
          {:path, ""},
          {:path, "/srv/data\0"},
          {:unknown, "value"}
        ] do
      assert_raise ArgumentError, ~r/invalid Permissions option :rules/, fn ->
        allow(predicate)
      end
    end
  end

  test "v2 policies serialize all argument rules and keep the published name rules readable" do
    legacy = Permissions.new!(rules: [{"tool", :deny}])
    v1 = %{"default" => "allow", "rules" => [["^tool$", Regex.opts(~r/^tool$/), "deny"]]}
    assert Permissions.dump(legacy) == v1
    assert Permissions.dump(Permissions.load!(v1)) == v1

    globs = %{
      "default" => "allow",
      "version" => 2,
      "rules" => [%{"tool" => "tool", "action" => "ask", "args" => [[["value"], "git *"]]}]
    }

    assert Permissions.dump(Permissions.new!(rules: [rule(:ask, "git *")])) == globs
    assert Permissions.dump(Permissions.load!(globs)) == globs

    policy =
      Permissions.new!(
        default: :deny,
        rules: [
          {"tool", :ask,
           args: %{
             "command" => {:command, "git status"},
             "url" => {:url, "HTTPS://BÜCHER.example.test:443/api//v1"},
             "path" => {:path, "/srv/demo/../data/"},
             ["options", "mode"] => "read"
           }}
        ]
      )

    canonical = %{
      "default" => "deny",
      "version" => 2,
      "rules" => [
        %{
          "tool" => "tool",
          "action" => "ask",
          "args" => [
            [["command"], %{"type" => "command", "value" => ["git", "status"]}],
            [["options", "mode"], "read"],
            [["path"], %{"type" => "path", "value" => "/srv/data"}],
            [
              ["url"],
              %{"type" => "url", "value" => "https://xn--bcher-kva.example.test:443/api/v1"}
            ]
          ]
        }
      ]
    }

    assert Permissions.dump(policy) == canonical
    loaded = canonical |> Jason.encode!() |> Jason.decode!() |> Permissions.load!()
    assert Permissions.dump(loaded) == canonical

    reordered = update_in(canonical, ["rules", Access.at(0), "args"], &Enum.reverse/1)
    assert_raise MatchError, fn -> Permissions.load!(reordered) end

    for data <- [globs, canonical] do
      assert_raise FunctionClauseError, fn -> Permissions.load!(%{data | "version" => 3}) end
    end

    args = %{
      command: ["git", "status"],
      options: %{"mode" => "read"},
      path: ["/srv/data/example", "/srv/data"],
      url: "https://bücher.example.test/api/v1"
    }

    assert {:ask, "rule-1-" <> _} = match = Permissions.match_rule(policy, "tool", args)
    assert Permissions.match_rule(loaded, "tool", args) == match
  end

  test "comparators and globs share last-match selection and check every supplied typed value" do
    policy =
      Permissions.new!(
        rules: [
          {"tool", :deny},
          {"tool", :ask,
           args: %{"mode" => "review", ["request", "command"] => {:command, ["git", "status"]}}},
          {"tool", :allow, args: %{["request", "command"] => "git *"}}
        ]
      )

    args = %{"mode" => "live", "request" => %{"command" => "git status"}}
    assert {:allow, "rule-3-" <> _} = Permissions.match_rule(policy, "tool", args)
    invalid = put_in(args, ["request", "command"], "git status; printf sample")
    assert Permissions.match_rule(policy, "tool", invalid) == {:deny, nil}
    assert Permissions.decide(policy, "different_tool", invalid) == :allow
  end

  defp word, do: string(?a..?z, min_length: 1, max_length: 12)

  defp rule(action, predicate), do: {"tool", action, args: %{"value" => predicate}}

  defp allow(predicate), do: Permissions.new!(default: :deny, rules: [rule(:allow, predicate)])

  defp with_fallback(predicate),
    do: Permissions.new!(rules: [rule(:ask, predicate), {"tool", :allow}])

  defp decide(policy, value), do: Permissions.decide(policy, "tool", %{"value" => value})
end
