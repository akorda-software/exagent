defmodule ExAgent.ModelProfile do
  @moduledoc """
  The capabilities a model declares for request admission and host discovery.

  Every model returns one through the optional `c:ExAgent.Model.profile/1`
  callback; a model without it gets the conservative defaults below. Basic text
  needs no capability flag, and streaming is the optional
  `c:ExAgent.Model.request_stream/4` callback, not a flag.

  - `supports_tools` — function tools and tool-based structured output.
  - `supports_image_input` — user image attachments, used when projecting a handoff.
  - `supports_audio_input` — user audio attachments. The adapter checks each
    attachment against its supported MIME types and limits.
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
            supports_image_input: false,
            supports_audio_input: false,
            supports_image_tool_results: false,
            supports_json_schema_output: false,
            accounting_quality: :unknown

  @type accounting_quality :: :exact | :normalized | :estimated | :unknown

  @type t :: %__MODULE__{
          supports_tools: boolean(),
          supports_image_input: boolean(),
          supports_audio_input: boolean(),
          supports_image_tool_results: boolean(),
          supports_json_schema_output: boolean(),
          accounting_quality: accounting_quality()
        }

  @doc false
  def check_request(%__MODULE__{supports_json_schema_output: supported}, _, %{
        output_mode: :native
      })
      when supported != true, do: {:error, {:unsupported, :native_output}}

  def check_request(%__MODULE__{supports_tools: false}, _, params)
      when params.function_tools != [] or params.output_tools != [],
      do: {:error, {:unsupported, :tools}}

  def check_request(%__MODULE__{supports_tools: supported} = profile, messages, params)
      when is_boolean(supported), do: check_images(profile, messages, params)

  def check_request(_, _, _), do: {:error, :invalid_model_profile}

  @doc false
  def check_images(%__MODULE__{supports_image_tool_results: true}, _, _), do: :ok

  def check_images(model_or_profile, messages, params) do
    if images_required?(messages, params) and not supports_images?(model_or_profile),
      do: {:error, {:unsupported, :image_tool_results}},
      else: :ok
  end

  defp images_required?(messages, params) do
    Enum.any?(params.function_tools, &match?(%ExAgent.Tool{result_mode: :multimodal}, &1)) or
      ExAgent.Retention.image_returns?(messages)
  end

  defp supports_images?(%__MODULE__{} = profile), do: profile.supports_image_tool_results == true

  defp supports_images?(model),
    do: match?(%__MODULE__{supports_image_tool_results: true}, ExAgent.Model.profile(model))
end
