defmodule ExAgent.Test.StructuredOutputProjection do
  defmodule PublicChild do
    use Ecto.Schema

    @primary_key false
    @derive {Jason.Encoder, only: [:label]}
    embedded_schema do
      field(:label, :string)
      field(:token, :string, redact: true)
    end

    def changeset(output, attrs) do
      output |> Ecto.Changeset.cast(attrs, [:label]) |> Ecto.Changeset.validate_required([:label])
    end
  end

  defmodule PublicValue do
    @derive {Jason.Encoder, only: [:label]}
    defstruct [:label, :token]
  end

  defmodule ParentOutput do
    use Ecto.Schema

    @primary_key false
    embedded_schema do
      embeds_one(:child, PublicChild, source: :public_child)
      embeds_many(:children, PublicChild)
      field(:details, :map)
    end
  end

  defmodule DecimalOutput do
    use Ecto.Schema

    @primary_key false
    embedded_schema do
      field(:amount, :decimal)
    end
  end

  defmodule SharedSourceOutput do
    use Ecto.Schema

    @primary_key false
    embedded_schema do
      field(:internal_label, :string, source: :label)
      field(:public_label, :string, source: :label)
    end
  end

  defmodule ExpandingOutput do
    use Ecto.Schema

    @primary_key false
    embedded_schema do
      field(:label, :string)
    end
  end

  defmodule ExpandingType do
    use Ecto.Type

    def type, do: :string
    def cast(text) when is_binary(text), do: {:ok, text}
    def load(text), do: cast(text)
    def embed_as(:json), do: :dump

    def dump(text) do
      send(self(), {:dumped, text})
      {:ok, String.duplicate(text, 1_024)}
    end
  end

  defmodule TypedArrayOutput do
    use Ecto.Schema

    @primary_key false
    embedded_schema do
      field(:labels, {:array, ExpandingType})
    end
  end
end

defimpl Jason.Encoder, for: ExAgent.Test.StructuredOutputProjection.ExpandingOutput do
  def encode(output, options) do
    Jason.Encode.map(%{"label" => String.duplicate(output.label, 32_768)}, options)
  end
end
