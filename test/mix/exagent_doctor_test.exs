defmodule ExAgent.DoctorTest do
  use ExUnit.Case, async: true
  alias ExAgent.{Conversations, Jobs, Mix.Doctor, Server, Store}

  defmodule FixtureRepo do
    def query(sql, params, log: false, telemetry_event: nil), do: query(sql, params)

    def query(sql, [key]) do
      {observer, response} = Agent.get(__MODULE__, & &1)
      send(observer, {:query, sql, key})
      response
    end
  end

  defp check(report, id), do: Enum.find(report.checks, &(&1.id == id))

  test "an unlisted model stays unverified without echoing the argument in a running VM" do
    private = "unlisted-private-test-id"

    stderr =
      ExUnit.CaptureIO.capture_io(:stderr, fn ->
        report = Doctor.report(:exagent, model: "openai:" <> private)
        send(self(), {:unlisted, report})
      end)

    refute stderr =~ private
    assert_received {:unlisted, report}
    assert check(report, "model.profile").status == :unverified
    refute Jason.encode!(report) =~ private
  end

  test "consumer CLI emits standalone JSON, without starting apps or exposing environment or arguments" do
    {out, 0} = cli(["--model", "openai:gpt-4o", "--json"])
    refute out =~ "private-test-value"
    %{"schema_version" => 1, "status" => "ok", "checks" => checks} = Jason.decode!(out)
    rows = Map.new(checks, &{&1["id"], &1})

    assert %{
             "status" => "ok",
             "details" => %{
               "provider" => "openai",
               "tools" => true,
               "protocol" => "openai_responses_v1"
             }
           } = rows["model.profile"]

    assert rows["model.r1_2"]["status"] == "unverified"
    assert rows["model.credentials"]["status"] == "ok"
    assert rows["req_llm.finch.configuration"]["status"] == "ok"
    assert rows["req_llm.finch.runtime"]["status"] == "unverified"
    assert rows["store.ets"]["status"] == "unverified"

    for pkg <- ~w(ecto plug telemetry_metrics opentelemetry_api opentelemetry igniter) do
      assert %{"required" => false} = rows["dependency." <> pkg]
    end

    assert Enum.all?(checks, &(is_binary(&1["action"]) and &1["action"] != ""))

    {out, status} = cli(["--model", "openai:gpt-4o", "--profile", "private-test-value", "--json"])
    assert status != 0
    refute out =~ "private-test-value"
    [json | _stderr] = String.split(out, "\n")
    assert %{"status" => "missing"} = Jason.decode!(json)
  end

  defp cli(args) do
    build = Path.expand(Mix.Project.build_path())
    fixture = Path.expand("../support/doctor_consumer", __DIR__)

    System.cmd(
      System.find_executable("elixir"),
      ["-pa", Path.join(build, "lib/*/ebin"), "-S", "mix", "exagent.doctor" | args],
      cd: fixture,
      stderr_to_stdout: true,
      env: [{"OPENAI_API_KEY", "private-test-value"}, {"ERL_FLAGS", "+S 2:2"}]
    )
  end

  test "the current node reports only observed runtime owners and an owned ETS table" do
    start_supervised!({Server, agent: ExAgent.new(model: "test")})
    start_supervised!(Jobs)

    start_supervised!(
      {Conversations, name: __MODULE__.Conversations, server: fn _ -> [] end, partitions: 1}
    )

    report =
      Doctor.report(:doctor_consumer,
        store: Store.scoped(:ets, "doctor"),
        conversations: __MODULE__.Conversations
      )

    for id <- ~w(store.ets runtime.server runtime.jobs runtime.conversations),
        do: assert(check(report, id).status == :ok)

    missing =
      Doctor.report(:exagent,
        store: {Store.ETS, __MODULE__.Absent},
        conversations: __MODULE__.Absent
      )

    assert check(missing, "store.ets").status == :missing
    assert check(missing, "runtime.conversations").status == :missing
  end

  test "SQL reachability requires an explicit single read using the configured Store table" do
    observer = self()
    pid = start_supervised!({Agent, fn -> {observer, {:ok, %{rows: []}}} end})
    # Register this fixture like a SQL Repo supervised under its module name.
    Process.register(pid, FixtureRepo)
    opts = [store: {Store.Postgres, {FixtureRepo, table: "custom_snapshots"}}]
    dry = Doctor.report(:doctor_consumer, opts)
    assert check(dry, "repo.process").status == :ok
    assert check(dry, "store.postgres").status == :unverified
    refute_received {:query, _, _}

    assert check(Doctor.report(:doctor_consumer, [check_store: true] ++ opts), "store.postgres").status ==
             :ok

    assert_received {:query, ~s(SELECT data FROM "custom_snapshots" WHERE key = $1),
                     "agent:exagent-doctor-" <> _}

    refute_received {:query, _, _}

    Agent.update(FixtureRepo, fn {owner, _} -> {owner, {:error, "private-test-value"}} end)
    failure = Doctor.report(:doctor_consumer, [check_store: true] ++ opts)
    assert check(failure, "store.postgres").status == :missing
    refute Jason.encode!(failure) =~ "private-test-value"
  end

  test "mixed MCP pools and incompatible profiles fail the static check" do
    config = [
      name: __MODULE__.Finch,
      pools: %{
        "https://private-test-value" => [protocols: [:http2]],
        default: [protocols: [:http1]]
      }
    ]

    report =
      Doctor.report(:doctor_consumer,
        mcp_finch: config,
        model: "openai:gpt-4o",
        profile: :gemini_v1
      )

    assert report.status == :missing
    assert check(report, "mcp.transport").status == :missing
    assert check(report, "model.profile").status == :missing
    refute Jason.encode!(report) =~ "private-test-value"

    report =
      Doctor.report(:doctor_consumer,
        model: "openai:gpt-4o",
        profile: "text_v1",
        mcp_finch: [name: __MODULE__.Finch]
      )

    assert %{tools: false, streaming: false, protocol: :text_v1} =
             check(report, "model.profile").details

    assert check(report, "mcp.transport").status == :ok
    assert check(report, "mcp.finch").status == :unverified
  end
end
