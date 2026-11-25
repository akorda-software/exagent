defmodule ExAgent.Tool.ApplicatorVocabulary do
  @moduledoc false
  alias JSV.Vocabulary.V202012.Applicator
  use JSV.Vocabulary, priority: 200

  # Stock JSV gates these two keywords on the identity of its validation
  # module. Both ExAgent validation vocabularies implement that vocabulary.
  # Keep the counts with contains so JSV also tracks evaluated array items.
  @impl true
  def handle_keyword({"minContains", n}, acc, builder, _),
    do: take_integer(:minContains, n, acc, builder)

  def handle_keyword({"maxContains", n}, acc, builder, _),
    do: take_integer(:maxContains, n, acc, builder)

  defdelegate handle_keyword(pair, acc, builder, schema), to: Applicator
  @impl true
  defdelegate init_validators(opts), to: Applicator
  @impl true
  defdelegate finalize_validators(acc), to: Applicator
  @impl true
  defdelegate validate(data, validators, context), to: Applicator
  @impl true
  defdelegate format_error(kind, details, data), to: Applicator
end
