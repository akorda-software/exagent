defmodule KinoExAgent do
  @moduledoc stability: :candidate
  @moduledoc """
  Render ExAgent runs and conversations in a trusted Livebook session.

  Loading this package installs `Kino.Render` implementations for
  `ExAgent.Result`, `ExAgent.Message.Response` and `ExAgent.Event`.
  """

  alias ExAgent.{Event, Result}
  alias ExAgent.Message.Response
  alias KinoExAgent.PlaygroundSession

  @doc """
  Build a Kino view of a terminal result, raw model response or event.

  Results display successful output, token counts, and qualified cost. Responses
  display the answer as text. Events use ExAgent's content-free projection.
  Use `chat/2` to display a conversation with protected output.
  """
  @spec view(Result.t() | Response.t() | Event.t()) :: Kino.Layout.t() | Kino.Text.t()
  def view(%Result{usage: usage} = result) do
    summary =
      """
      Run #{result.status} · #{result.request_count} model requests · #{result.tool_calls} tool calls
      Tokens · input #{usage.input_tokens || "unknown"} · output #{usage.output_tokens || "unknown"} · #{result.usage_status}
      Estimated cost · #{cost(result)}
      """
      |> String.trim_trailing()

    if result.status == :succeeded,
      do: Kino.Layout.grid([label(summary), text(result.output)]),
      else: label(summary)
  end

  def view(%Response{} = response) do
    summary = "Model response · #{response.finish_reason || :unknown}"
    Kino.Layout.grid([label(summary), Kino.Text.new(Response.text(response))])
  end

  def view(%Event{} = event) do
    event = Event.strip_content(event)
    summary = "#{event.source} · #{event.type} · event #{event.seq}"
    Kino.Layout.grid([label(summary), text(event.payload)])
  end

  @doc """
  Mount an interactive chat for an already authorized Server PID.

  The widget shows recent history, eligible answer and narration previews,
  and the conversation status. It submits one turn at a time with no queue.
  The cell owns the reader. Re-evaluate it after resolving a new owner.
  Each notebook collaborator can submit with the optional trusted `:deps`.
  """
  @spec chat(pid(), keyword()) :: Kino.Layout.t()
  def chat(server, opts \\ []) when is_pid(server) do
    opts = Keyword.validate!(opts, [:deps])
    transcript = Kino.Frame.new(placeholder: false)
    activity = Kino.Frame.new(placeholder: false)

    form =
      Kino.Control.form(
        [prompt: Kino.Input.textarea("Message")],
        submit: "Send",
        reset_on_submit: true
      )

    Kino.start_child!({KinoExAgent.ChatSession, {server, transcript, activity, form, opts}})
    Kino.Layout.grid([transcript, activity, form])
  end

  @doc """
  Mount a candidate structured-output playground in a trusted Livebook.

  Preview displays the projected request and compares JSON Schema and compact
  instructions for prompted output. Run dispatches the prompt with the selected
  format, repair and strict settings, then displays the raw answer, validation
  outcome, selected branch and output checks when present. Stream also shows
  draft structured output as it arrives. The final result includes a copyable
  evaluation case. Supply `:deps` for the agent and an optional `:cassette_path`
  to record the latest buffered run at that path. A cassette hides the Stream action.
  """
  @spec playground(ExAgent.t(), keyword()) :: Kino.Layout.t()
  def playground(%ExAgent{} = agent, opts \\ []) do
    opts = Keyword.validate!(opts, [:deps, :cassette_path])

    case opts[:cassette_path] do
      nil -> :ok
      path when is_binary(path) and byte_size(path) > 0 -> :ok
      _ -> raise ArgumentError, "expected :cassette_path to be a non-empty path"
    end

    preview = Kino.Frame.new(placeholder: false)
    result = Kino.Frame.new(placeholder: false)
    form = Kino.Control.form(PlaygroundSession.fields(agent, opts), submit: "Apply")
    Kino.start_child!({PlaygroundSession, {agent, form, preview, result, opts}})
    Kino.Layout.grid([form, preview, result])
  end

  defp cost(%Result{cost_status: :known, cost_cents: cents}) when is_number(cents),
    do: "#{cents} cents"

  defp cost(%Result{usage: usage}) do
    case get_in(usage.accounting, ["cost", "subtotal_cents"]) do
      cents when is_number(cents) -> "#{cents} cents (known subtotal)"
      _ -> "unknown"
    end
  end

  defp label(value), do: Kino.Text.new(value, style: [font_weight: :bold])
  defp text(value) when is_binary(value), do: Kino.Text.new(value)

  defp text(value),
    do: Kino.Text.new(inspect(value, pretty: true, limit: 30, printable_limit: 4_000))
end

defimpl Kino.Render, for: [ExAgent.Result, ExAgent.Message.Response, ExAgent.Event] do
  def to_livebook(value), do: value |> KinoExAgent.view() |> Kino.Render.to_livebook()
end
