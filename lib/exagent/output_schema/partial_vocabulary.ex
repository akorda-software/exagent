defmodule ExAgent.OutputSchema.PartialVocabulary do
  @moduledoc false
  # Ignore the schema keyword, including in referenced schemas. Literal data
  # and object properties named "required" keep their original meaning.
  alias ExAgent.Tool.ValidationVocabulary, as: Validation
  use JSV.Vocabulary, priority: 300

  @impl true
  defdelegate init_validators(opts), to: Validation
  @impl true
  def handle_keyword({"required", _}, acc, builder, _schema), do: {acc, builder}
  defdelegate handle_keyword(pair, acc, builder, schema), to: Validation
  @impl true
  defdelegate finalize_validators(acc), to: Validation
  @impl true
  defdelegate validate(data, validators, context), to: Validation
  @impl true
  defdelegate format_error(kind, details, data), to: Validation
end
