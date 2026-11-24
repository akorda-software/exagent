defmodule ExAgent.Test.TestingAuditCore do
  @moduledoc false
  import ExUnit.Assertions

  # Shared by external acceptance and its offline positive/negative controls.
  # Deltas are provisional: only the terminal output is compared to the answer.
  # Every element before the single terminal is a typed `{type, map}`.
  def assert_successful_text_stream(events, expected_output, model_name) do
    {elements, terminal} = Enum.split_while(events, &(not terminal?(&1)))
    assert [{:result, result}] = terminal
    assert Enum.all?(elements, &match?({type, %{}} when is_atom(type), &1))
    deltas = for {:text_delta, %{text: text}} <- elements, do: text
    assert Enum.all?(deltas, &is_binary/1)
    assert Enum.join(deltas) != ""
    assert result.output == expected_output
    assert result.status == :succeeded
    assert result.usage_status == :complete
    assert is_integer(result.usage.input_tokens) and result.usage.input_tokens > 0
    assert is_integer(result.usage.output_tokens) and result.usage.output_tokens > 0
    assert ExAgent.Model.model_name(result.model) == model_name
    result
  end

  defp terminal?({type, _}) when type in [:result, :error], do: true
  defp terminal?(_), do: false

  # The mock owns no Port. Its lifetime belongs to the creating test instead.
  # Register cleanup before returning the PID, including for failed assertions.
  def start_owned_mock(handle_sent) do
    owner = self()
    pid = spawn(fn -> mock_loop(Process.monitor(owner), handle_sent) end)
    ExUnit.Callbacks.on_exit(fn -> stop_and_assert_down(pid) end)
    pid
  end

  def stop_and_assert_down(pid) do
    monitor = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^pid, _}, 1_000
  end

  defp mock_loop(owner_monitor, handle_sent) do
    receive do
      {:sent, _, _} = sent ->
        handle_sent.(sent)
        mock_loop(owner_monitor, handle_sent)

      {:DOWN, ^owner_monitor, :process, _, _} ->
        :ok
    end
  end
end
