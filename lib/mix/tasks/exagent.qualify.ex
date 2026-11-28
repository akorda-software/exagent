defmodule Mix.Tasks.Exagent.Qualify do
  use Mix.Task

  alias ExAgent.Mix.MachineOutput
  alias ExAgent.Qualification

  @shortdoc "Run protocol checks against a model endpoint"
  @moduledoc stability: :candidate
  @moduledoc """
  Run seven small checks with stock ReqLLM and the model's automatic ExAgent profile.

  **Stability — Candidate.**

      mix exagent.qualify --model openai:gpt-4o-mini
      mix exagent.qualify --model openai:gpt-4o-mini --base-url http://localhost:8080/v1 --json --yes

  The task asks before sending model requests. Use `--yes` to consent without a
  prompt. With `--base-url`, the task sends configured provider credentials
  to that endpoint. Use HTTPS for an endpoint outside loopback.

  The report identifies required failures, unsupported cases and optional usage
  evidence. It includes observed HTTP attempts and a conservative estimate at
  the installed catalogue's rates when an upper bound is available. A custom
  endpoint's price is unknown. JSON reports have schema version 1.
  The command exits nonzero if any required check fails.
  """

  @switches [
    model: [:string, :keep],
    base_url: [:string, :keep],
    json: [:boolean, :keep],
    yes: [:boolean, :keep]
  ]
  @moduledoc mix_switches: @switches

  @impl true
  def run([flag]) when flag in ["--help", "-h"], do: Mix.Task.run("help", ["exagent.qualify"])

  def run(args) do
    opts = options!(args)
    consent!(opts)

    result = if opts[:json], do: MachineOutput.run(fn _ -> qualify(opts) end), else: qualify(opts)

    case result do
      {:ok, report} ->
        print(report, opts[:json])
        if report.status == :fail, do: Mix.raise("Required model qualification checks failed.")

      {:error, :endpoint_override_unsupported} ->
        Mix.raise(
          "This provider derives its endpoint from account and region. Run without --base-url."
        )

      {:error, :model_configuration} ->
        Mix.raise(
          "Could not configure the selected model and endpoint. Check them with mix exagent.doctor."
        )
    end
  end

  defp qualify(opts) do
    Mix.Task.run("app.config", ["--no-compile"])

    case Application.ensure_all_started(:exagent) do
      {:ok, _} -> :ok
      {:error, {app, _}} -> Mix.raise("Could not start #{app} for qualification.")
    end

    Qualification.run(opts[:model], opts[:base_url])
  end

  defp options!(args) do
    {opts, rest, invalid} = OptionParser.parse(args, strict: @switches)
    model = opts[:model]

    unless rest == [] and invalid == [] and Keyword.keys(opts) == Enum.uniq(Keyword.keys(opts)) and
             is_binary(model) and Regex.match?(~r/\A[a-z][a-z0-9_-]*:[^\s[:cntrl:]]+\z/u, model) do
      Mix.raise("Usage: mix exagent.qualify --model P:ID [--base-url URL] [--json] [--yes]")
    end

    validate_base_url!(opts[:base_url])
    opts
  end

  defp validate_base_url!(nil), do: :ok

  defp validate_base_url!(url) do
    case URI.new(url) do
      {:ok, %URI{scheme: scheme, host: host, userinfo: nil, query: nil, fragment: nil}}
      when scheme in ["http", "https"] and is_binary(host) and host != "" ->
        if scheme == "http" and not loopback?(host),
          do: Mix.raise("--base-url requires HTTPS outside loopback.")

      _ ->
        Mix.raise("--base-url must be an HTTP(S) URL without credentials, query or fragment.")
    end
  end

  defp loopback?(host) do
    String.downcase(host, :ascii) == "localhost" or
      case :inet.parse_strict_address(String.to_charlist(host)) do
        {:ok, {127, _, _, _}} -> true
        {:ok, {0, 0, 0, 0, 0, 0, 0, 1}} -> true
        _ -> false
      end
  end

  defp consent!(opts) do
    unless opts[:yes] do
      %{requests: requests, output_tokens: tokens} = Qualification.limits()
      endpoint = opts[:base_url] || "the configured provider endpoint"

      credential_notice =
        if opts[:base_url],
          do: " The task will send any configured provider credential to this endpoint.",
          else: ""

      Mix.shell().error(
        "Send up to #{requests} model requests for #{opts[:model]} to #{endpoint} " <>
          "with up to #{tokens} output tokens per request? Provider charges may apply." <>
          credential_notice <> " [y/N]"
      )

      answer = IO.gets("")

      unless is_binary(answer) and String.downcase(String.trim(answer)) in ["y", "yes"],
        do: Mix.raise("Qualification declined. Pass --yes to consent without a prompt.")
    end
  end

  defp print(report, true), do: Mix.shell().info(Jason.encode!(report))

  defp print(report, _) do
    Mix.shell().info("#{report.model}  #{report.profile}  typed output #{report.output_mode}")

    for row <- report.cases do
      optional = if row.required or row.status == :not_applicable, do: "", else: " (optional)"

      Mix.shell().info(
        "[#{row.status}] #{row.id}#{optional}  #{row.requests} HTTP attempts  #{format_diagnostic(row.diagnostic)}"
      )
    end

    Mix.shell().info("Total HTTP attempts: #{report.requests} of at most #{report.request_limit}")

    case report.cost do
      %{upper_bound: nil} ->
        Mix.shell().info("Estimated cost upper bound: unknown")

      %{upper_bound: usd} ->
        Mix.shell().info("Estimated cost upper bound: USD #{usd} at catalogue rates")
    end
  end

  defp format_diagnostic(%{code: :invalid_tool_arguments}),
    do: "invalid_tool_arguments (required arguments envelope rejected)"

  defp format_diagnostic(%{code: :parallel_calls_collapsed}),
    do: "parallel_calls_collapsed (expected two calls in one response, observed one)"

  defp format_diagnostic(%{code: :http_error, http_status: status}), do: "HTTP #{status}"
  defp format_diagnostic(%{code: code}), do: to_string(code)
end
