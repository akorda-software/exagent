defmodule ExAgent.Optimize.Parameters do
  @moduledoc false

  alias ExAgent.{Options, Tool}
  alias ExAgent.Message.Part.System
  alias ExAgent.Run.Config

  @label "Optimize.reflect"

  def validate!(agent, params) do
    Options.check!(
      is_list(params) and params != [] and not List.improper?(params) and
        length(params) == length(Enum.uniq(params)),
      @label,
      :params,
      "a non-empty list of distinct parameters"
    )

    Enum.map(params, &locate!(agent, &1))
  end

  defp locate!(agent, :instructions) do
    parts =
      for {%System{content: text}, index} <- Enum.with_index(agent.instructions),
          is_binary(text),
          do: index

    case parts do
      [index] -> {:instructions, index}
      _ -> Options.invalid!(@label, :params, "exactly one static instruction part")
    end
  end

  defp locate!(agent, {:tool, name} = parameter) when is_binary(name) do
    case Enum.filter(Enum.with_index(agent.tools), fn {tool, _} -> tool.name == name end) do
      [
        {%Tool{kind: :function, execution_binding: nil, delegation: nil, code_mode: nil} = tool,
         index}
      ] ->
        slot = {parameter, index}
        if Tool.managed?(tool), do: invalid_tool!()
        check_edit!(agent, tool, slot)
        slot

      _ ->
        invalid_tool!()
    end
  end

  defp locate!(_, _),
    do: Options.invalid!(@label, :params, ":instructions or {:tool, name}")

  # A capability can also contribute a tool the host listed explicitly.
  # Prove the edited definition still satisfies the capability inventory.
  defp check_edit!(agent, tool, slot) do
    probe = if tool.description == "Description", do: "Tool description", else: "Description"
    agent |> put_text(slot, probe) |> Config.definition!()
  rescue
    ArgumentError -> invalid_tool!()
  end

  @spec invalid_tool!() :: no_return()
  defp invalid_tool!(),
    do: Options.invalid!(@label, :params, "the name of an editable user-owned function tool")

  def text(agent, {:instructions, index}), do: Enum.at(agent.instructions, index).content
  def text(agent, {{:tool, _}, index}), do: Enum.at(agent.tools, index).description

  def put_text(agent, {:instructions, index}, text) do
    %{agent | instructions: List.update_at(agent.instructions, index, &%{&1 | content: text})}
  end

  def put_text(agent, {{:tool, _}, index}, text) do
    %{agent | tools: List.update_at(agent.tools, index, &%{&1 | description: text})}
  end

  def diff(baseline, candidate, slots) do
    Enum.flat_map(slots, fn {param, _} = slot ->
      before = text(baseline, slot)
      after_text = text(candidate, slot)
      if before == after_text, do: [], else: [%{param: param, before: before, after: after_text}]
    end)
  end
end
