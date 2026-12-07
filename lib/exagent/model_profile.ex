defmodule ExAgent.ModelProfile do
  @moduledoc stability: :stable
  @moduledoc candidate_fields: [
               :file_references,
               :forced_tool_choice,
               :reasoning_binding,
               :strict_output_modes,
               :strict_tools
             ]
  @moduledoc """
  The capabilities a model declares for request admission and host discovery.

  **Stability — Stable.**

  Every model returns one through the optional `c:ExAgent.Model.profile/1`
  callback; a model without it gets the conservative defaults below. Basic text
  needs no capability flag, and streaming is the optional
  `c:ExAgent.Model.request_stream/4` callback, not a flag.

  - `supports_tools` — function tools and tool-based structured output.
  - Candidate `forced_tool_choice` — the configured adapter can request required
    or named tool use. The default is `false`. A tool-capable adapter can still
    validate structured output and retry when the provider chooses to return text.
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
  - Candidate `strict_output_modes` — the subset of `[:native, :tool]` in
    which the adapter constrains structured output when `output_strict` is
    enabled. The default is empty.
  - Candidate `strict_tools` requires the adapter to constrain every function
    tool on requests that enable the policy. The default is `false`.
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
            forced_tool_choice: false,
            supports_image_input: false,
            supports_audio_input: false,
            file_references: [],
            supports_image_tool_results: false,
            supports_json_schema_output: false,
            strict_output_modes: [],
            strict_tools: false,
            reasoning_binding: :none,
            accounting_quality: :unknown

  @type accounting_quality :: :exact | :normalized | :estimated | :unknown
  @typedoc stability: :candidate
  @type reasoning_binding :: :none | :prefix
  @typedoc stability: :candidate
  @type file_reference :: {provider :: String.t(), media_type :: String.t()}

  @type t :: %__MODULE__{
          supports_tools: boolean(),
          forced_tool_choice: boolean(),
          supports_image_input: boolean(),
          supports_audio_input: boolean(),
          file_references: [file_reference()],
          supports_image_tool_results: boolean(),
          supports_json_schema_output: boolean(),
          strict_output_modes: [:native | :tool],
          strict_tools: boolean(),
          reasoning_binding: reasoning_binding(),
          accounting_quality: accounting_quality()
        }

  @doc false
  def file_references(%__MODULE__{file_references: references}) when is_list(references),
    do: if(List.improper?(references), do: [], else: references)

  def file_references(_), do: []

  @doc false
  def strict_output_modes(%__MODULE__{} = profile) do
    case Map.get(profile, :strict_output_modes) do
      modes when is_list(modes) ->
        if List.improper?(modes), do: [], else: Enum.filter([:native, :tool], &(&1 in modes))

      _ ->
        []
    end
  end

  def strict_output_modes(_), do: []

  @doc false
  def check_strict_output(profile, %{output_strict: true} = params) do
    if Map.get(params, :output_mode) in strict_output_modes(profile) and
         strict_shape?(profile, params),
       do: :ok,
       else: {:error, {:unsupported, :strict_output}}
  end

  def check_strict_output(_, _), do: :ok

  @doc false
  def check_strict_tools(%{supports_tools: true, strict_tools: true}, _), do: :ok
  def check_strict_tools(_, %{strict_tools: true}), do: {:error, {:unsupported, :strict_tools}}
  def check_strict_tools(_, _), do: :ok

  defp strict_shape?(%{supports_json_schema_output: true}, %{
         output_mode: :native,
         output_object: %{json_schema: schema},
         output_tools: []
       }),
       do: is_non_struct_map(schema)

  defp strict_shape?(%{supports_tools: true}, %{
         output_mode: :tool,
         output_tools: [_ | _] = tools,
         allow_text_output: false
       }),
       do: not List.improper?(tools)

  defp strict_shape?(_, _), do: false

  @doc false
  def check_request(profile, messages, params) do
    with :ok <- check_strict_output(profile, params),
         :ok <- check_strict_tools(profile, params),
         do: check_other_requirements(profile, messages, params)
  end

  defp check_other_requirements(%__MODULE__{supports_json_schema_output: supported}, _, %{
         output_mode: :native
       })
       when supported != true, do: {:error, {:unsupported, :native_output}}

  defp check_other_requirements(%__MODULE__{supports_tools: false}, _, params)
       when params.function_tools != [] or params.output_tools != [],
       do: {:error, {:unsupported, :tools}}

  defp check_other_requirements(
         %__MODULE__{supports_tools: supported} = profile,
         messages,
         params
       )
       when is_boolean(supported), do: check_images(profile, messages, params)

  defp check_other_requirements(_, _, _), do: {:error, :invalid_model_profile}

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
