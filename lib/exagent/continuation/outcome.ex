defmodule ExAgent.Continuation.Outcome do
  @moduledoc false
  alias ExAgent.Continuation.Record
  alias ExAgent.Message

  def hash(bytes) when is_binary(bytes) do
    with {:ok, data} <- Jason.decode(bytes), do: Record.digest(data)
  end

  def hash(%Message.Part.ToolReturn{} = part), do: part |> encode() |> hash()

  # A checked refusal changes the public result of a confirmed success. It
  # cannot turn that receipt into an unknown effect or introduce new content.
  def final_status?(status, status, _part), do: true

  def final_status?(
        "succeeded",
        "tool_error",
        %Message.Part.ToolReturn{status: :tool_error} = part
      ),
      do:
        ExAgent.Tool.Result.rejection_notice?(part.content) or
          (is_nil(part.content) and not is_nil(part.payload_omitted))

  def final_status?(_, _, _), do: false

  def encode(part), do: Message.to_json([%Message.Request{parts: [part]}])

  def call_hash(call) do
    bytes = Message.to_json([%Message.Response{parts: [call]}])
    hash(bytes)
  end

  def model(response, model_data, available? \\ true)

  def model(response_json, model_data, available?) when is_binary(response_json) do
    {:ok, response_hash} = hash(response_json)
    {:ok, state_hash} = Record.digest(model_data)

    %{
      "status" => "succeeded",
      "data" => %{
        "runtime_model_version" => 1,
        "response_hash" => response_hash,
        "model_state_hash" => if(available?, do: state_hash),
        "state_available" => available?
      }
    }
  end

  def model(response, model_data, available?),
    do: model(Message.to_json([response]), model_data, available?)

  def model_valid?(data),
    do:
      Record.exact?(
        data,
        ~w(runtime_model_version response_hash model_state_hash state_available)
      ) and
        data["runtime_model_version"] == 1 and hash?(data["response_hash"]) and
        is_boolean(data["state_available"]) and
        if(data["state_available"],
          do: hash?(data["model_state_hash"]),
          else: is_nil(data["model_state_hash"])
        )

  def model_tagged?(data), do: is_map(data) and Map.has_key?(data, "runtime_model_version")

  def new(part, phase \\ "raw", raw_hash \\ nil) do
    with {:ok, hash} <- hash(part) do
      {:ok,
       %{
         "status" => Atom.to_string(part.status),
         "data" => %{
           "runtime_outcome_version" => 1,
           "phase" => phase,
           "raw_hash" => raw_hash || hash,
           "result_hash" => hash
         }
       }}
    end
  end

  def valid?(%{"runtime_outcome_version" => 1} = data) do
    fields = ~w(runtime_outcome_version phase raw_hash result_hash)
    fields = fields ++ Enum.filter(~w(control guardrail), &Map.has_key?(data, &1))

    Record.exact?(data, fields) and
      data["phase"] in ~w(raw final) and hash?(data["raw_hash"]) and hash?(data["result_hash"]) and
      (data["phase"] == "final" or data["raw_hash"] === data["result_hash"]) and
      control_valid?(data) and
      (not Map.has_key?(data, "guardrail") or
         (data["phase"] == "final" and is_map(data["guardrail"])))
  end

  def valid?(_), do: false

  def with_control(outcome, nil), do: outcome

  def with_control(outcome, {retry, error}),
    do:
      put_in(outcome, ~w(data control), %{
        "retry" => retry,
        "fatal" => not retry and not is_nil(error)
      })

  def with_guardrail(outcome, nil), do: outcome
  def with_guardrail(outcome, cert), do: put_in(outcome, ~w(data guardrail), cert)

  defp control_valid?(%{"control" => control, "phase" => "final"}) do
    Record.exact?(control, ~w(retry fatal)) and
      is_boolean(control["retry"]) and is_boolean(control["fatal"]) and
      not (control["retry"] and control["fatal"])
  end

  defp control_valid?(data), do: not Map.has_key?(data, "control")

  def hash?(value), do: is_binary(value) and Regex.match?(~r/\A[0-9a-f]{64}\z/, value)

  @max_meta_bytes 65_536

  # The confirmed return of a deferred tool: the callable ran and handed its work
  # to the host. 2.x readers reject this data and the "deferred" status exactly.
  def deferred(spec) do
    with true <- deferral_spec?(spec),
         {:ok, raw_hash} <- Record.digest(spec) do
      {:ok,
       %{
         "status" => "deferred",
         "data" =>
           Map.merge(spec, %{
             "phase" => "deferred",
             "deferral_version" => 1,
             "raw_hash" => raw_hash
           })
       }}
    else
      _ -> {:error, :invalid_deferral}
    end
  end

  def deferred_tagged?(data), do: is_map(data) and Map.has_key?(data, "deferral_version")

  def deferred?(%{"phase" => "deferred", "deferral_version" => 1, "raw_hash" => hash} = data) do
    spec = Map.drop(data, ~w(phase deferral_version raw_hash))
    deferral_spec?(spec) and Record.digest(spec) == {:ok, hash}
  end

  def deferred?(_), do: false

  def deferral_spec?(%{"kind" => "timer", "wake_at" => at, "meta" => meta} = spec),
    do: map_size(spec) == 3 and Record.timestamp?(at) and meta?(meta)

  def deferral_spec?(%{"kind" => kind, "meta" => meta} = spec) when kind in ~w(external input),
    do: map_size(spec) == 2 and meta?(meta)

  def deferral_spec?(_), do: false

  def meta?(meta) do
    is_map(meta) and not is_struct(meta) and
      case Record.canonical(meta) do
        {:ok, bytes} -> byte_size(bytes) <= @max_meta_bytes
        _ -> false
      end
  end

  def max_meta_bytes, do: @max_meta_bytes

  # A host-supplied raw result bound to its deferral by `deferred_hash`, the
  # digest of the deferred outcome data. Finalization drops the binding.
  def supplied(part, deferred_hash) do
    with {:ok, outcome} <- new(part, "raw"),
         do: {:ok, put_in(outcome, ["data", "deferred_hash"], deferred_hash)}
  end

  def supplied?(data) do
    is_map(data) and hash?(data["deferred_hash"]) and data["phase"] == "raw" and
      (not Map.has_key?(data, "supplied_revision") or Record.positive?(data["supplied_revision"])) and
      valid?(Map.drop(data, ~w(deferred_hash supplied_revision)))
  end

  def tagged?(data), do: is_map(data) and Map.has_key?(data, "runtime_outcome_version")
end
