defmodule KinoExAgent.PlaygroundSession do
  @moduledoc false
  use GenServer, restart: :temporary

  alias ExAgent.{Fixture, Result, RunError}
  alias ExAgent.Eval.Case, as: EvalCase
  alias ExAgent.Message.{Part, Request, Response}

  def fields(agent) do
    fields = [
      prompt: Kino.Input.textarea("Prompt"),
      action: Kino.Input.select("Action", preview: "Preview", run: "Run")
    ]

    formats =
      if agent.output_mode == :prompted do
        [
          output_schema_format:
            Kino.Input.select("Schema format", [json_schema: "JSON Schema", compact: "Compact"],
              default: agent.output_schema_format
            )
        ]
      else
        []
      end

    repairs =
      if agent.output_mode in [:native, :prompted] do
        [
          output_repair:
            Kino.Input.select("Repair", [none: "None", lenient: "Lenient"],
              default: agent.output_repair
            )
        ]
      else
        []
      end

    fields ++ formats ++ repairs
  end

  def start_link(args), do: GenServer.start_link(__MODULE__, args)

  @impl true
  def init({agent, form, preview, result, opts}) do
    :ok = Kino.Control.subscribe(form, :playground)
    {:ok, %{agent: agent, preview: preview, result: result, opts: opts}}
  end

  @impl true
  def handle_info({:playground, %{type: :submit, data: %{prompt: prompt} = data}}, state)
      when is_binary(prompt) do
    agent = selected_agent(state.agent, data)
    run_opts = Keyword.take(state.opts, [:deps])
    :ok = Kino.Frame.render(state.preview, preview_view(agent, prompt, run_opts))

    if data[:action] == :run do
      :ok = Kino.Frame.render(state.result, Kino.Text.new("Running…"))

      :ok =
        Kino.Frame.render(
          state.result,
          run_view(agent, prompt, run_opts, state.opts[:cassette_path])
        )
    else
      :ok = Kino.Frame.clear(state.result)
    end

    {:noreply, state}
  end

  def handle_info(_, state), do: {:noreply, state}

  defp selected_agent(agent, choices) do
    agent
    |> Map.replace!(
      :output_schema_format,
      Map.get(choices, :output_schema_format, agent.output_schema_format)
    )
    |> Map.replace!(:output_repair, Map.get(choices, :output_repair, agent.output_repair))
  end

  defp preview_view(%ExAgent{output_mode: :prompted} = agent, prompt, opts) do
    json = preview(%{agent | output_schema_format: :json_schema}, prompt, opts)
    compact = preview(%{agent | output_schema_format: :compact}, prompt, opts)

    columns =
      Kino.Layout.grid([request_view("JSON Schema", json), request_view("Compact", compact)],
        columns: 2
      )

    case {json, compact} do
      {{:ok, json}, {:ok, compact}} ->
        bytes = json.projection_bytes - compact.projection_bytes
        tokens = json.estimated_tokens - compact.estimated_tokens

        Kino.Layout.grid([
          Kino.Text.new("Compact savings · #{bytes} bytes · #{tokens} estimated tokens"),
          columns
        ])

      _ ->
        columns
    end
  end

  defp preview_view(agent, prompt, opts),
    do: request_view("Request preview", preview(agent, prompt, opts))

  defp preview(agent, prompt, opts) do
    ExAgent.preview_request(agent, prompt, opts)
  rescue
    error in ArgumentError -> {:error, Exception.message(error)}
  end

  defp request_view(title, {:ok, preview}) do
    measures = "#{preview.projection_bytes} bytes · #{preview.estimated_tokens} estimated tokens"

    inputs =
      for %Request{parts: parts} <- preview.messages,
          %Part.User{content: text} <- parts,
          do: display(text)

    schema =
      case preview.output do
        %{mode: :native, rendered_schema: schema} ->
          [schema]

        %{tools: [_ | _] = tools} ->
          [inspect(Enum.map(tools, &ExAgent.Tool.definition/1), pretty: true)]

        _ ->
          []
      end

    column(title, [measures] ++ preview.instructions ++ schema ++ inputs)
  end

  defp request_view(title, {:error, reason}), do: column(title, [display(reason)])

  defp run_view(agent, prompt, opts, path) do
    with {:ok, terminal, saved} <- run(agent, prompt, opts, path) do
      {result, validation} =
        case terminal do
          {:ok, result} -> {result, display(result.output)}
          {:error, %RunError{partial: result} = error} -> {result, Exception.message(error)}
        end

      name = if path, do: Path.basename(path), else: agent.name || "playground"

      views =
        [
          column("Raw assistant text", [raw_text(result)]),
          column("Repair", [
            if(result.output_repair, do: display(result.output_repair), else: "none")
          ]),
          column("Validation", [validation])
        ]

      Kino.Layout.grid(
        views ++
          output_details(result) ++
          [column("Eval case", [case_text(eval_case(name, prompt, terminal))])] ++
          cassette_view(saved, path)
      )
    else
      {:error, reason} -> column("Run error", [display(reason)])
    end
  rescue
    error -> Kino.Text.new("Run error: #{Exception.message(error)}")
  end

  defp output_details(%Result{} = result) do
    branch = if result.output_name, do: [column("Output branch", [result.output_name])], else: []

    case Map.get(result, :output_checks) do
      checks when is_map(checks) ->
        rows =
          checks
          |> Enum.sort_by(fn {name, _} -> Atom.to_string(name) end)
          |> Enum.map(fn {name, verdict} ->
            heading = "#{name} · #{verdict.status}"
            if verdict.message, do: heading <> "\n" <> verdict.message, else: heading
          end)

        branch ++ [column("Output checks", rows)]

      nil ->
        branch
    end
  end

  defp run(agent, prompt, opts, nil), do: {:ok, ExAgent.run(agent, prompt, opts), nil}

  defp run(agent, prompt, opts, path) do
    with {:ok, fixture} <- Fixture.open(path, mode: :record) do
      try do
        terminal = ExAgent.run(agent, prompt, Keyword.put(opts, :fixture, fixture))
        {:ok, terminal, Fixture.close(fixture)}
      after
        if Fixture.valid?(fixture) do
          Fixture.abort(fixture)
          Fixture.close(fixture)
        end
      end
    end
  end

  def eval_case(name, prompt, terminal) do
    EvalCase.from_run(terminal, name: name, input: prompt, redact: &case_data/2)
  end

  defp case_data(:input, prompt), do: {:ok, prompt}

  defp case_data(:output, output) do
    case output |> ExAgent.OutputSchema.Adapter.dump() |> ExAgent.Tool.JSON.result_data() do
      {:ok, _} = data -> data
      {:error, _} -> :drop
    end
  end

  defp case_text({:ok, eval_case}),
    do: inspect(eval_case, pretty: true, limit: :infinity, printable_limit: :infinity)

  defp case_text({:error, reason}), do: display(reason)

  defp cassette_view(nil, _), do: []
  defp cassette_view({:ok, _stats}, path), do: [Kino.Text.new("Cassette recorded at #{path}")]
  defp cassette_view({:error, reason}, _), do: [column("Cassette error", [display(reason)])]

  defp raw_text(%Result{pending_response: %Response{} = response}), do: Response.text(response)

  defp raw_text(%Result{new_messages: messages}) do
    case Enum.find(Enum.reverse(messages), &is_struct(&1, Response)) do
      nil -> ""
      response -> Response.text(response)
    end
  end

  defp column(title, items) do
    Kino.Layout.grid([
      Kino.Text.new(title, style: [font_weight: :bold]) | Enum.map(items, &Kino.Text.new/1)
    ])
  end

  defp display(text) when is_binary(text), do: text
  defp display(value), do: inspect(value, pretty: true, limit: 30, printable_limit: 4_000)
end
