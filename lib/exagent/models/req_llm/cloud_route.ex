defmodule ExAgent.Models.ReqLLM.CloudRoute do
  @moduledoc false

  alias ExAgent.Options
  alias ExAgent.Message.Continuation
  alias ReqLLM.Providers.{AmazonBedrock, Azure}

  @azure_openai_prefixes ~w(gpt codex o1 o3 o4)

  # Azure recognizes both catalogue wire shapes. Its older OpenAI models have
  # no wire declared and use the stock OpenAI Chat formatter.
  def wire(%{provider: :azure} = resolved, _) do
    if String.starts_with?(api_model(resolved), @azure_openai_prefixes),
      do: azure_wire(resolved),
      else: :unqualified
  end

  # Vertex selects its formatter by API model id first, then catalogue family.
  def wire(%{provider: :google_vertex} = resolved, _) do
    name = api_model(resolved)
    extra = resolved.extra || %{}
    family = extra[:family] || extra["family"] || ""

    cond do
      String.starts_with?(name, "gemini-") -> "gemini"
      String.starts_with?(name, "claude-") -> "anthropic_messages"
      String.starts_with?(name, ["mistral-", "codestral"]) -> nil
      is_binary(family) and String.starts_with?(family, "gemini") -> "gemini"
      is_binary(family) and String.starts_with?(family, "claude") -> "anthropic_messages"
      true -> nil
    end
  end

  # The stock callback normalizes inference profile prefixes for family lookup.
  def wire(%{provider: :amazon_bedrock, capabilities: %{tools: %{enabled: true}}} = resolved, _) do
    if String.starts_with?(
         AmazonBedrock.normalize_model_id(api_model(resolved)),
         "anthropic.claude-"
       ),
       do: "anthropic_messages"
  end

  def wire(%{provider: :amazon_bedrock}, _), do: nil

  def wire(_, declared), do: declared

  defp azure_wire(resolved) do
    extra = resolved.extra || %{}

    get_in(extra, [:wire, :protocol]) || get_in(extra, ["wire", "protocol"]) ||
      extra[:wire_protocol] || extra["wire_protocol"]
  end

  defp api_model(resolved), do: resolved.provider_model_id || resolved.id

  def azure_endpoint(model, resolved) do
    config = Application.get_env(:req_llm, :azure, [])

    model.base_url || resolved.base_url || config[:base_url] ||
      System.get_env("AZURE_OPENAI_BASE_URL") || System.get_env("AZURE_BASE_URL")
  end

  def azure_environment_key do
    Application.get_env(:req_llm, :azure_api_key) ||
      System.get_env("AZURE_OPENAI_API_KEY") || System.get_env("AZURE_API_KEY")
  end

  def bedrock_environment_key do
    Application.get_env(:req_llm, :amazon_bedrock_api_key) ||
      System.get_env("AWS_BEARER_TOKEN_BEDROCK")
  end

  def validate_bedrock_region!(model, %{provider: :amazon_bedrock}, label) do
    Options.check!(
      valid_region?(bedrock_region(model, false)),
      label,
      :region,
      "a Bedrock region in provider_options: [region: ...]"
    )
  end

  def validate_bedrock_region!(_, _, _), do: :ok

  def bedrock_invoke_route!(model, resolved) do
    region = bedrock_region!(model)
    api_model_id = api_model(resolved)
    path_segment!(api_model_id, :model)

    # Stock derives the transport URL. Keep the full runtime path as the identity.
    %{
      endpoint: "https://bedrock-runtime.#{region}.amazonaws.com/model/#{api_model_id}",
      base_url: nil,
      provider_options: [region: region, use_converse: false],
      identity: nil
    }
  end

  defp bedrock_region!(model) do
    region = bedrock_region(model, model.credentials == :environment)
    unless valid_region?(region), do: fail!({:invalid_option, :region})
    region
  end

  defp bedrock_region(%{api_key: key, provider_options: opts}, environment?) do
    Keyword.get_lazy(opts, :region, fn ->
      cond do
        is_binary(key) and key != "" -> nil
        environment? -> System.get_env("AWS_REGION") || "us-east-1"
        true -> "us-east-1"
      end
    end)
  end

  # Keep the resolved routing options and their persisted identity together so
  # a request uses the same destination its continuation records.
  def options!(%{profile: profile, provider_options: opts}, %{provider: :azure} = resolved, url)
      when profile in [:chat_tools_v1, :openai_responses_v1] do
    if is_nil(url), do: fail!(:invalid_base_url)

    deployment = Keyword.get(opts, :deployment, resolved.id)
    version = opts[:api_version]
    api_model_id = api_model(resolved)
    path_segment!(deployment, :deployment)
    path_segment!(api_model_id, :model)

    if Keyword.has_key?(opts, :api_version) do
      path_segment!(version, :api_version)
      if Azure.uses_v1_ga_format?(url), do: fail!({:unsupported_options, :api_version})
    end

    if profile == :openai_responses_v1 and deployment != api_model_id and
         not (Azure.uses_v1_ga_format?(url) or Azure.uses_foundry_format?(url)) do
      fail!({:unsupported_options, :deployment})
    end

    identity = %{
      "deployment" => deployment,
      "api_version" => version,
      "api_model" => api_model_id
    }

    {Keyword.put(opts, :deployment, deployment), identity}
  end

  def options!(
        %{profile: profile, provider_options: opts},
        %{provider: :google_vertex} = model,
        _
      )
      when profile in [:gemini_v1, :anthropic_messages_v1] do
    config = Application.get_env(:req_llm, :google_vertex, [])

    project =
      Keyword.get_lazy(opts, :project_id, fn ->
        present(config_value(config, :project_id)) ||
          present(System.get_env("GOOGLE_CLOUD_PROJECT"))
      end)

    region =
      Keyword.get_lazy(opts, :region, fn ->
        present(config_value(config, :region)) || present(System.get_env("GOOGLE_CLOUD_REGION")) ||
          "global"
      end)

    api_model_id = api_model(model)
    path_segment!(project, :project_id)

    unless valid_region?(region), do: fail!({:invalid_option, :region})

    path_segment!(api_model_id, :model)

    {Keyword.merge(opts, project_id: project, region: region),
     %{"project_id" => project, "region" => region, "api_model" => api_model_id}}
  end

  def options!(%{profile: :text_v1} = model, %{provider: :amazon_bedrock}, _),
    do: {Keyword.put(model.provider_options, :region, bedrock_region!(model)), nil}

  def options!(model, _resolved, _url), do: {model.provider_options, nil}

  defp config_value(config, key) when is_list(config), do: config[key]
  defp config_value(config, key) when is_map(config), do: config[key] || config[to_string(key)]
  defp config_value(_config, _key), do: nil

  defp present(value) when is_binary(value) and value != "", do: value
  defp present(_), do: nil

  defp valid_region?(region),
    do: is_binary(region) and Regex.match?(~r/\A[a-z0-9][a-z0-9-]{0,62}\z/, region)

  defp path_segment!(value, key) do
    unless Continuation.route_segment?(value),
      do: fail!({:invalid_option, key})
  end

  defp fail!(reason), do: throw({:req_llm_adapter, reason})
end
