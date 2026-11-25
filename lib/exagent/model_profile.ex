defmodule ExAgent.ModelProfile do
  @moduledoc """
  The capabilities a model declares, so the core rejects what it cannot do
  instead of silently downgrading.

  Every model returns one through the optional `c:ExAgent.Model.profile/1`
  callback; a model without it gets the conservative defaults below. Basic text
  needs no capability flag, and streaming is the optional
  `c:ExAgent.Model.request_stream/4` callback, not a flag.

  - `supports_tools` — function tools and tool-based structured output.
  - `supports_image_tool_results` — inline images inside a tool response.
  - `supports_json_schema_output` — `output_mode: :native`. It does not disable
    Ecto output through a tool.
  - `accounting_quality` — the usage contract for preflight. `:exact` is an
    exact host counter, `:normalized` and `:estimated` are qualified provider
    reports that cannot satisfy strict metric limits, and the default
    `:unknown` permits the operation and checks the actual report before later
    effects. None of them promises provider presence or available pricing.

  `ExAgent.Models.Fallback` intersects capabilities over its candidates.
  """

  defstruct supports_tools: false,
            supports_image_tool_results: false,
            supports_json_schema_output: false,
            accounting_quality: :unknown

  @type accounting_quality :: :exact | :normalized | :estimated | :unknown

  @type t :: %__MODULE__{
          supports_tools: boolean(),
          supports_image_tool_results: boolean(),
          supports_json_schema_output: boolean(),
          accounting_quality: accounting_quality()
        }
end
