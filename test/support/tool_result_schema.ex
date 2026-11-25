defmodule ExAgent.Test.ToolResultSchema.Encodable do
  @moduledoc false
  @derive {Jason.Encoder, only: [:text]}
  defstruct [:text, :private]
end
