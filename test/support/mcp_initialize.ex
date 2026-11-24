defmodule ExAgent.Test.MCPInitialize do
  @moduledoc false
  # A well-formed `initialize` result. Stdio requests `2025-06-18`, like HTTP.
  def result(overrides \\ %{}) do
    Map.merge(
      %{
        "protocolVersion" => "2025-06-18",
        "capabilities" => %{},
        "serverInfo" => %{"name" => "f", "version" => "1"}
      },
      overrides
    )
  end
end
