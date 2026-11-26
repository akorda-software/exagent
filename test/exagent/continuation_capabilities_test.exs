defmodule ExAgent.ContinuationCapabilitiesTest do
  use ExUnit.Case, async: true

  alias ExAgent.Continuation.Capabilities

  test "the published C7 table lists the admission matrix in frame order" do
    support = File.read!(Path.expand("../../docs/guides/support.md", __DIR__))
    [_, section] = String.split(support, "## Persistent execution by frame\n", parts: 2)
    [table | _] = String.split(section, "\n## ", parts: 2)

    [header, _separator | rows] =
      table
      |> String.split("\n")
      |> Enum.filter(&String.starts_with?(&1, "|"))

    assert header ==
             "| Capability | Agent and Server (Frame 3) | Agent delegate (Frame 3) | Composition (Frame 10) | Flow (Frame 11) |"

    assert rows ==
             Enum.map(Capabilities.rows(), fn {_, label, allowed, _} ->
               cells =
                 for frame <- [:agent, :agent_delegate, :composition, :flow],
                     do: if(frame in allowed, do: "Yes", else: "No")

               "| " <> Enum.join([label | cells], " | ") <> " |"
             end)
  end
end
