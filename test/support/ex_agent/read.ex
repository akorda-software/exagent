defmodule ExAgent.TestSupport.Read do
  @moduledoc false
  def read_ok!({:ok, value}), do: value
end
