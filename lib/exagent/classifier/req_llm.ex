defmodule ExAgent.Classifier.ReqLLM do
  @moduledoc stability: :candidate
  @moduledoc """
  A classifier over stock `ReqLLM.evaluate/4`. It sends one choice question
  and projects the decoded answer and the public usage fields. Use
  `ReqLLM.evaluation_models/0` to discover available models.

  **Stability — Candidate.**
  """
  @behaviour ExAgent.Classifier

  alias ExAgent.{CallTimeout, Options}
  alias ExAgent.Classifier.{Error, Result}
  alias ExAgent.Message.Usage
  alias ExAgent.Models.ReqLLM.ModelSpec

  @question "classification"
  @label "Classifier.ReqLLM"
  @keys [
    :api_key,
    :base_url,
    :evaluate_path,
    :receive_timeout,
    :provider_options,
    :req_http_options
  ]
  @derive {Inspect, only: [:identity]}
  @enforce_keys [:model, :identity, :options]
  defstruct @enforce_keys

  @opaque t :: %__MODULE__{}

  @doc """
  Build a stock Decisions adapter. Options are `:api_key`, `:base_url`,
  `:evaluate_path`, `:receive_timeout`, `:provider_options` and
  `:req_http_options`. The classifier controls total timeout. Requests use
  payload-free stock telemetry and disable retries and redirects.
  """
  @spec new(ReqLLM.model_input(), keyword()) :: t()
  def new(model, opts \\ []) do
    opts = Options.validate!(opts, @label, @keys)

    {model, opts} =
      case model do
        {provider, id, defaults} when is_atom(provider) and is_binary(id) ->
          defaults = Options.validate!(defaults, @label, @keys)
          {{provider, id}, Keyword.merge(defaults, opts)}

        _ ->
          {model, opts}
      end

    %__MODULE__{model: model, identity: model_identity!(model), options: request_options!(opts)}
  end

  @impl true
  def identity(adapter), do: adapter.identity

  @impl true
  def accounting_quality(_adapter), do: :normalized

  @impl true
  def classify(%__MODULE__{} = adapter, input, request) do
    question = %{type: :choice, instructions: request.instructions, criteria: request.labels}
    opts = Keyword.put(adapter.options, :total_timeout, request.timeout)

    case ReqLLM.evaluate(adapter.model, input, %{@question => question}, opts) do
      {:ok, %ReqLLM.Response{object: object} = response} ->
        parse_answer(object, usage(ReqLLM.Response.usage(response)))

      {:error, error} ->
        provider_error(error)
    end
  rescue
    error in [ReqLLM.Error.Invalid.Capability, ReqLLM.Error.Invalid.Parameter] ->
      provider_error(error)
  end

  defp model_identity!(model) do
    case ModelSpec.resolve(model) do
      {:ok, %LLMDB.Model{provider: provider, id: name, capabilities: %{evaluate: true}}} ->
        {Atom.to_string(provider), name}

      _ ->
        Options.invalid!(@label, :model, "a ReqLLM evaluation model")
    end
  end

  defp request_options!(opts) do
    for key <- [:api_key, :base_url, :evaluate_path], Keyword.has_key?(opts, key) do
      value = opts[key]

      Options.check!(
        is_binary(value) and value != "" and String.valid?(value),
        @label,
        key,
        "nonempty UTF-8"
      )
    end

    if Keyword.has_key?(opts, :receive_timeout) do
      timeout = opts[:receive_timeout]

      Options.check!(
        is_integer(timeout) and timeout > 0,
        @label,
        :receive_timeout,
        "a positive timeout"
      )

      CallTimeout.validate!(timeout)
    end

    if Keyword.has_key?(opts, :provider_options) do
      value = opts[:provider_options]

      Options.check!(
        (is_map(value) and not is_struct(value)) or unique_keyword?(value),
        @label,
        :provider_options,
        "a map or a keyword list with unique keys"
      )
    end

    http = Keyword.get(opts, :req_http_options, [])

    Options.check!(
      unique_keyword?(http),
      @label,
      :req_http_options,
      "a keyword list with unique keys"
    )

    opts
    |> Keyword.put(:req_http_options, Keyword.merge(http, retry: false, redirect: false))
    |> Keyword.put(:telemetry, payloads: :none)
    |> Keyword.put(:max_retries, 0)
  end

  defp unique_keyword?(opts),
    do: Keyword.keyword?(opts) and Keyword.keys(opts) == Enum.uniq(Keyword.keys(opts))

  defp parse_answer(%{@question => %{"type" => "choice", "choice" => label} = answer}, usage),
    do: {:ok, %Result{label: label, confidence: answer["confidence"], usage: usage}}

  defp parse_answer(%{@question => %{"type" => "refusal"}}, usage), do: error(:refused, usage)
  defp parse_answer(_, usage), do: error(:invalid_response, usage)

  # Presence flags travel on the stock public map. Step.Usage may supply
  # default zeros for missing counters, so a zero needs a true presence flag.
  defp usage(public) when is_map(public) do
    flags = public[:usage_reported] || %{}

    counts = %{
      input: evidenced(public[:input_tokens], flags[:input]),
      output: evidenced(public[:output_tokens], flags[:output]),
      cached_tokens: evidenced(public[:cached_tokens], flags[:cache_read]),
      cache_creation_tokens: evidenced(public[:cache_creation_tokens], flags[:cache_write]),
      reasoning_tokens: evidenced(public[:reasoning_tokens], flags[:reasoning]),
      input_includes_cached: public[:input_includes_cached],
      add_reasoning_to_cost: public[:add_reasoning_to_cost]
    }

    usage = Usage.normalized(counts)
    currency = get_in(public, [:cost, :currency]) || "USD"
    cents = public |> Usage.normalized(currency) |> Usage.estimated_cost()
    complete? = Usage.complete?(usage) or is_map(public[:provider_cost])

    if is_number(cents) and (cents > 0 or complete?),
      do: Usage.with_cost(usage, cents, "req_llm", complete?),
      else: usage
  end

  defp usage(_), do: Usage.normalized(%{})

  defp evidenced(n, true) when is_integer(n) and n >= 0, do: n
  defp evidenced(n, nil) when is_integer(n) and n > 0, do: n
  defp evidenced(_, _), do: nil

  defp provider_error(%ReqLLM.Error.API.Request{status: status}), do: status_error(status)
  defp provider_error(%ReqLLM.Error.API.Response{status: status}), do: status_error(status)
  defp provider_error(%ReqLLM.Error.Invalid.Capability{}), do: error(:unsupported_model)
  defp provider_error(%ReqLLM.Error.Invalid.Parameter{}), do: error(:invalid_provider_options)
  defp provider_error(_), do: status_error(nil)

  defp status_error(status) when status in 200..299, do: error(:invalid_response, usage(nil))

  defp status_error(status) when status in 400..499 and status != 408,
    do: error(:provider_rejected, usage(nil))

  defp status_error(_), do: error(:result_unconfirmed, usage(nil))
  defp error(reason, usage \\ nil), do: {:error, %Error{reason: reason, usage: usage}}
end
