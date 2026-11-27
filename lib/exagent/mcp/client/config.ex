defmodule ExAgent.MCP.Client.Config do
  @moduledoc false

  alias ExAgent.MCP.{Protocol, Snapshot}

  alias ExAgent.MCP.Client.Stdio
  alias ExAgent.MCP.StreamableHTTP, as: HTTP

  import ExAgent.CallTimeout, only: [is_finite_timeout: 1]

  @defaults %{timeout: 5_000, max_pending: 128, max_frame_bytes: 8_388_608}
  @common_options ~w(name transport timeout max_pending max_frame_bytes continuation_binding image_tools trace pinned on_drift connect_on_start)a
  @stdio_options @common_options ++ ~w(command args env environment_policy cd)a
  @stdio_required [:command]
  @http_required [:url, :finch]
  @http_provider_required [:url]

  def defaults, do: @defaults

  def validated_options do
    [
      stdio: {@stdio_options, @stdio_required},
      streamable_http: {{@common_options, HTTP}, @http_required},
      streamable_http_with_headers_provider: {{@common_options, HTTP}, @http_provider_required}
    ]
  end

  # Each transport accepts its own options; one of the other transport is
  # rejected like an unknown one, before any process or connection starts.
  def options!(opts) do
    unless Keyword.keyword?(opts),
      do: raise(ArgumentError, "MCP.Client options must be a keyword list")

    case Keyword.get(opts, :transport) do
      :streamable_http ->
        allowed = @common_options ++ HTTP.option_keys()

        required =
          if Keyword.has_key?(opts, :headers_provider),
            do: @http_provider_required,
            else: @http_required

        ExAgent.Options.validate!(opts, "MCP.Client (streamable_http)", allowed, required)

      nil ->
        required = if Keyword.has_key?(opts, :pinned), do: [], else: @stdio_required
        ExAgent.Options.validate!(opts, "MCP.Client (stdio)", @stdio_options, required)

      {send_fun, _ref} when is_function(send_fun, 2) ->
        ExAgent.Options.validate!(opts, "MCP.Client (stdio)", @stdio_options)

      _ ->
        ExAgent.Options.invalid!(
          "MCP.Client",
          :transport,
          "nil (stdio), :streamable_http or a {send_fun, ref} test seam"
        )
    end
  end

  def pin_options!(opts) do
    policy = Keyword.get(opts, :on_drift, :reject)
    connect_on_start = Keyword.get(opts, :connect_on_start, false)

    ExAgent.Options.check!(
      policy in [:reject, :serve_pinned] and
        (Keyword.has_key?(opts, :pinned) or not Keyword.has_key?(opts, :on_drift)),
      "MCP.Client",
      :on_drift,
      ":reject or :serve_pinned with :pinned"
    )

    ExAgent.Options.check!(
      is_boolean(connect_on_start) and
        (not connect_on_start or Keyword.has_key?(opts, :pinned)),
      "MCP.Client",
      :connect_on_start,
      "a boolean (true requires :pinned)"
    )

    case Keyword.fetch(opts, :pinned) do
      :error ->
        {opts, nil}

      {:ok, bytes} ->
        snapshot =
          case Snapshot.decode(bytes) do
            {:ok, snapshot} ->
              snapshot

            {:error, _} ->
              ExAgent.Options.invalid!("MCP.Client", :pinned, "verified MCP lock JSON")
          end

        opts = pin_transport!(opts[:transport], opts, snapshot["revision"], snapshot["tasks"])

        {opts,
         %{
           bytes: bytes,
           snapshot: snapshot,
           names: MapSet.new(snapshot["tools"], & &1["name"]),
           policy: policy,
           blocked: MapSet.new(),
           diagnostic: nil,
           check: nil,
           scope: nil
         }}
    end
  end

  defp pin_transport!(:streamable_http, opts, revision, tasks?) do
    for {key, pinned} <- [protocol_version: revision, tasks: tasks?] do
      ExAgent.Options.check!(
        Keyword.get(opts, key, pinned) === pinned,
        "MCP.Client",
        key,
        "the value in :pinned"
      )
    end

    Keyword.merge(opts, protocol_version: revision, tasks: tasks?)
  end

  defp pin_transport!(_transport, opts, revision, _tasks?) do
    if opts[:transport] || Keyword.has_key?(opts, :command) || opts[:continuation_binding] do
      ExAgent.Options.check!(
        revision in Protocol.stdio_protocol_versions(),
        "MCP.Client",
        :pinned,
        "an MCP lock with a supported stdio revision"
      )
    end

    case opts[:continuation_binding] do
      %{protocol_version: version} when version != revision ->
        ExAgent.Options.invalid!("MCP.Client", :continuation_binding, "the revision in :pinned")

      _ ->
        opts
    end
  end

  # Option values, checked in the caller like the keys. init/1 repeats the same
  # checks for a process started without start_link/1.
  def values!(opts) do
    names = Keyword.get(opts, :image_tools, [])

    ExAgent.Options.check!(
      is_boolean(Keyword.get(opts, :trace, false)),
      "MCP.Client",
      :trace,
      "a boolean"
    )

    ExAgent.Options.check!(
      is_list(names) and not List.improper?(names) and
        Enum.all?(names, &(is_binary(&1) and &1 != "")),
      "MCP.Client",
      :image_tools,
      "a list of tool names"
    )

    result =
      with {:ok, _} <- request_timeout(opts),
           {:ok, _} <- positive_option(opts, :max_pending, @defaults.max_pending),
           {:ok, _} <- positive_option(opts, :max_frame_bytes, @defaults.max_frame_bytes),
           :ok <- transport_values(opts),
           {:ok, _} <- ExAgent.MCP.Binding.from_options(opts),
           do: :ok

    case result do
      :ok ->
        :ok

      {:error, :invalid_mcp_continuation_binding} ->
        ExAgent.Options.invalid!("MCP.Client", :continuation_binding, expectation(:binding))

      {:error, {:invalid_option, key}} ->
        ExAgent.Options.invalid!("MCP.Client", key, expectation(key))
    end
  end

  defp transport_values(opts) do
    case opts[:transport] do
      :streamable_http ->
        with {:ok, _} <- HTTP.config(opts), do: :ok

      nil ->
        Stdio.validate_options(opts)

      _ ->
        :ok
    end
  end

  defp expectation(key) when key in [:timeout, :control_timeout],
    do: "an integer from 1 to 4294967295"

  defp expectation(:command), do: "an executable path (non-empty binary or charlist, no NUL)"

  defp expectation(:cd), do: "a directory path (binary or charlist, no NUL), nil or false"

  defp expectation(:args), do: "a list of binaries or charlists without NUL"

  defp expectation(:env), do: "a list of {name, value} pairs; value a string, charlist or false"

  defp expectation(:environment_policy), do: ":isolated or :inherit"

  defp expectation(:url),
    do: "an http(s) URL of at most 8192 bytes without userinfo or fragment"

  defp expectation(:finch),
    do: "the name of an application-owned Finch pool, without :headers_provider"

  defp expectation(:protocol_version), do: Enum.join(Protocol.http_protocol_versions(), ", ")

  defp expectation(:tasks), do: "a boolean"

  defp expectation(:headers),
    do:
      "a list of {name, value} binaries that fits :max_header_bytes, without reserved headers or :headers_provider"

  defp expectation(:headers_provider), do: "a function of arity 1"

  defp expectation(:binding),
    do:
      ~s(%{endpoint: reference, principal: reference}, each %{"id" => id, "version" => v}; ) <>
        ~s(stdio may add protocol_version: "2025-06-18", "2025-03-26" or "2024-11-05"; ) <>
        "HTTP also needs a URL without userinfo, query or fragment"

  defp expectation(_), do: "a positive integer"

  def request_timeout(opts) do
    case Keyword.get(opts, :timeout, @defaults.timeout) do
      ms when is_finite_timeout(ms) and ms > 0 -> {:ok, ms}
      _ -> {:error, {:invalid_option, :timeout}}
    end
  end

  def positive_option(opts, key, default) do
    case Keyword.get(opts, key, default) do
      value when is_integer(value) and value > 0 -> {:ok, value}
      _ -> {:error, {:invalid_option, key}}
    end
  end
end
