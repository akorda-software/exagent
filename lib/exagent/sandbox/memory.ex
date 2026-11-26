defmodule ExAgent.Sandbox.Memory do
  @moduledoc stability: :candidate
  @moduledoc """
  In-memory Sandbox backend for deterministic tests. It calls a trusted host
  function with the operation, code and policy. It never evaluates code.

  **Stability — Candidate.**

  Provide `:run`, a function of arity three. It returns
  `{:ok, %{status: "exited", exit_code: 0, text: "output", truncated: false}}`
  with an optional `:capture` pair of MIME type and raw bytes, or
  `{:unknown, :result_unconfirmed}`. Use `"timed_out"` or `"output_limit"`
  with a nil exit code for a confirmed stop. Test callbacks run in the VM and
  should return promptly. This backend bounds retained text and images.
  """
  @behaviour ExAgent.Sandbox.Backend

  alias ExAgent.Options
  alias ExAgent.Sandbox.Local

  @doc """
  Start the test backend. Shared local adapter options are `:name`,
  `:max_running` (default 4), `:max_retained` (default 64) and
  `:retention_ms` (default ten minutes).
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    opts = Options.validate!(opts, "Sandbox.Memory", [:run | Local.options()], [:run])

    Options.check!(
      is_function(opts[:run], 3),
      "Sandbox.Memory",
      :run,
      "a function of arity three"
    )

    Local.start_link(opts[:run], Keyword.delete(opts, :run))
  end

  @doc false
  def child_spec(opts), do: %{id: __MODULE__, start: {__MODULE__, :start_link, [opts]}}

  @impl true
  defdelegate create(server, operation, policy), to: Local
  @impl true
  defdelegate execute(server, operation, code), to: Local
  @impl true
  defdelegate read(server, operation), to: Local
  @impl true
  defdelegate capture(server, operation), to: Local
  @impl true
  defdelegate destroy(server, operation), to: Local
end
