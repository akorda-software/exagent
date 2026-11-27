defmodule ExAgent.Classifier.NxServing do
  @moduledoc stability: :candidate
  @moduledoc """
  Classify with a host-owned Nx serving. A registered name uses the serving's
  batching and distribution. An inline serving runs in the classifier's
  deadline-bound task. The host includes the optional `:nx` dependency
  and owns the serving's lifecycle.

  Each call yields one label. If the classifier times out after dispatch,
  it returns `:result_unconfirmed`. A serving process can finish its batch
  after the caller's deadline.

  **Stability — Candidate.**
  """
  @behaviour ExAgent.Classifier

  alias ExAgent.Options
  alias ExAgent.Classifier.{Error, Result}
  alias ExAgent.Message.Usage

  @label "Classifier.NxServing"
  @derive {Inspect, only: [:name]}
  @enforce_keys [:target, :name, :decode]
  defstruct @enforce_keys

  @type target :: atom() | {:local | :distributed, atom()} | struct()
  @opaque t :: %__MODULE__{}

  @doc """
  Accept a serving struct, a registered atom, or `{:local, name}` or
  `{:distributed, name}`. Set an optional `:name` for usage attribution.
  The optional unary `:decode` function projects the serving's return into
  a declared label string or a `{label, confidence}` tuple, with confidence
  in `0..1` or `nil`. The default decoder takes the serving's result as-is.
  This adapter reports unknown usage.

  Raises `ArgumentError` if the optional Nx dependency is missing.
  """
  @spec new(target(), keyword()) :: t()
  def new(target, opts \\ []) do
    name = name(target)
    opts = Options.validate!(opts, @label, name: name, decode: &Function.identity/1)
    Options.check!(not is_nil(name), @label, :target, "an Nx serving or registered name")
    name = opts[:name]

    Options.check!(
      is_binary(name) and byte_size(name) in 1..256 and String.valid?(name),
      @label,
      :name,
      "1 to 256 bytes of UTF-8"
    )

    Options.check!(is_function(opts[:decode], 1), @label, :decode, "a one-argument decoder")

    unless Code.ensure_loaded?(Nx.Serving) do
      raise ArgumentError,
            ~s(Classifier.NxServing requires the optional dependency {:nx, "~> 0.5 or ~> 1.0"}. Add it to your application's deps.)
    end

    %__MODULE__{target: target, name: name, decode: opts[:decode]}
  end

  @impl true
  def identity(adapter), do: {"nx", adapter.name}

  @impl true
  def classify(adapter, input, _request) do
    if Code.ensure_loaded?(Nx.Serving) do
      adapter.target
      |> run(input)
      |> adapter.decode.()
      |> result()
    else
      {:error, %Error{reason: :unavailable}}
    end
  end

  defp run(%{__struct__: Nx.Serving} = serving, input),
    do: apply(Nx.Serving, :run, [serving, input])

  defp run(name, input), do: apply(Nx.Serving, :batched_run, [name, input])

  defp result({label, confidence}),
    do: {:ok, %Result{label: label, confidence: confidence, usage: Usage.qualify(nil)}}

  defp result(label), do: result({label, nil})

  defp name(%{__struct__: Nx.Serving}), do: "serving"
  defp name({kind, name}) when kind in [:local, :distributed] and is_atom(name), do: name(name)
  defp name(name) when is_atom(name) and name not in [nil, true, false], do: Atom.to_string(name)
  defp name(_), do: nil
end
