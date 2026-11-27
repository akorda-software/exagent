defmodule ExAgent.Store.FormatTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias ExAgent.Store
  alias ExAgent.Continuation.{Record, RunHeader}
  alias ExAgent.Store.Format
  alias ExAgent.Store.Postgres.Segments
  alias ExAgent.Test.ContinuationFixtures, as: Fixture

  property "a writer at the active level and a reader limited to that level agree" do
    check all(
            note <- string(:alphanumeric, min_length: 1),
            labels <- list_of(string(:alphanumeric, min_length: 1), min_length: 1, max_length: 4)
          ) do
      baseline = %{"note" => note}
      extended = Map.put(baseline, "labels", labels)

      assert {:ok, bytes} = write_example(baseline, 1)
      assert {:ok, ^baseline} = read_example(bytes, 1)
      assert {:ok, ^baseline} = read_example(bytes, 2)

      assert {:error, {:format_level_required, :example_labels, 2, 1}} =
               write_example(extended, 1)

      assert {:ok, bytes} = write_example(extended, 2)
      assert {:ok, ^extended} = read_example(bytes, 2)
      assert {:error, {:unsupported_store_format, :example_labels, 2, 1}} = read_example(bytes, 1)
    end
  end

  test "3.0 reads census headers at v1 and diagnoses unsupported revisions" do
    record = Fixture.ready()
    key = Fixture.key()
    header = RunHeader.encode(record, true)
    assert [1 | parts] = Jason.decode!(header)
    development_header = Jason.encode!([1 | Enum.drop(parts, -1)])

    assert {:ok, %{references: [_]}} = RunHeader.read(header, key)
    assert {:error, :invalid_record} = RunHeader.read(development_header, key)
    assert {:error, :invalid_record} = RunHeader.verify(development_header, header, key)
    assert :ok = RunHeader.verify(header, header, key)

    assert {:error, {:unsupported_store_format, :run_header, 2, 1}} =
             RunHeader.read(Jason.encode!([2 | parts]), key)

    assert {:error, {:unsupported_store_format, :record, 2, 1}} =
             Record.decode_stored(Jason.encode!(%{record | "record_version" => 3}), key)

    assert {:error, {:unsupported_store_format, :segments, 2, 1}} =
             Segments.inline(~s({"$exagent_pg_segments":2,"record_version":1}))
  end

  test "ETS applies a format change to the table and writes one audit receipt" do
    start_supervised!({Store.ETS, name: __MODULE__})
    adapter = {Store.ETS, __MODULE__}
    scoped = Store.scoped(adapter, "other-tenant")

    assert {:ok, 1} = Store.format_level(scoped)

    assert_raise ArgumentError, ~r/next level supported/, fn ->
      Store.finalize_format(scoped, from: 1, to: 2, actor: "deploy")
    end

    # Exercise the adapter with a change validated by a simulated future caller.
    change = %{from: 1, to: 2, actor: "deploy"}
    assert {:ok, %{at: at} = receipt} = Store.ETS.finalize_format(__MODULE__, change)
    assert is_integer(at) and at > 0
    assert [{_, ^receipt}] = :ets.lookup(__MODULE__, {:format_audit, 2})
    assert {:error, {:format_level_conflict, 2}} = Store.ETS.finalize_format(__MODULE__, change)
    assert {:error, {:unsupported_store_format, :store, 2, 1}} = Store.format_level(scoped)
  end

  defp write_example(document, active) do
    with :ok <- Format.writable(:example_labels, example_level(document), active),
         do: {:ok, Jason.encode!(document)}
  end

  defp read_example(bytes, known) do
    with {:ok, document} <- Jason.decode(bytes),
         :ok <- Format.readable(:example_labels, example_level(document), known),
         do: {:ok, document}
  end

  defp example_level(%{"labels" => _}), do: 2
  defp example_level(_), do: 1
end
