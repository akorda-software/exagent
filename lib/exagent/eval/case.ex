defmodule ExAgent.Eval.Case do
  @moduledoc stability: :stable
  @moduledoc """
  One evaluation case: a name, the input and what to expect.

  **Stability — Stable.**
  """

  alias ExAgent.{Continuation, Options, Result, RunError}
  alias ExAgent.Continuation.{FailureEvidence, Record}
  alias ExAgent.Eval.Online
  alias ExAgent.Message.{Part, Request, Response}
  alias ExAgent.Tool.JSON

  defstruct [:name, :input, :expected, :version, metadata: %{}, run_opts: []]

  @type t :: %__MODULE__{
          name: String.t(),
          input: term(),
          expected: term(),
          version: String.t() | nil,
          metadata: map(),
          run_opts: keyword()
        }

  @typedoc stability: :candidate
  @type source ::
          Result.t()
          | RunError.t()
          | {:ok, Result.t() | Continuation.run_details()}
          | {:result, Result.t()}
          | {:error, RunError.t()}
          | Continuation.run_details()
          | Online.sample()

  @typedoc stability: :candidate
  @type redactor :: (:input | :expected | :output, term() -> {:ok, term()} | :drop)

  @run_statuses [:succeeded, :failed, :cancelled]
  @c7_statuses [:completed, :failed, :cancelled, :denied, :expired]
  @online_statuses @run_statuses ++ [:cancelled_before_start, :denied, :expired]
  @sources [:run, :continuation, :online]
  @format "exagent.eval_case"
  @map_fields ~w(format version name input expected case_version metadata captured)
  @new_options [:expected, :metadata, :run_opts, :version]

  @doc validated_options: {@new_options, []}, candidate_variants: [:scenario]
  @doc """
  Build a case. Options: `:expected` (what evaluators compare against),
  `:metadata` (any map, for custom evaluators) and `:run_opts` (merged into the
  run options for this case, for example `deps:`). Unknown or duplicate
  options raise `ArgumentError`. An agent target takes an `ExAgent` prompt.
  Pass a candidate `ExAgent.Eval.Scenario` for a scripted conversation.
  A function target defines its own input type.

  Supply a non-secret `:version` when case data or configuration contains
  opaque values such as callbacks or process references. Change the version
  whenever those values' behavior changes. Without it, the case can still run
  and score, but its provenance is incomplete for baseline comparisons.
  """
  @spec new(String.t(), term(), keyword()) :: t()
  def new(name, input, opts \\ []) when is_binary(name) do
    Options.validate!(opts, "Eval.Case", @new_options)

    %__MODULE__{
      name: name,
      input: input,
      expected: Keyword.get(opts, :expected),
      version: Keyword.get(opts, :version),
      metadata: Keyword.get(opts, :metadata, %{}),
      run_opts: Keyword.get(opts, :run_opts, [])
    }
    |> validate!()
  end

  @doc """
  Encode a case as a versioned JSON map. The input, expected value and
  metadata must be JSON data. Object keys are normalized to strings.
  Captured cases preserve their observation metadata on a round trip.
  The case must have empty run options. Supply host dependencies and
  executable configuration separately when running it.
  """
  @spec to_map(t()) :: {:ok, map()} | {:error, :invalid_case}
  def to_map(%__MODULE__{run_opts: [], metadata: metadata} = entry)
      when is_map(metadata) and not is_struct(metadata) do
    {metadata, captured?} = encode_metadata(metadata)

    encode_case(%{
      "format" => @format,
      "version" => 1,
      "name" => entry.name,
      "input" => entry.input,
      "expected" => entry.expected,
      "case_version" => entry.version,
      "metadata" => metadata,
      "captured" => captured?
    })
  end

  def to_map(_), do: {:error, :invalid_case}

  @doc "Decode the versioned document produced by `to_map/1`."
  @spec from_map(map()) :: {:ok, t()} | {:error, :invalid_case | :unsupported_case_version}
  def from_map(%{"format" => @format, "version" => version}) when version !== 1,
    do: {:error, :unsupported_case_version}

  def from_map(%{"format" => @format, "version" => 1} = doc) do
    with true <- Record.exact?(doc, @map_fields),
         {:ok, doc} <- encode_case(doc),
         {:ok, metadata} <- decode_metadata(doc["metadata"], doc["captured"]) do
      {:ok,
       new(doc["name"], doc["input"],
         expected: doc["expected"],
         version: doc["case_version"],
         metadata: metadata
       )}
    else
      _ -> {:error, :invalid_case}
    end
  end

  def from_map(_), do: {:error, :invalid_case}

  defp encode_case(%{"name" => name, "case_version" => version} = doc) do
    with true <- is_binary(name) and (is_nil(version) or Record.text?(version)),
         {:ok, data} <- JSON.normalize(doc) do
      {:ok, data}
    else
      _ -> {:error, :invalid_case}
    end
  end

  defp encode_metadata(%{source: source, status: status} = metadata)
       when source in @sources and status in @online_statuses do
    if Map.keys(metadata) -- [:source, :status, :observed_output, :capture] == [] do
      {Map.merge(metadata, %{source: Atom.to_string(source), status: Atom.to_string(status)}),
       true}
    else
      {metadata, false}
    end
  end

  defp encode_metadata(metadata), do: {metadata, false}

  defp decode_metadata(metadata, false) when is_map(metadata), do: {:ok, metadata}

  defp decode_metadata(%{"source" => source, "status" => status} = metadata, true) do
    with true <- Map.keys(metadata) -- ~w(source status observed_output capture) == [],
         kind when not is_nil(kind) <- Enum.find(@sources, &(Atom.to_string(&1) == source)),
         state when not is_nil(state) <-
           Enum.find(@online_statuses, &(Atom.to_string(&1) == status)) do
      observation = %{source: kind, status: state}

      {:ok,
       Enum.reduce([:observed_output, :capture], observation, fn field, acc ->
         case Map.fetch(metadata, Atom.to_string(field)) do
           {:ok, value} -> Map.put(acc, field, value)
           :error -> acc
         end
       end)}
    else
      _ -> {:error, :invalid_case}
    end
  end

  defp decode_metadata(_, _), do: {:error, :invalid_case}

  @doc stability: :candidate
  @doc """
  Build a regression case from a settled agent terminal without running the agent.

  The source can be a run result, a run error with a settled partial result,
  a value from `ExAgent.run/3` or its stream terminal, an agent record read with
  `ExAgent.Continuation.get/2`, or the sample passed to an
  [Online evaluator](testing.md#sample-confirmed-terminals).

  Supply a non-secret `:name` and an explicit `:redact` callback of arity two.
  The callback receives `:input`, `:expected` or `:output` and the corresponding
  value. Return `{:ok, replacement}` or `:drop`. The replacement input must be a
  valid agent prompt. Expected and observed outputs must be JSON data. Object
  keys are normalized to strings. Callback failures return
  `{:error, {:redaction_failed, field}}` without the value or exception.

  Pass `:input` to supply a prompt separately. A C7 summary needs this option.
  With diagnostics enabled on the trusted C7 read, the retained prompt of
  that run can supply it. A successful diagnostic record also provides its
  retained accepted answer, when available. Guarded answers use the accepted
  display text, which can contain JSON text for structured output. A run
  needs an explicit prompt if its starting user
  request is absent from the retained history. For an Online sample, an empty
  input can also mean content was absent. Supply `input: ""` to use an empty prompt.
  A missing or dropped input returns `{:error, :missing_input}`.

  Pass `:expected` for the intended answer. An Online sample can supply it when
  the offer authorized it. The observed answer goes to `metadata.observed_output`
  after redaction. Metadata also records the source and terminal status.
  The case carries no model, receipt, transcript, run options or callback.
  Use `:version` as in `new/3`. Null or dropped optional values are omitted.

  Pauses and unsettled attempts return `{:error, :unconfirmed_terminal}`.
  A C7 workflow record returns `{:error, {:unsupported, :continuation_workflow}}`.
  Invalid options raise `ArgumentError` before the redactor runs.

  To reproduce offline, [record a version 1 fixture](testing.md#turn-a-production-failure-into-a-ci-case)
  with an explicit test model and tool substitutes. A terminal captures an
  outcome and the retained history. Fixture matching needs the full model
  requests made by the test harness.
  """
  @spec from_run(source(), keyword()) ::
          {:ok, t()}
          | {:error,
             :unconfirmed_terminal
             | :missing_input
             | {:redaction_failed, :input | :expected | :output}
             | {:unsupported, :continuation_workflow}}
  def from_run(source, opts) do
    label = "Eval.Case.from_run"

    opts =
      Options.validate!(opts, label, [:name, :redact, :input, :expected, :version], [
        :name,
        :redact
      ])

    redact = opts[:redact]
    Options.check!(Record.text?(opts[:name]), label, :name, "1 to 512 UTF-8 bytes")
    Options.check!(is_function(redact, 2), label, :redact, "a function of arity 2")
    draft = new(:binary.copy(opts[:name]), nil, version: opts[:version])

    with {:ok, kind, status, details} <- observe(source),
         input = Keyword.get_lazy(opts, :input, fn -> content(:input, details) end),
         {:ok, input} when not is_nil(input) <- redact_value(:input, input, redact),
         expected = Keyword.get_lazy(opts, :expected, fn -> content(:expected, details) end),
         {:ok, expected} <- redact_value(:expected, expected, redact),
         {:ok, output} <- redact_value(:output, content(:output, details), redact) do
      metadata = %{source: kind, status: status}

      metadata =
        if is_nil(output), do: metadata, else: Map.put(metadata, :observed_output, output)

      {:ok,
       %{
         draft
         | input: input,
           expected: expected,
           metadata: metadata,
           version: copy_json(draft.version)
       }}
    else
      {:ok, nil} -> {:error, :missing_input}
      {:error, _} = error -> error
    end
  end

  defp observe({:ok, value}), do: observe(value)
  defp observe({:result, %Result{} = value}), do: observe(value)
  defp observe({:error, %RunError{} = value}), do: observe(value)

  defp observe(%RunError{reason: reason, partial: %Result{status: status} = result})
       when reason != :superseded and status in [:failed, :cancelled],
       do: observe(result)

  defp observe(
         %Result{status: status, continuation_checkpoint: nil, continuation: continuation} =
           result
       )
       when status in @run_statuses and (status == :succeeded or is_nil(continuation)) do
    if status != :succeeded and unconfirmed_tool?(result.new_messages),
      do: {:error, :unconfirmed_terminal},
      else: {:ok, :run, status, result}
  end

  defp observe(%{kind: kind}) when kind in [:composition, :flow],
    do: {:error, {:unsupported, :continuation_workflow}}

  defp observe(%{kind: :agent, status: status, effects: effects, pending: 0} = details)
       when status in @c7_statuses and is_list(effects) do
    if not List.improper?(effects) and Enum.all?(effects, &settled_effect?/1) do
      status = if status == :completed, do: :succeeded, else: status
      {:ok, :continuation, status, %{c7: continuation_content(details)}}
    else
      {:error, :unconfirmed_terminal}
    end
  end

  defp observe(
         %{case: %__MODULE__{}, result: %{status: status}, online: %{tools_complete: _}} = sample
       )
       when status in @online_statuses,
       do: {:ok, :online, status, sample}

  defp observe(_), do: {:error, :unconfirmed_terminal}

  defp unconfirmed_tool?(messages) do
    Enum.any?(messages, fn
      %Request{parts: parts} -> Enum.any?(parts, &match?(%Part.ToolReturn{status: :unknown}, &1))
      _ -> false
    end)
  end

  defp settled_effect?(%{state: :retired}), do: true

  defp settled_effect?(%{state: :confirmed, status: status}),
    do: status not in [:unknown, :deferred]

  defp settled_effect?(_), do: false

  defp content(:input, %Result{new_messages: [request | _], run_id: id}),
    do: prompt(request, id)

  defp content(field, %{c7: data}), do: Map.get(data, field)
  defp content(:input, %{case: %{input: input}}) when input != "", do: input
  defp content(:expected, %{case: %{expected: expected}}), do: expected
  defp content(:output, %Result{status: :succeeded, output: output}), do: output
  defp content(:output, %{online: _, output: output}), do: output
  defp content(_, _), do: nil

  defp continuation_content(%{
         status: status,
         run_id: run,
         record_id: record_id,
         revision: revision,
         record:
           %{
             "record_id" => record_id,
             "revision" => revision,
             "execution" => %{
               "run_id" => run,
               "state" => state,
               "progress" => %{"runtime" => %{"first_new_message_index" => index}}
             },
             "snapshot" => %{"message_history" => _} = snapshot
           } = record
       })
       when is_integer(index) and index >= 0 do
    with {:ok, messages} <- FailureEvidence.history(record) do
      input = prompt(Enum.at(messages, index), run)

      output =
        if status == :completed and state == "completed" and not is_nil(input) do
          accepted_output(snapshot, messages, index)
        end

      %{input: input, output: output}
    else
      _ -> %{}
    end
  end

  defp continuation_content(_), do: %{}

  @doc false
  def retained_c7_prompt(details), do: continuation_content(details)[:input]

  defp accepted_output(%{"output_guarded" => false}, messages, _index) do
    case List.last(messages) do
      %Response{payload_omitted: nil} = response ->
        if Enum.any?(response.parts, &Part.Text.answer?/1), do: Response.text(response)

      _ ->
        nil
    end
  end

  defp accepted_output(snapshot, messages, index) do
    last = length(messages) - 1

    case List.last(snapshot["accepted_rows"] || []) do
      [^last, text] when last > index -> text
      _ -> nil
    end
  end

  @doc false
  def prompt(%Request{run_id: run_id, parts: parts}, run_id) do
    case Enum.reject(parts, &is_struct(&1, Part.System)) do
      [%Part.User{content: input}] -> input
      _ -> nil
    end
  end

  def prompt(_, _), do: nil

  @doc false
  def redact_value(_, nil, _), do: {:ok, nil}

  def redact_value(field, value, fun) do
    case fun.(field, value) do
      :drop ->
        {:ok, nil}

      {:ok, replacement} ->
        case normalize(field, replacement) do
          {:ok, value} -> {:ok, copy_json(value)}
          {:error, _} -> {:error, {:redaction_failed, field}}
        end

      _ ->
        {:error, {:redaction_failed, field}}
    end
  rescue
    _ -> {:error, {:redaction_failed, field}}
  catch
    _, _ -> {:error, {:redaction_failed, field}}
  end

  defp normalize(:input, value), do: Part.User.normalize_content(value)
  defp normalize(_, value), do: JSON.normalize(value)

  # A redactor may return slices of a larger binary. Detach those slices
  # so the case retains only the bytes selected by the host.
  defp copy_json(value) when is_binary(value), do: :binary.copy(value)
  defp copy_json(value) when is_list(value), do: Enum.map(value, &copy_json/1)

  defp copy_json(value) when is_map(value),
    do: Map.new(value, fn {key, item} -> {copy_json(key), copy_json(item)} end)

  defp copy_json(value), do: value

  @doc false
  def validate!(%__MODULE__{} = entry, position \\ 1) do
    unless is_binary(entry.name),
      do: raise(ArgumentError, "name of Eval case ##{position} must be a binary")

    unless Keyword.keyword?(entry.run_opts),
      do:
        raise(
          ArgumentError,
          "invalid run options for case #{inspect(entry.name)}: run_opts must be a keyword list"
        )

    unless is_map(entry.metadata),
      do: raise(ArgumentError, "metadata for case #{inspect(entry.name)} must be a map")

    Options.check!(
      is_nil(entry.version) or Record.text?(entry.version),
      "Eval.Case",
      :version,
      "nil or a bounded identifier"
    )

    entry
  end
end
