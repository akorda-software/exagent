defmodule ExAgent.Sandbox do
  @moduledoc stability: :candidate
  @moduledoc """
  Opt-in tools for isolated execution in a host-provided sandbox.

  **Stability — Candidate.**

  Bind a sandbox to an authenticated scope when constructing the agent.
  Generated tools use ordinary permissions, approval, result validation and
  retention. The model supplies code or an operation reference. The host
  chooses the backend, mounts, limits and optional background job store.
  Isolation is the backend's responsibility. Dispatch is single-use while
  the backend retains the reservation or receipt. Generated tools assign
  each new operation its own ID.
  """

  alias ExAgent.{Options, Tool}
  alias ExAgent.Continuation.Record
  alias ExAgent.Sandbox.{Backend, Binding, Tools}
  alias ExAgent.Tool.Content

  @enforce_keys [:backend, :scope, :policy, :target_hash]
  @derive {Inspect, only: []}
  defstruct @enforce_keys

  @opaque t :: %__MODULE__{
            backend: {module(), term()},
            scope: String.t(),
            policy: Backend.policy(),
            target_hash: String.t()
          }

  @type operation_id :: String.t()
  @type operation_error ::
          :invalid_operation_id
          | :invalid_code
          | :invalid_mount
          | :unavailable
          | :busy
          | :not_found
          | :capture_unavailable
          | {:operation_exists | :unavailable | :result_unconfirmed, operation_id()}

  @max_code_bytes 65_536
  @limits [
    cpu_millicores: {500, 10..4_000},
    memory_bytes: {134_217_728, 16_777_216..4_294_967_296},
    time_ms: {10_000, 10..900_000},
    processes: {32, 2..256},
    output_bytes: {16_384, 1..65_536},
    capture_bytes: {262_144, 1..524_288},
    scratch_bytes: {16_777_216, 1_048_576..134_217_728}
  ]

  @doc """
  Bind a `{backend_module, config}` to a nonempty `:scope` and a versioned
  `:identity` (string-keyed `%{"id" => id, "version" => version}`). Change the
  version when the executor behind that identity changes. Construction does
  no backend IO.

  `:mounts` defaults to `[]`. Each pair is an absolute host path and a
  unique destination of the form `/inputs/name`. All mounts are read-only.
  `:network` accepts `:none` (the default).

  `:limits` is a keyword list. Defaults are 500 CPU millicores, 128 MiB of
  memory, 10,000 ms, 32 processes, 16 KiB of text, 256 KiB per capture and
  16 MiB of scratch space. The keys are `:cpu_millicores`, `:memory_bytes`,
  `:time_ms`, `:processes`, `:output_bytes`, `:capture_bytes` and
  `:scratch_bytes`.
  """
  @spec new(keyword()) :: t()
  def new(opts) do
    label = "Sandbox"

    opts =
      Options.validate!(
        opts,
        label,
        [:backend, :scope, :identity, mounts: [], network: :none, limits: []],
        [:backend, :scope, :identity]
      )

    {module, _} = backend = backend!(opts[:backend])
    scope = opts[:scope]
    Options.check!(Record.text?(scope), label, :scope, "1..512 UTF-8 bytes")
    Options.check!(Record.reference?(opts[:identity]), label, :identity, "a versioned reference")
    Options.check!(opts[:network] == :none, label, :network, ":none")

    mounts = mounts!(opts[:mounts])
    defaults = Enum.map(@limits, fn {key, {value, _}} -> {key, value} end)
    limits = Options.validate!(opts[:limits], "Sandbox.limits", defaults)

    for {key, {_, range}} <- @limits do
      Options.check!(
        is_integer(limits[key]) and limits[key] in range,
        "Sandbox.limits",
        key,
        "#{range.first}..#{range.last}"
      )
    end

    limits = Map.new(limits)
    policy = %{mounts: mounts, network: :none, limits: limits}

    # Persisted Sandbox bindings use the original JSON key in their policy hash.
    {cpu, canonical_limits} = Map.pop!(limits, :cpu_millicores)

    {:ok, hash} =
      Record.digest([
        opts[:identity],
        scope,
        Atom.to_string(module),
        Enum.map(mounts, &Tuple.to_list/1),
        Map.put(canonical_limits, :cpu_millis, cpu),
        "none"
      ])

    %__MODULE__{
      backend: backend,
      scope: :binary.copy(scope),
      policy: policy,
      target_hash: hash
    }
  end

  @doc """
  Build `sandbox_execute` and `sandbox_read`. Code execution requires approval
  even with an allow rule. Supply an ExAgent model struct as `:model` to include
  `sandbox_capture` when its profile accepts image tool results. Capture also
  checks the active profile before fetching an image.

  The read and capture tools return a bounded `:tool_error` when the sandbox
  is unavailable or reports that the queried execution is unconfirmed.

  With `:jobs`, also build `sandbox_start` using a Jobs process dedicated to
  this same scope. Its operation ID doubles as the job ID.
  """
  @spec tools(t(), keyword()) :: [Tool.t()]
  def tools(%__MODULE__{} = sandbox, opts \\ []), do: Tools.build(sandbox, opts)

  @doc "Generate a fresh operation ID for a host call to `execute/3`."
  @spec new_id() :: operation_id()
  def new_id, do: "tool-" <> Base.encode16(:crypto.strong_rand_bytes(32), case: :lower)

  @doc """
  Execute approved code under a single operation ID. This host entry point
  assumes the caller has authorized both scope and code. Use `new_id/0` for
  each operation. A continuation supplies its effect ID for the first dispatch.

  `{:error, {:operation_exists, id}}` reports an existing reservation.
  `{:error, {:result_unconfirmed, id}}` means the backend could not confirm
  a mutation or its receipt. Reconcile both by reading the original ID.
  Local records can disappear on destruction, eviction, expiry or restart.
  """
  @spec execute(t(), operation_id(), String.t()) ::
          {:ok, Backend.receipt()} | {:error, operation_error()}
  def execute(%__MODULE__{} = sandbox, id, code) do
    with {:ok, operation} <- operation(sandbox, id),
         :ok <- check_code(code),
         :ok <- mutate(sandbox, :create, operation, sandbox.policy) do
      case mutate(sandbox, :execute, operation, :binary.copy(code)) do
        {:ok, receipt} ->
          if valid_receipt?(receipt, id), do: {:ok, receipt}, else: unconfirmed(id)

        other ->
          other
      end
    end
  end

  @doc """
  Read a confirmed execution receipt and its bounded transcript in this scope.
  The JSON receipt is the returned map with `"text"` removed.
  `{:error, {:unavailable, id}}` means the read could not obtain a valid
  response. `{:error, {:result_unconfirmed, id}}` reports a retained operation
  with an uncertain outcome. Either error or a missing record leaves
  reconciliation open.
  """
  @spec read(t(), operation_id()) :: {:ok, map()} | {:error, operation_error()}
  def read(%__MODULE__{} = sandbox, id) do
    with {:ok, operation} <- operation(sandbox, id) do
      case access(sandbox, :read, [operation]) do
        {:ok, receipt, text} ->
          if valid_receipt?(receipt, id) and bounded_text?(text, sandbox) do
            {:ok, Map.put(receipt, "text", :binary.copy(text))}
          else
            {:error, {:unavailable, id}}
          end

        other ->
          read_error(other, id)
      end
    end
  end

  @doc """
  Read one bounded, typed PNG, JPEG or WebP capture in this scope.
  Uses the same read acknowledgements as `read/2`.
  """
  @spec capture(t(), operation_id()) :: {:ok, Content.t()} | {:error, operation_error()}
  def capture(%__MODULE__{} = sandbox, id) do
    with {:ok, operation} <- operation(sandbox, id) do
      case access(sandbox, :capture, [operation]) do
        {:ok, {mime, bytes}} ->
          capture_content(mime, bytes, sandbox.policy.limits.capture_bytes)

        other ->
          read_error(other, id)
      end
    end
  end

  @doc """
  Release an operation and its retained data as the authorized host.
  A lost acknowledgement returns `{:error, {:result_unconfirmed, id}}`.
  """
  @spec destroy(t(), operation_id()) :: :ok | {:error, operation_error()}
  def destroy(%__MODULE__{} = sandbox, id) do
    with {:ok, operation} <- operation(sandbox, id),
         do: mutate(sandbox, :destroy, operation)
  end

  @doc false
  def check_code(code) do
    if is_binary(code) and byte_size(code) in 1..@max_code_bytes and String.valid?(code),
      do: :ok,
      else: {:error, :invalid_code}
  end

  @doc false
  def max_code_bytes, do: @max_code_bytes

  @doc false
  def valid_receipt?(receipt, id) do
    Record.exact?(receipt, ~w(operation_id status exit_code truncated)) and
      receipt["operation_id"] === id and is_boolean(receipt["truncated"]) and
      case receipt["status"] do
        "exited" -> receipt["exit_code"] in 0..255 and is_integer(receipt["exit_code"])
        "timed_out" -> is_nil(receipt["exit_code"])
        "output_limit" -> is_nil(receipt["exit_code"]) and receipt["truncated"] === true
        _ -> false
      end
  end

  defp bounded_text?(text, sandbox),
    do:
      is_binary(text) and byte_size(text) <= sandbox.policy.limits.output_bytes and
        String.valid?(text)

  defp capture_content(mime, bytes, limit)
       when mime in ~w(image/png image/jpeg image/webp) and is_binary(bytes) and
              byte_size(bytes) <= limit do
    content = %Content{
      parts: [%{"type" => "image", "media_type" => mime, "data" => Base.encode64(bytes)}]
    }

    case Content.validate(content) do
      {:ok, _} = ok -> ok
      {:error, _} -> {:error, :capture_unavailable}
    end
  end

  defp capture_content(_, _, _), do: {:error, :capture_unavailable}

  defp backend!({module, _} = backend) when is_atom(module) do
    callbacks = Backend.behaviour_info(:callbacks)

    if Code.ensure_loaded?(module) and Enum.all?(callbacks, &exported?(module, &1)),
      do: backend,
      else: invalid_backend!()
  end

  defp backend!(_), do: invalid_backend!()

  @spec invalid_backend!() :: no_return()
  defp invalid_backend!, do: Options.invalid!("Sandbox", :backend, "a Sandbox.Backend and config")

  defp exported?(module, {name, arity}), do: function_exported?(module, name, arity)

  defp mounts!(mounts) do
    Options.check!(
      is_list(mounts) and length(mounts) <= 16 and Enum.all?(mounts, &mount?/1) and
        Enum.uniq_by(mounts, &elem(&1, 1)) == mounts,
      "Sandbox",
      :mounts,
      "up to 16 absolute source paths and unique /inputs/name destinations"
    )

    Enum.sort_by(mounts, &elem(&1, 1))
  end

  defp mount?({"/" <> source, "/inputs/" <> destination}) do
    byte_size(source) in 1..4095 and String.valid?(source) and
      not String.contains?(source, [<<0>>, ",", "\n", "\r", "\""]) and
      Regex.match?(~r/\A[A-Za-z0-9_-][A-Za-z0-9_.-]{0,63}\z/, destination)
  end

  defp mount?(_), do: false

  defp operation(sandbox, id) do
    if Binding.operation_id?(id),
      do: {:ok, %{scope: sandbox.scope, id: id}},
      else: {:error, :invalid_operation_id}
  end

  defp mutate(sandbox, verb, operation, extra \\ :none) do
    args = if extra == :none, do: [operation], else: [operation, extra]

    case access(sandbox, verb, args) do
      :ok when verb in [:create, :destroy] ->
        :ok

      {:ok, _} = receipt when verb == :execute ->
        receipt

      {:error, :operation_exists} when verb == :create ->
        {:error, {:operation_exists, operation.id}}

      {:error, reason} when reason in [:busy, :unavailable, :not_found, :invalid_mount] ->
        {:error, reason}

      _ ->
        unconfirmed(operation.id)
    end
  end

  defp read_error({:unknown, :result_unconfirmed}, id), do: unconfirmed(id)

  defp read_error({:error, reason}, _id)
       when reason in [:busy, :not_found, :invalid_mount, :capture_unavailable],
       do: {:error, reason}

  defp read_error(_, id), do: {:error, {:unavailable, id}}

  defp unconfirmed(id), do: {:error, {:result_unconfirmed, id}}

  defp access(%{backend: {module, config}}, verb, args) do
    apply(module, verb, [config | args])
  catch
    _, _ -> :backend_call_failed
  end
end
