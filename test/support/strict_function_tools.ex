defmodule ExAgent.Test.StrictFunctionTools do
  @moduledoc false
  use ExAgent.Tools

  @doc "Double an integer."
  deftool double_count(ctx, count :: integer()) do
    send(ctx.deps, {:strict_tool_called, :double_count, count})
    count * 2
  end

  @doc "Return the supplied note."
  deftool describe_note(ctx, note :: String.t() | nil) do
    send(ctx.deps, {:strict_tool_called, :describe_note, note})
    %{"note" => note}
  end

  def pair do
    note = tool(:describe_note)

    schema =
      note.parameters_json_schema
      |> Map.put(:required, [])
      |> update_in([:properties, "note", :anyOf, Access.at(0)], &Map.put(&1, :minLength, 2))

    [tool(:double_count), %{note | parameters_json_schema: schema}]
  end
end
