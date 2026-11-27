defmodule ExAgent.CatalogFingerprintTest do
  use ExUnit.Case, async: true

  alias ExAgent.{Catalog, Handoff, ModelSettings, Output, Permissions, Tool, UsageLimits}
  alias ExAgent.Models.Test, as: TestModel

  defmodule BoundModel do
    @behaviour ExAgent.Model
    defstruct [:binding]

    @impl true
    def model_name(_), do: "fingerprint-fixture"
    @impl true
    def system(_), do: "test"
    @impl true
    def continuation_binding(%{binding: binding}), do: {:ok, binding}
    @impl true
    def request(_, _, _, _), do: raise("fingerprinting must not request a model")
  end

  test "declared and capability tools use the C7 contract and every callable's identity" do
    schema = %{"type" => "object", "properties" => %{"note" => %{"type" => "string"}}}
    tool = Tool.new(name: "review", parameters_json_schema: schema, call: &run_tool/2)
    active = ExAgent.new(model: "test", tools: [tool])

    for changed <- [
          %{tool | requires_approval: true},
          %{tool | effect: :read},
          %{tool | result_schema: %{"type" => "string"}},
          %{tool | call: &another_tool/2},
          %{tool | reconcile: &reconcile/1}
        ] do
      assert reference(%{active | tools: [changed]}) != reference(active)
    end

    with_search = fn deferred ->
      ExAgent.new(model: "test", capabilities: [Tool.Search.new(deferred: [deferred])])
    end

    search = with_search.(tool)
    assert reference(search) != reference(with_search.(%{tool | result_schema: true}))

    capture = fn captured ->
      %{tool | call: fn _, _ -> {:ok, captured} end}
    end

    assert reference(%{active | tools: [capture.(make_ref())]}) ==
             reference(%{active | tools: [capture.(self())]})
  end

  test "output modes, validators, nested handoffs and turn permissions bind the definition" do
    schema = %{"type" => "object", "properties" => %{"note" => %{"type" => "string"}}}
    base = ExAgent.new(model: "test", output: schema)
    assert reference(base) != reference(%{base | output_mode: :prompted})
    assert reference(base) != reference(%{base | output: Map.put(schema, "required", ["note"])})

    assert reference(base) !=
             reference(%{base | output_validators: [{:pure, &validate_output/1}]})

    output = %{base | output: Output.function("finish", schema, &run_tool/2)}
    changed = %{output | output: Output.function("finish", schema, &another_tool/2)}
    assert reference(output) != reference(changed)

    leaf = with_handoff("delegate", base)
    first = with_handoff("outer", leaf)
    second = with_handoff("outer", with_handoff("delegate", changed))
    assert reference(first) != reference(second)

    early = Permissions.new!(rules: [{"review_*", :allow}])
    late = Permissions.new!(rules: [{"review_*", :ask}])
    assert reference(first, permissions: early) != reference(first, permissions: late)
  end

  test "the same settings bind the root definition and handoff destinations" do
    agent = ExAgent.new(model: "test")

    for {field, value} <- [
          name: "renamed",
          model_settings: %ModelSettings{temperature: 0.9},
          rate_limiter: :review_limiter,
          usage_limits: %UsageLimits{input_tokens_limit: 10},
          max_steps: agent.max_steps + 1,
          on_max_steps: :final,
          tool_timeout: agent.tool_timeout + 1,
          max_payload_bytes: 32_000,
          max_history_bytes: 32_000,
          output_retries: agent.output_retries + 1
        ] do
      changed = Map.replace!(agent, field, value)
      assert reference(changed) != reference(agent), "root #{field} must bind the definition"

      assert reference(with_handoff("review", changed)) !=
               reference(with_handoff("review", agent))
    end

    assert reference(%{agent | model_settings: %ModelSettings{timeout: :infinity}}) !=
             reference(agent)
  end

  test "the portable model binding and codec matter while runtime state and map order do not" do
    binding = %{"version" => 1, "controls" => %{"a" => 1, "z" => 2}}
    model = %BoundModel{binding: binding}
    agent = ExAgent.new(model: model)

    assert reference(agent) !=
             reference(%{agent | model: %BoundModel{binding: %{binding | "version" => 2}}})

    controls = Enum.into([{"z", 2}, {"a", 1}], %{})
    equivalent = %{agent | model: %BoundModel{binding: %{binding | "controls" => controls}}}
    assert reference(agent) == reference(equivalent)
    assert reference(agent) != reference(agent, model_codec: %{codec() | dump: &different_dump/1})

    test = ExAgent.new(model: %TestModel{})

    assert reference(test) ==
             reference(%{test | model: %TestModel{index: 23, script: ["ephemeral"]}})
  end

  test "comparators bind canonical permission data to the catalog reference" do
    agent = ExAgent.new(model: "test")

    args = %{
      "command" => {:command, ["git", "status"]},
      "url" => {:url, "https://bücher.example.test/v1"},
      "path" => {:path, "/srv/data"}
    }

    binding = fn predicates ->
      policy = Permissions.new!(rules: [{"review", :ask, args: predicates}], default: :deny)
      reference(agent, permissions: policy)
    end

    equivalent = %{
      "path" => {:path, "/srv/other/../data/"},
      "url" => {:url, "HTTPS://XN--BCHER-KVA.example.test:443//v1/."},
      "command" => {:command, "git\tstatus"}
    }

    assert binding.(args) == binding.(equivalent)

    for {field, change} <- [
          {"command", {:command, ["git", "diff"]}},
          {"url", {:url, "https://bücher.example.test:8443/v1"}},
          {"path", {:path, "/srv/other"}},
          {"path", "/srv/data"}
        ] do
      assert binding.(args) != binding.(Map.put(args, field, change))
    end
  end

  test "invalid portable binding errors surface without invoking the codec" do
    agent = ExAgent.new(model: %BoundModel{binding: self()})

    assert {:error, :invalid_model_continuation_binding} =
             Catalog.fingerprint(Keyword.put(default_options(), :agent, agent))

    assert_raise ArgumentError, ~r/:model_codec/, fn ->
      reference(ExAgent.new(model: "test"), model_codec: %{dump: &dump/1})
    end
  end

  defp with_handoff(id, agent) do
    handoff = Handoff.new(id: id, description: "Transfer the turn", agent: agent)
    ExAgent.new(model: "test", handoffs: [handoff])
  end

  defp reference(agent, opts \\ []) do
    {:ok, ref} = Catalog.fingerprint(Keyword.merge([agent: agent] ++ default_options(), opts))
    ref
  end

  defp default_options do
    [
      id: "review",
      policy: %{"id" => "policy", "version" => "1"},
      model_ref: %{"id" => "model", "version" => "1"},
      model_codec: codec()
    ]
  end

  defp codec, do: %{dump: &dump/1, load: &load/2}
  defp dump(_), do: raise("fingerprinting must not dump model state")
  defp different_dump(_), do: raise("fingerprinting must not dump model state")
  defp load(_, _), do: raise("fingerprinting must not load model state")
  defp run_tool(_, _), do: raise("fingerprinting must not call tools")
  defp another_tool(_, _), do: raise("fingerprinting must not call tools")
  defp reconcile(_), do: raise("fingerprinting must not reconcile")
  defp validate_output(_), do: raise("fingerprinting must not validate a result")
end
