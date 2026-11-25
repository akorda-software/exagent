defmodule ExAgent.DurableApprovalNotebookTest do
  use ExUnit.Case, async: true

  test "the Livebook cells publish only the reviewer's title across two deliveries" do
    path = Path.expand("../../examples/durable_approval.livemd", __DIR__)

    cells =
      Regex.scan(~r/^\x60{3}elixir\n(.*?)^\x60{3}$/ms, File.read!(path), capture: :all_but_first)

    {result, _, _} =
      Enum.reduce(cells, {nil, [], Code.env_for_eval(file: path)}, fn [cell], {_, vars, env} ->
        Code.eval_quoted_with_env(Code.string_to_quoted!(cell), vars, env)
      end)

    assert %{effects: 1, published: ["November release notes"]} = result
  end
end
