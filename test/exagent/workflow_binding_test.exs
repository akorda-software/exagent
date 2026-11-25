defmodule ExAgent.WorkflowBindingTest do
  use ExUnit.Case, async: true

  alias ExAgent.Continuation.{Frame, Record, StructuralSnapshot}
  alias ExAgent.Coordination.{Composition, Flow}
  alias ExAgent.PublishedContinuationFixture, as: Fixture

  @fixtures Path.expand("../fixtures/published-2.3.0", __DIR__)

  defp record(id), do: Path.join(@fixtures, id <> ".json") |> File.read!() |> Jason.decode!()
  defp frame(record), do: record["execution"]["progress"]["runtime"]

  defp rehash(binding) do
    {:ok, hash} = Record.digest(Map.delete(binding, "fingerprint"))
    Map.put(binding, "fingerprint", hash)
  end

  for {id, module} <- [{"sequence", Composition}, {"flow", Flow}] do
    @tag id: id, workflow: module
    test "published #{id} identity binds the original bytes and keeps the reader errors", %{
      id: id,
      workflow: module
    } do
      record = record(id)
      frame = frame(record)
      binding = frame["binding"]
      snapshot = record["snapshot"]
      key = {Fixture.namespace(), :agent, id}
      {definition, _opts} = apply(Fixture, String.to_existing_atom(id), [self(), nil])

      assert module.binding(definition) === binding
      assert snapshot["binding"] === binding
      assert rehash(binding) === binding
      assert :ok = Frame.validate(frame)
      assert {:ok, ^snapshot} = StructuralSnapshot.validate(snapshot, key)

      other = if id == "sequence", do: "flow", else: "sequence"
      foreign = frame(record(other))["binding"]
      step = List.last(foreign["steps"])
      bad_step = update_in(binding["steps"], &List.replace_at(&1, 1, step))
      bad_ref = put_in(binding, ["steps", Access.at(0), "output_ref", "module"], "untrusted")

      for invalid <- [
            rehash(bad_step),
            rehash(bad_ref),
            Map.put(binding, "fingerprint", String.duplicate("0", 64))
          ] do
        assert {:error, :invalid_composition_binding} =
                 module.validate_binding(definition, invalid)

        assert {:error, :invalid_continuation_frame} =
                 Frame.validate(%{frame | "binding" => invalid})

        assert {:error, :invalid_structural_snapshot} =
                 StructuralSnapshot.validate(%{snapshot | "binding" => invalid}, key)
      end

      changed = put_in(binding, ["steps", Access.at(0), "policy", "id"], "other-policy")

      assert {:error, :composition_definition_changed} =
               module.validate_binding(definition, rehash(changed))
    end
  end

  test "only flow readers require a flow envelope" do
    sequence = frame(record("sequence"))["binding"]
    flow_frame = frame(record("flow"))
    {flow, _opts} = Fixture.flow(self(), nil)
    {composition, _opts} = Fixture.sequence(self(), nil)

    assert {:error, :invalid_composition_binding} = Flow.validate_binding(flow, sequence)

    assert {:error, :invalid_continuation_frame} =
             Frame.validate(%{flow_frame | "binding" => sequence})

    assert {:error, :composition_definition_changed} =
             Composition.validate_binding(composition, flow_frame["binding"])
  end
end
