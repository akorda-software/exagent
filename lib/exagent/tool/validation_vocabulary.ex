defmodule ExAgent.Tool.ValidationVocabulary do
  @moduledoc false

  # JSV 0.28.1 treats 1 and 1.0 as distinct array items, including inside
  # objects. Delegate everything except uniqueItems until stock JSV passes
  # the numeric equality cases in ToolValidationTest.
  alias JSV.Vocabulary.V202012.Validation, as: Upstream
  use JSV.Vocabulary, priority: 300

  @impl true
  defdelegate init_validators(opts), to: Upstream
  @impl true
  defdelegate handle_keyword(pair, acc, builder, schema), to: Upstream
  @impl true
  defdelegate finalize_validators(acc), to: Upstream

  @impl true
  def validate(data, validators, context) do
    JSV.Validator.reduce(validators, data, context, &validate_keyword/3)
  end

  defp validate_keyword({:uniqueItems, true}, data, context) when is_list(data) do
    keys = Enum.map(data, &number_key/1)

    if MapSet.size(MapSet.new(keys)) == length(keys) do
      {:ok, data, context}
    else
      {:error, JSV.Validator.with_error(context, :uniqueItems, data, [])}
    end
  end

  defp validate_keyword(keyword, data, context), do: Upstream.validate(data, [keyword], context)

  defp number_key(value) when is_float(value) do
    integer = trunc(value)
    if value == integer, do: integer, else: value
  end

  defp number_key(value) when is_list(value), do: Enum.map(value, &number_key/1)

  defp number_key(value) when is_map(value),
    do: Map.new(value, fn {k, v} -> {k, number_key(v)} end)

  defp number_key(value), do: value

  @impl true
  def format_error(:uniqueItems, _, _), do: "Array items must be unique JSON values"
end
