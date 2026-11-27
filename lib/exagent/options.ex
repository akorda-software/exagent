defmodule ExAgent.Options do
  @moduledoc false
  # The single configuration boundary of ExAgent constructors and calls.
  #
  # Options are a keyword list with known, unique keys and every required key
  # present. Anything else (a map, a stream, an improper list) is rejected.
  # Every failure is an `ArgumentError` whose message names the offending keys
  # and never their values, which can hold credentials or private policies:
  #
  #     <label> options must be a keyword list
  #     unknown or duplicate <label> options: [:a, :b]
  #     missing required <label> options: [:a]
  #     invalid <label> option :a: expected <expectation>

  @doc false
  @spec validate!(term(), String.t(), [atom() | {atom(), term()}], [atom()], String.t()) ::
          keyword()
  def validate!(opts, label, allowed, required \\ [], missing_hint \\ "") do
    unless Keyword.keyword?(opts),
      do: raise(ArgumentError, "#{label} options must be a keyword list")

    known = Enum.map(allowed, &key/1)
    keys = Keyword.keys(opts)
    unknown = Enum.reject(keys, &(&1 in known))

    case Enum.uniq(unknown ++ (keys -- Enum.uniq(keys))) do
      [] -> :ok
      invalid -> raise ArgumentError, "unknown or duplicate #{label} options: #{inspect(invalid)}"
    end

    case Enum.reject(required, &(&1 in keys)) do
      [] ->
        :ok

      missing ->
        raise ArgumentError,
              "missing required #{label} options: #{inspect(missing)}#{missing_hint}"
    end

    opts ++ for {key, value} <- allowed, key not in keys, do: {key, value}
  end

  @doc false
  # Build `module`'s struct from options limited to its fields.
  @spec struct!(module(), term(), String.t(), [atom()]) :: struct()
  def struct!(module, opts, label, required \\ []) do
    fields = module.__struct__() |> Map.from_struct() |> Map.keys()
    struct(module, validate!(opts, label, fields, required))
  end

  @doc false
  @spec check!(as_boolean(term()), String.t(), atom(), String.t()) :: :ok
  def check!(valid?, label, key, expectation) do
    if valid?, do: :ok, else: invalid!(label, key, expectation)
  end

  @doc false
  @spec invalid!(String.t(), atom(), String.t()) :: no_return()
  def invalid!(label, key, expectation),
    do: raise(ArgumentError, "invalid #{label} option #{inspect(key)}: expected #{expectation}")

  defp key({key, _default}), do: key
  defp key(key), do: key

  @doc false
  def ets_name!(opts, module) do
    label = inspect(module)
    [name: name] = validate!(opts, label, name: module)

    check!(
      is_atom(name) and name not in [nil, false, true, :undefined],
      label,
      :name,
      "a local registered name"
    )

    name
  end
end
