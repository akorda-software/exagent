defmodule KinoExAgent.PlaygroundSession do
  @moduledoc false
  use GenServer, restart: :temporary

  alias ExAgent.{Fixture, Model, ModelProfile, Result, RunError}
  alias ExAgent.Eval.Case, as: EvalCase
  alias ExAgent.Message.{Part, Request, Response}

  @draft_refresh_ms 100
  @output_choices [:output_schema_format, :output_repair, :output_strict]

  def fields(agent, opts \\ []) do
    actions = [preview: "Preview", run: "Run"]
    actions = if opts[:cassette_path], do: actions, else: actions ++ [stream: "Stream"]

    fields = [
      prompt: Kino.Input.textarea("Prompt"),
      action: Kino.Input.select("Action", actions)
    ]

    structured? = agent.output not in [:text, [:text]]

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
      if structured? do
        [
          output_repair:
            Kino.Input.select("Repair", [none: "None", lenient: "Lenient"],
              default: agent.output_repair
            )
        ]
      else
        []
      end

    strict =
      if structured? and
           agent.output_mode in ModelProfile.strict_output_modes(Model.profile(agent.model)) do
        [
          output_strict:
            Kino.Input.select("Strict output", [{false, "Default"}, {true, "Strict"}],
              default: agent.output_strict
            )
        ]
      else
        []
      end

    fields ++ formats ++ repairs ++ strict
  end

  def start_link(args), do: GenServer.start_link(__MODULE__, args)

  @impl true
  def init({agent, form, preview, result, opts}) do
    :ok = Kino.Control.subscribe(form, :playground)
    {:ok, %{agent: agent, preview: preview, result: result, opts: opts, stream: nil}}
  end

  @impl true
  def handle_info({:playground, %{type: :submit, data: %{prompt: prompt} = data}}, state)
      when is_binary(prompt) do
    run_opts = Keyword.take(state.opts, [:deps]) ++ Map.to_list(Map.take(data, @output_choices))
    :ok = Kino.Frame.render(state.preview, preview_view(state.agent, prompt, run_opts))

    {:noreply, perform(data[:action], state, prompt, run_opts)}
  end

  def handle_info({ref, :draft, output}, %{stream: %{ref: ref}} = state) do
    :ok = Kino.Frame.render(state.result, column("Draft output", [display(output)]))
    {:noreply, state}
  end

  def handle_info({ref, :terminal, terminal}, %{stream: %{ref: ref} = stream} = state) do
    Process.demonitor(stream.monitor, [:flush])

    view =
      case terminal do
        {:raised, message} -> Kino.Text.new("Run error: #{message}")
        terminal -> result_view(state.agent, stream.prompt, terminal, nil, nil)
      end

    :ok = Kino.Frame.render(state.result, view)
    {:noreply, %{state | stream: nil}}
  end

  def handle_info({:DOWN, monitor, :process, _, _}, %{stream: %{monitor: monitor}} = state) do
    :ok = Kino.Frame.render(state.result, Kino.Text.new("Stream ended without a result"))
    {:noreply, %{state | stream: nil}}
  end

  def handle_info(_, state), do: {:noreply, state}

  defp perform(:run, state, prompt, opts) do
    state = stop_stream(state)
    :ok = Kino.Frame.render(state.result, Kino.Text.new("Running…"))

    :ok =
      Kino.Frame.render(
        state.result,
        run_view(state.agent, prompt, opts, state.opts[:cassette_path])
      )

    state
  end

  defp perform(:stream, state, prompt, opts) do
    if state.opts[:cassette_path] do
      perform(:preview, state, prompt, opts)
    else
      state = stop_stream(state)
      :ok = Kino.Frame.render(state.result, Kino.Text.new("Streaming…"))
      start_stream(state, prompt, opts)
    end
  end

  defp perform(_, state, _prompt, _opts) do
    if is_nil(state.stream), do: Kino.Frame.clear(state.result)
    state
  end

  defp start_stream(state, prompt, opts) do
    owner = self()
    ref = make_ref()
    agent = state.agent

    case Kino.start_child(
           {Task,
            fn ->
              terminal = stream(agent, prompt, opts, owner, ref)
              send(owner, {ref, :terminal, terminal})
            end}
         ) do
      {:ok, pid} ->
        %{state | stream: %{ref: ref, pid: pid, monitor: Process.monitor(pid), prompt: prompt}}

      {:error, _} ->
        :ok = Kino.Frame.render(state.result, Kino.Text.new("Could not start the stream"))
        state
    end
  end

  defp stop_stream(%{stream: nil} = state), do: state

  defp stop_stream(%{stream: stream} = state) do
    Process.demonitor(stream.monitor, [:flush])
    Process.exit(stream.pid, :kill)
    %{state | stream: nil}
  end

  defp stream(agent, prompt, opts, owner, ref) do
    agent
    |> ExAgent.run_stream(prompt, opts ++ [stream_text: true, tool_call_deltas: true])
    |> Enum.reduce_while(System.monotonic_time(:millisecond), fn
      {:output_partial, %{output: output}}, next_refresh ->
        now = System.monotonic_time(:millisecond)

        if now >= next_refresh do
          send(owner, {ref, :draft, output})
          {:cont, now + @draft_refresh_ms}
        else
          {:cont, next_refresh}
        end

      {:result, result}, _ ->
        {:halt, {:ok, result}}

      {:error, error}, _ ->
        {:halt, {:error, error}}

      _, next_refresh ->
        {:cont, next_refresh}
    end)
  rescue
    error -> {:raised, Exception.message(error)}
  end

  defp preview_view(%ExAgent{output_mode: :prompted} = agent, prompt, opts) do
    json = preview(agent, prompt, Keyword.put(opts, :output_schema_format, :json_schema))
    compact = preview(agent, prompt, Keyword.put(opts, :output_schema_format, :compact))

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

    policy =
      if preview.output.mode == :text do
        []
      else
        [
          "Strict · #{preview.output.strict}",
          "Wire schema\n#{display(preview.output.wire_schema)}"
        ]
      end

    column(title, [measures] ++ preview.instructions ++ schema ++ policy ++ inputs)
  end

  defp request_view(title, {:error, reason}), do: column(title, [display(reason)])

  defp run_view(agent, prompt, opts, path) do
    with {:ok, terminal, saved} <- run(agent, prompt, opts, path) do
      result_view(agent, prompt, terminal, saved, path)
    else
      {:error, reason} -> column("Run error", [display(reason)])
    end
  rescue
    error -> Kino.Text.new("Run error: #{Exception.message(error)}")
  end

  defp result_view(agent, prompt, terminal, saved, path) do
    {result, validation} =
      case terminal do
        {:ok, result} -> {result, display(result.output)}
        {:error, %RunError{partial: result} = error} -> {result, Exception.message(error)}
      end

    name = if path, do: Path.basename(path), else: agent.name || "playground"

    views = [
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
