notebook =
  System.get_env("EXAGENT_NOTEBOOK") ||
    Path.expand("../../../examples/durable_approval.livemd", __DIR__)

cells =
  for [cell] <-
        Regex.scan(~r/^\x60{3}elixir\n(.*?)^\x60{3}$/ms, File.read!(notebook),
          capture: :all_but_first
        ),
      do: cell

# The TAR check starts from plain Elixir, so the notebook installs its own dependencies.
unless Code.ensure_loaded?(KinoExAgent) do
  [setup | _] = cells
  Code.eval_string(setup, [], file: notebook)

  checkout = System.get_env("EXAGENT_PATH") || Path.expand("..", Path.dirname(notebook))

  for {module, file} <- [
        {ExAgent, "lib/exagent.ex"},
        {KinoExAgent, "integrations/kino_exagent/lib/kino_exagent.ex"}
      ] do
    expected = Path.join(checkout, file)
    ^expected = to_string(module.module_info(:compile)[:source])
  end

  ExUnit.start()
end

defmodule KinoExAgent.NotebookTest do
  use ExUnit.Case, async: true
  import Kino.Test

  @notebook notebook
  @cells cells

  setup :configure_livebook_bridge

  test "the packaged notebook verifies an approved effect, a crash and settled spend" do
    {_, vars, _} =
      Enum.reduce(@cells, {nil, [], Code.env_for_eval(file: @notebook)}, fn cell,
                                                                            {_, vars, env} ->
        Code.eval_quoted_with_env(Code.string_to_quoted!(cell, file: @notebook), vars, env)
      end)

    assert %{
             effects: ["November release notes"],
             balances: [
               before: %{charged_cents: 0, held_cents: 0, partial?: false},
               paused: %{charged_cents: 1.25, held_cents: 0, partial?: false},
               finished: %{charged_cents: 2.5, held_cents: 0, partial?: false}
             ],
             result: %ExAgent.Result{
               status: :succeeded,
               request_count: 2,
               usage: %ExAgent.Message.Usage{input_tokens: 60, output_tokens: 20},
               usage_status: :complete,
               cost_cents: 2.5,
               cost_status: :known,
               output: %{"title" => "November release notes", "published" => true}
             }
           } = Keyword.fetch!(vars, :demo)

    refute Keyword.fetch!(vars, :try_openai)
    assert %ExAgent.Models.ReqLLM{} = Keyword.fetch!(vars, :openai_model).(nil)

    assert_output(%{type: :markdown, text: timeline})
    assert timeline =~ "**Paused**"
    assert timeline =~ "**Crashed**"
    assert timeline =~ "**Completed** with 1 publication"
    assert timeline =~ "| finished | 2.5 | 0 | complete |"

    assert_output(%{type: :grid, outputs: [%{text: usage}, %{text: output}]})
    assert usage =~ "input 60 · output 20 · complete"
    assert usage =~ "Estimated cost · 2.5 cents"
    assert output =~ "November release notes"
  end
end
