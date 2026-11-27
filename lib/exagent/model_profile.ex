defmodule ExAgent.ModelProfile do
  @moduledoc stability: :stable
  @moduledoc candidate_fields: [:file_references, :reasoning_binding]
  @moduledoc """
  The capabilities a model declares for request admission and host discovery.

  **Stability — Stable.**

  Every model returns one through the optional `c:ExAgent.Model.profile/1`
  callback; a model without it gets the conservative defaults below. Basic text
  needs no capability flag, and streaming is the optional
  `c:ExAgent.Model.request_stream/4` callback, not a flag.

  - `supports_tools` — function tools and tool-based structured output.
  - `supports_image_input` — user image attachments, used when projecting a handoff.
  - `supports_audio_input` — user audio attachments. The adapter checks each
    attachment against its supported MIME types and limits.
  - Candidate `file_references` — pairs of provider and MIME strings accepted for user
    file references. Use the model's `c:ExAgent.Model.system/1` as the provider
    and a MIME string such as `"application/pdf"`. `ExAgent.Model.profile/1`
    returns MIME strings in lowercase. The default is empty.
  - `supports_image_tool_results` — inline images inside a tool response.
  - `supports_json_schema_output` — `output_mode: :native`. It does not disable
    Ecto output through a tool.
  - Candidate `reasoning_binding` — `:prefix` when replayable reasoning depends on the
    earlier model input, `:none` by default. Adapters declaring `:prefix` must
    enforce it when admitting reasoning to their requests. A Fallback declares
    `:prefix` when any candidate needs this protection.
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
            file_references: [],
            supports_image_tool_results: false,
            supports_json_schema_output: false,
            reasoning_binding: :none,
            accounting_quality: :unknown

  @type accounting_quality :: :exact | :normalized | :estimated | :unknown
  @typedoc stability: :candidate
  @type reasoning_binding :: :none | :prefix
  @typedoc stability: :candidate
  @type file_reference :: {provider :: String.t(), media_type :: String.t()}

  @type t :: %__MODULE__{
          supports_tools: boolean(),
          supports_image_input: boolean(),
          supports_audio_input: boolean(),
          file_references: [file_reference()],
          supports_image_tool_results: boolean(),
          supports_json_schema_output: boolean(),
          reasoning_binding: reasoning_binding(),
          accounting_quality: accounting_quality()
        }

  @doc false
  def file_references(%__MODULE__{file_references: references}) when is_list(references),
    do: if(List.improper?(references), do: [], else: references)

  def file_references(_), do: []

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
