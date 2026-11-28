defmodule ExAgent.Store.Postgres.MaintenanceTest do
  use ExUnit.Case, async: true
  alias ExAgent.Store.Postgres.Maintenance
  alias ExAgent.TestRepo

  test "rejects invalid options before starting the maintenance child" do
    for {options, message} <- [
          {%{repo: TestRepo}, ~r/keyword list/},
          {[], ~r/missing required.*:repo/},
          {[repo: TestRepo, interval: 50], ~r/unknown.*:interval/},
          {[repo: TestRepo, repo: TestRepo], ~r/duplicate.*:repo/},
          {[repo: nil], ~r/invalid.*:repo/},
          {[repo: __MODULE__], ~r/invalid.*:repo/},
          {[repo: TestRepo, table: "invalid.table"], ~r/invalid Store table/},
          {[repo: TestRepo, interval_ms: 0], ~r/invalid.*:interval_ms/},
          {[repo: TestRepo, interval_ms: 1.0], ~r/invalid.*:interval_ms/},
          {[repo: TestRepo, max_interval_ms: 4_294_967_296], ~r/invalid.*:max_interval_ms/},
          {[repo: TestRepo, interval_ms: 50, max_interval_ms: 49], ~r/invalid.*:max_interval_ms/}
        ] do
      assert_raise ArgumentError, message, fn -> Maintenance.start_link(options) end
    end
  end
end
