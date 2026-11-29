defmodule ExAgent.TestSupport.StructuredOutputCorpus do
  @moduledoc false
  # Synthetic offline corpus for ExAgent 3.1 structured-output repair and
  # compact-schema evaluation. Contains strictly fictional values (zero real data).

  defmodule LineItem do
    use Ecto.Schema
    import Ecto.Changeset

    @primary_key false
    embedded_schema do
      field(:description, :string)
      field(:amount, :float)
    end

    def changeset(schema, attrs) do
      schema
      |> cast(attrs, [:description, :amount])
      |> validate_required([:description, :amount])
      |> validate_number(:amount, greater_than_or_equal_to: 0)
    end
  end

  defmodule RecordDraft do
    use Ecto.Schema
    import Ecto.Changeset

    @primary_key false
    embedded_schema do
      field(:vendor, :string)
      field(:code, :string)
      field(:issue_date, :date)
      field(:amount, :float)
      field(:tax_rate, :integer)
      field(:status, Ecto.Enum, values: [:draft, :pending, :approved])
      field(:tags, {:array, :string})
      field(:notes, :string)
      embeds_many(:lines, LineItem)
    end

    def changeset(schema, attrs) do
      schema
      |> cast(attrs, [:vendor, :code, :issue_date, :amount, :tax_rate, :status, :tags, :notes])
      |> cast_embed(:lines)
      |> validate_required([:vendor, :amount, :tax_rate, :status])
      |> validate_number(:amount, greater_than_or_equal_to: 0)
      |> validate_inclusion(:tax_rate, [0, 4, 10, 21])
    end
  end

  defmodule AmbiguousEnumSchema do
    use Ecto.Schema
    import Ecto.Changeset

    @primary_key false
    embedded_schema do
      field(:flag, :string)
    end

    def changeset(schema, attrs) do
      schema
      |> cast(attrs, [:flag])
      |> validate_required([:flag])
      |> validate_inclusion(:flag, ["open", "OPEN"])
    end
  end

  # --- Benchmark schemas for U2 (small, ~15-field invoice draft, nested) ---

  defmodule SmallBenchmark do
    use Ecto.Schema
    import Ecto.Changeset

    @primary_key false
    embedded_schema do
      field(:title, :string)
      field(:score, :integer)
      field(:category, Ecto.Enum, values: [:low, :medium, :high])
      field(:summary, :string)
    end

    def changeset(schema, attrs) do
      schema
      |> cast(attrs, [:title, :score, :category, :summary])
      |> validate_required([:title, :score, :category])
      |> validate_number(:score, greater_than_or_equal_to: 0, less_than_or_equal_to: 100)
    end
  end

  defmodule InvoiceDraftBenchmark do
    use Ecto.Schema
    import Ecto.Changeset

    @primary_key false
    embedded_schema do
      field(:supplier_name, :string)
      field(:supplier_tax_id, :string)
      field(:document_number, :string)
      field(:issue_date, :date)
      field(:due_date, :date)
      field(:currency, Ecto.Enum, values: [:eur, :usd, :gbp])
      field(:tax_base, :float)
      field(:vat_rate, :integer)
      field(:vat_amount, :float)
      field(:withholding_rate, :integer)
      field(:withholding_amount, :float)
      field(:total_amount, :float)
      field(:payment_method, Ecto.Enum, values: [:transfer, :card, :direct_debit, :cash])
      field(:reference, :string)
      field(:notes, :string)
      embeds_many(:lines, LineItem)
    end

    def changeset(schema, attrs) do
      schema
      |> cast(attrs, [
        :supplier_name,
        :supplier_tax_id,
        :document_number,
        :issue_date,
        :due_date,
        :currency,
        :tax_base,
        :vat_rate,
        :vat_amount,
        :withholding_rate,
        :withholding_amount,
        :total_amount,
        :payment_method,
        :reference,
        :notes
      ])
      |> cast_embed(:lines)
      |> validate_required([
        :supplier_name,
        :document_number,
        :issue_date,
        :currency,
        :tax_base,
        :vat_rate,
        :total_amount
      ])
      |> validate_inclusion(:vat_rate, [0, 4, 10, 21])
      |> validate_number(:tax_base, greater_than_or_equal_to: 0)
      |> validate_number(:total_amount, greater_than_or_equal_to: 0)
    end
  end

  defmodule NestedAddress do
    use Ecto.Schema
    import Ecto.Changeset

    @primary_key false
    embedded_schema do
      field(:street, :string)
      field(:city, :string)
      field(:postal_code, :string)
      field(:country, :string)
    end

    def changeset(schema, attrs) do
      schema
      |> cast(attrs, [:street, :city, :postal_code, :country])
      |> validate_required([:city, :country])
    end
  end

  defmodule NestedParty do
    use Ecto.Schema
    import Ecto.Changeset

    @primary_key false
    embedded_schema do
      field(:name, :string)
      field(:identifier, :string)
      field(:role, Ecto.Enum, values: [:issuer, :recipient, :broker])
      embeds_one(:address, NestedAddress)
    end

    def changeset(schema, attrs) do
      schema
      |> cast(attrs, [:name, :identifier, :role])
      |> cast_embed(:address, required: true)
      |> validate_required([:name, :role])
    end
  end

  defmodule NestedOrderBenchmark do
    use Ecto.Schema
    import Ecto.Changeset

    @primary_key false
    embedded_schema do
      field(:order_id, :string)
      field(:created_at, :utc_datetime)
      field(:priority, Ecto.Enum, values: [:standard, :express, :critical])
      embeds_one(:sender, NestedParty)
      embeds_one(:recipient, NestedParty)
      embeds_many(:items, LineItem)
    end

    def changeset(schema, attrs) do
      schema
      |> cast(attrs, [:order_id, :created_at, :priority])
      |> cast_embed(:sender, required: true)
      |> cast_embed(:recipient, required: true)
      |> cast_embed(:items)
      |> validate_required([:order_id, :priority])
    end
  end

  @base ~s({"vendor":"Acme Fictional SL","amount":120.5,"tax_rate":21,"status":"draft"})

  @spec cases() :: [map()]
  def cases do
    [
      # --- 1. Controls: valid strict JSON (10) ---
      entry(:control_minimal, :control, :accept_strict, @base),
      entry(
        :control_full,
        :control,
        :accept_strict,
        ~s({"vendor":"Acme Fictional SL","code":"EX-0001","issue_date":"2026-11-29","amount":120.5,"tax_rate":21,"status":"approved","tags":["office","q4"],"notes":"Synthetic note","lines":[{"description":"Hosting","amount":120.5}]})
      ),
      entry(
        :control_null_optionals,
        :control,
        :accept_strict,
        ~s({"vendor":"Acme Fictional SL","code":null,"issue_date":null,"amount":0,"tax_rate":0,"status":"pending","tags":null,"notes":null,"lines":[]})
      ),
      entry(
        :control_pretty_whitespace,
        :control,
        :accept_strict,
        "\n  {\n    \"vendor\": \"Acme Fictional SL\",\n    \"amount\": 45.25,\n    \"tax_rate\": 10,\n    \"status\": \"draft\"\n  }\n"
      ),
      entry(
        :control_unicode_text,
        :control,
        :accept_strict,
        ~s({"vendor":"Café Núñez & Cía","amount":19.99,"tax_rate":4,"status":"draft","notes":"Factura ficticia nº 42"})
      ),
      entry(
        :control_integer_as_number,
        :control,
        :accept_strict,
        ~s({"vendor":"Acme Fictional SL","amount":100,"tax_rate":21,"status":"approved"})
      ),
      entry(
        :control_nested_lines,
        :control,
        :accept_strict,
        ~s({"vendor":"Acme Fictional SL","amount":250.0,"tax_rate":21,"status":"pending","lines":[{"description":"Item A","amount":100.0},{"description":"Item B","amount":150.0}]})
      ),
      entry(
        :control_single_json_fence,
        :control_prompted_only,
        :accept_strict_prompted,
        "```json\n#{@base}\n```"
      ),
      entry(
        :control_single_bare_fence,
        :control_prompted_only,
        :accept_strict_prompted,
        "```\n#{@base}\n```"
      ),
      entry(
        :control_single_fence_crlf,
        :control_prompted_only,
        :accept_strict_prompted,
        "```JSON\r\n#{@base}\r\n```"
      ),

      # --- 2. Markdown fences with surrounding text / stacked fences (6) ---
      entry(
        :fence_with_preamble,
        :fences,
        :repair,
        "Here is the extracted record:\n```json\n#{@base}\n```"
      ),
      entry(
        :fence_with_epilogue,
        :fences,
        :repair,
        "```json\n#{@base}\n```\nLet me know if you need any changes."
      ),
      entry(
        :fence_with_preamble_and_epilogue,
        :fences,
        :repair,
        "Sure! Based on the text:\n\n```json\n#{@base}\n```\n\nAll required fields are filled."
      ),
      entry(
        :fence_nested_double,
        :fences,
        :repair,
        "```markdown\n```json\n#{@base}\n```\n```"
      ),
      entry(
        :fence_indented,
        :fences,
        :repair,
        "  ```json\n  #{@base}\n  ```"
      ),
      entry(
        :fence_with_language_tag_jsonc,
        :fences,
        :repair,
        "```jsonc\n#{@base}\n```"
      ),

      # --- 3. Surrounding prose around one balanced JSON object (8) ---
      entry(
        :prose_leading,
        :prose,
        :repair,
        "Here is your JSON object:\n#{@base}"
      ),
      entry(
        :prose_trailing,
        :prose,
        :repair,
        "#{@base}\n\nHope this helps!"
      ),
      entry(
        :prose_both_sides,
        :prose,
        :repair,
        "Extracted draft:\n#{@base}\nNote: synthetic test case."
      ),
      entry(
        :prose_braces_inside_string_value,
        :prose,
        :repair,
        ~s(Result below:\n{"vendor":"Acme {Fictional} SL","amount":120.5,"tax_rate":21,"status":"draft","notes":"see {section} [1]"}\nDone.)
      ),
      entry(
        :prose_markdown_bullet_prefix,
        :prose,
        :repair,
        "- Output: #{@base}"
      ),
      entry(
        :prose_xml_wrapper,
        :prose,
        :repair,
        "<result>\n#{@base}\n</result>"
      ),
      entry(
        :prose_multiline_reasoning_prefix,
        :prose,
        :repair,
        "Step 1: identify vendor.\nStep 2: read tax rate 21.\n\n#{@base}"
      ),
      entry(
        :prose_escaped_quotes_in_string,
        :prose,
        :repair,
        ~s(Answer:\n{"vendor":"Acme \\"Synthetic\\" SL","amount":88.0,"tax_rate":10,"status":"pending"}\nEnd.)
      ),

      # --- 4. Trailing commas (6) ---
      entry(
        :trailing_comma_root,
        :trailing_commas,
        :repair,
        ~s({"vendor":"Acme Fictional SL","amount":120.5,"tax_rate":21,"status":"draft",})
      ),
      entry(
        :trailing_comma_nested_object,
        :trailing_commas,
        :repair,
        ~s({"vendor":"Acme Fictional SL","amount":120.5,"tax_rate":21,"status":"draft","lines":[{"description":"Hosting","amount":120.5,}]})
      ),
      entry(
        :trailing_comma_array,
        :trailing_commas,
        :repair,
        ~s({"vendor":"Acme Fictional SL","amount":120.5,"tax_rate":21,"status":"draft","tags":["office","q4",]})
      ),
      entry(
        :trailing_comma_nested_and_array,
        :trailing_commas,
        :repair,
        ~s({"vendor":"Acme Fictional SL","amount":120.5,"tax_rate":21,"status":"draft","lines":[{"description":"Hosting","amount":120.5,},],})
      ),
      entry(
        :trailing_comma_inside_fence_and_prose,
        :trailing_commas,
        :repair,
        "Draft:\n```json\n{\n  \"vendor\": \"Acme Fictional SL\",\n  \"amount\": 120.5,\n  \"tax_rate\": 21,\n  \"status\": \"draft\",\n}\n```"
      ),
      entry(
        :trailing_comma_preserves_string_commas,
        :trailing_commas,
        :repair,
        ~s({"vendor":"Acme, } Fictional,] SL","amount":120.5,"tax_rate":21,"status":"draft",})
      ),

      # --- 5. Comments (// and /* */) (6) ---
      entry(
        :comment_line_between_fields,
        :comments,
        :repair,
        """
        {
          // Synthetic supplier name
          "vendor": "Acme Fictional SL",
          "amount": 120.5,
          "tax_rate": 21,
          "status": "draft"
        }
        """
      ),
      entry(
        :comment_inline_eol,
        :comments,
        :repair,
        """
        {
          "vendor": "Acme Fictional SL", // fictional vendor
          "amount": 120.5, // EUR base
          "tax_rate": 21, // standard VAT
          "status": "draft"
        }
        """
      ),
      entry(
        :comment_block_multiline,
        :comments,
        :repair,
        """
        /* Extracted output
           synthetic record */
        {
          "vendor": "Acme Fictional SL",
          /* net base */ "amount": 120.5,
          "tax_rate": 21,
          "status": "draft"
        }
        """
      ),
      entry(
        :comment_mixed_with_trailing_comma,
        :comments,
        :repair,
        """
        {
          "vendor": "Acme Fictional SL", // issuer
          /* tax rate */ "tax_rate": 21,
          "amount": 120.5,
          "status": "draft", // trailing comma
        }
        """
      ),
      entry(
        :comment_url_inside_string_preserved,
        :comments,
        :repair,
        """
        {
          // Real comment
          "vendor": "Acme Fictional SL",
          "notes": "https://example.invalid//docs",
          "amount": 120.5,
          "tax_rate": 21,
          "status": "draft"
        }
        """
      ),
      entry(
        :comment_block_tokens_inside_string_preserved,
        :comments,
        :repair,
        """
        {
          "vendor": "Acme /* keep */ SL",
          "amount": 120.5, /* strip */
          "tax_rate": 21,
          "status": "draft"
        }
        """
      ),

      # --- 6. BOM and whitespace (3) ---
      entry(:bom_plain, :bom, :repair, "\uFEFF" <> @base),
      entry(:bom_with_fence, :bom, :repair, "\uFEFF```json\n#{@base}\n```"),
      entry(
        :bom_prose_and_comma,
        :bom,
        :repair,
        "\uFEFFHere:\n{\"vendor\":\"Acme Fictional SL\",\"amount\":120.5,\"tax_rate\":21,\"status\":\"draft\",}"
      ),

      # --- 7. Schema-aligned coercions (11) ---
      entry(
        :coerce_number_string_decimal,
        :coercion,
        :repair,
        ~s({"vendor":"Acme Fictional SL","amount":"120.50","tax_rate":21,"status":"draft"})
      ),
      entry(
        :coerce_number_string_zero,
        :coercion,
        :repair,
        ~s({"vendor":"Acme Fictional SL","amount":"0","tax_rate":0,"status":"draft"})
      ),
      entry(
        :coerce_integer_string,
        :coercion,
        :repair,
        ~s({"vendor":"Acme Fictional SL","amount":120.5,"tax_rate":"21","status":"draft"})
      ),
      entry(
        :coerce_nested_line_amount_string,
        :coercion,
        :repair,
        ~s({"vendor":"Acme Fictional SL","amount":120.5,"tax_rate":21,"status":"draft","lines":[{"description":"Hosting","amount":"120.50"}]})
      ),
      entry(
        :coerce_scalar_string_to_array,
        :coercion,
        :repair,
        ~s({"vendor":"Acme Fictional SL","amount":120.5,"tax_rate":21,"status":"draft","tags":"urgent"})
      ),
      entry(
        :coerce_scalar_object_to_array,
        :coercion,
        :repair,
        ~s({"vendor":"Acme Fictional SL","amount":120.5,"tax_rate":21,"status":"draft","lines":{"description":"Hosting","amount":120.5}})
      ),
      entry(
        :coerce_enum_uppercase,
        :coercion,
        :repair,
        ~s({"vendor":"Acme Fictional SL","amount":120.5,"tax_rate":21,"status":"APPROVED"})
      ),
      entry(
        :coerce_enum_mixed_case,
        :coercion,
        :repair,
        ~s({"vendor":"Acme Fictional SL","amount":120.5,"tax_rate":21,"status":"Pending"})
      ),
      entry(
        :coerce_enum_trimmed_whitespace,
        :coercion,
        :repair,
        ~s({"vendor":"Acme Fictional SL","amount":120.5,"tax_rate":21,"status":"  Draft  "})
      ),
      entry(
        :coerce_nested_scalar_and_number_string,
        :coercion,
        :repair,
        ~s({"vendor":"Acme Fictional SL","amount":"120.50","tax_rate":"21","status":"Approved","lines":{"description":"Hosting","amount":"120.50"}})
      ),
      entry(
        :coerce_combined_realistic_local_soup,
        :coercion,
        :repair,
        "\uFEFFSure, here is the JSON:\n```json\n{\n  // synthetic\n  \"vendor\": \"Acme Fictional SL\",\n  \"amount\": \"120.50\",\n  \"tax_rate\": \"21\",\n  \"status\": \" APPROVED \",\n  \"tags\": \"q4\",\n}\n```\nDone!"
      ),

      # --- 8. Prohibited / must NEVER repair (24) ---
      entry(
        :prohibited_truncated_object,
        :truncated,
        :reject,
        ~s({"vendor":"Acme Fictional SL","amount":120.5,"tax_rate":21,"status":"draft")
      ),
      entry(
        :prohibited_truncated_mid_string,
        :truncated,
        :reject,
        ~s({"vendor":"Acme Fictio)
      ),
      entry(
        :prohibited_truncated_nested_array,
        :truncated,
        :reject,
        ~s({"vendor":"Acme Fictional SL","amount":120.5,"tax_rate":21,"status":"draft","tags":["a","b")
      ),
      entry(
        :prohibited_multiple_top_level_objects,
        :multiple_objects,
        :reject,
        ~s({"vendor":"First","amount":10,"tax_rate":0,"status":"draft"}\n{"vendor":"Second","amount":20,"tax_rate":21,"status":"approved"})
      ),
      entry(
        :prohibited_prose_with_two_candidate_objects,
        :multiple_objects,
        :reject,
        ~s(Option A: {"vendor":"First","amount":10,"tax_rate":0,"status":"draft"} or Option B: {"vendor":"Second","amount":20,"tax_rate":21,"status":"approved"})
      ),
      # Preserve the case ID used in the published strict-outcome digest.
      entry(
        :prohibited_think_tag_with_draft_object,
        :leading_think_block,
        :repair,
        "<think>draft {\"vendor\":\"X\"}</think>\n#{@base}"
      ),
      entry(
        :prohibited_duplicate_key_root,
        :duplicate_keys,
        :reject,
        ~s({"vendor":"A","vendor":"B","amount":10,"tax_rate":21,"status":"draft"})
      ),
      entry(
        :prohibited_duplicate_key_nested,
        :duplicate_keys,
        :reject,
        ~s({"vendor":"A","amount":10,"tax_rate":21,"status":"draft","lines":[{"description":"X","description":"Y","amount":10}]})
      ),
      entry(
        :prohibited_duplicate_key_unicode_escape,
        :duplicate_keys,
        :reject,
        ~s({"vendor":"A","\\u0076endor":"B","amount":10,"tax_rate":21,"status":"draft"})
      ),
      entry(
        :prohibited_nan_literal,
        :non_finite,
        :reject,
        ~s({"vendor":"Acme Fictional SL","amount":NaN,"tax_rate":21,"status":"draft"})
      ),
      entry(
        :prohibited_infinity_literal,
        :non_finite,
        :reject,
        ~s({"vendor":"Acme Fictional SL","amount":Infinity,"tax_rate":21,"status":"draft"})
      ),
      entry(
        :prohibited_neg_infinity_literal,
        :non_finite,
        :reject,
        ~s({"vendor":"Acme Fictional SL","amount":-Infinity,"tax_rate":21,"status":"draft"})
      ),
      entry(
        :prohibited_locale_comma_decimal,
        :locale_number,
        :reject,
        ~s({"vendor":"Acme Fictional SL","amount":"120,50","tax_rate":21,"status":"draft"})
      ),
      entry(
        :prohibited_locale_thousands_dot_comma,
        :locale_number,
        :reject,
        ~s({"vendor":"Acme Fictional SL","amount":"1.234,56","tax_rate":21,"status":"draft"})
      ),
      entry(
        :prohibited_locale_thousands_comma_dot,
        :locale_number,
        :reject,
        ~s({"vendor":"Acme Fictional SL","amount":"1,234.56","tax_rate":21,"status":"draft"})
      ),
      entry(
        :prohibited_currency_symbol_number,
        :locale_number,
        :reject,
        ~s({"vendor":"Acme Fictional SL","amount":"120.50 EUR","tax_rate":21,"status":"draft"})
      ),
      entry(
        :prohibited_fuzzy_enum_typo,
        :fuzzy_enum,
        :reject,
        ~s({"vendor":"Acme Fictional SL","amount":120.5,"tax_rate":21,"status":"aproved"})
      ),
      entry(
        :prohibited_fuzzy_enum_abbreviated,
        :fuzzy_enum,
        :reject,
        ~s({"vendor":"Acme Fictional SL","amount":120.5,"tax_rate":21,"status":"drft"})
      ),
      entry(
        :prohibited_ambiguous_case_enum,
        :ambiguous_enum,
        :reject,
        ~s({"flag":"Open"}),
        AmbiguousEnumSchema
      ),
      entry(
        :prohibited_top_level_array,
        :non_object,
        :reject,
        ~s([{"vendor":"Acme Fictional SL","amount":120.5,"tax_rate":21,"status":"draft"}])
      ),
      entry(
        :prohibited_prose_with_top_level_array,
        :non_object,
        :reject,
        "Here is the result:\n[#{@base}]"
      ),
      entry(
        :prohibited_top_level_string,
        :non_object,
        :reject,
        ~s("just a plain string")
      ),
      entry(
        :prohibited_semantic_missing_required,
        :semantic_invalid,
        :reject,
        ~s({"vendor":"Acme Fictional SL","amount":120.5,"tax_rate":21})
      ),
      entry(
        :prohibited_semantic_negative_amount,
        :semantic_invalid,
        :reject,
        ~s({"vendor":"Acme Fictional SL","amount":-10.0,"tax_rate":21,"status":"draft"})
      )
    ]
  end

  defp entry(id, category, expectation, text, schema \\ RecordDraft) do
    %{
      id: id,
      category: category,
      expectation: expectation,
      schema: schema,
      text: text
    }
  end
end
