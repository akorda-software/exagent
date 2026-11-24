defmodule ExAgent.Tool.Selection do
  @moduledoc false

  def valid?(:all), do: true
  def valid?({:except, names}), do: names?(names)
  def valid?(names), do: names?(names)

  def expectation, do: ":all, a list of tool names or {:except, names}"

  defp names?([]), do: true
  defp names?([name | rest]) when is_binary(name), do: names?(rest)
  defp names?(_), do: false

  def member?(:all, _name), do: true
  def member?({:except, names}, name), do: name not in names
  def member?(names, name), do: name in names
end
