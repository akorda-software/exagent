defmodule ExAgent.Coordination.Signal do
  @moduledoc stability: :candidate
  @moduledoc """
  Lightweight domain signal envelope for coordination routing and actors.

  **Stability — Candidate.**

  `ExAgent.Coordination.Signal` represents a **domain input** directed to
  coordinating actors, as opposed to `ExAgent.Event`, which represents a
  runtime **execution fact** emitted by a run, server, or session. The two
  envelopes serve different directions and are never converted implicitly.

  ## Envelope fields

    * `id` — opaque generated identifier (`"sig_..."`) unless supplied explicitly.
    * `type` — hierarchical dot-separated string whose segments match
      `[A-Za-z0-9_-]+` (for example `"order.eu.paid"`). Wildcards (`*`, `**`),
      empty segments, whitespace, and atoms are rejected.
    * `source` — optional origin string (for example `"/webhook/stripe"`).
    * `subject` — optional logical entity key (for example `"order-17"`).
    * `time` — UTC `DateTime` timestamp (defaults to `DateTime.utc_now/0`). A
      supplied `DateTime` in another zone is converted to the same instant in UTC.
    * `correlation_id` — optional end-to-end correlation identifier.
    * `causation_id` — optional identifier of the signal that caused this one.
    * `data` — signal payload term (defaults to `%{}`).
    * `metadata` — auxiliary metadata map (defaults to `%{}`). If a W3C
      `traceparent` is present, it is carried under `metadata[:traceparent]`.
      `Signal` never creates or mutates OpenTelemetry spans.

  ## Actor bridge contract

  When a `%ExAgent.Coordination.Signal{}` is delivered to an actor, delivery
  uses a fixed subscription-declared atom (by default `:signal`), i.e.
  `handle_signal(:signal, %Signal{}, state)`. Dynamic `type` strings are never
  converted to atoms.

      {:ok, paid} = ExAgent.Coordination.Signal.new("order.eu.paid", %{"amount" => 4_200}, subject: "order-17")
      shipped = ExAgent.Coordination.Signal.child!(paid, "order.eu.shipped", %{"carrier" => "ups"})

  See [Signals, Bus, Journal and webhooks](signals.md).
  """

  alias ExAgent.Options

  @fields [
    :id,
    :type,
    :source,
    :subject,
    :time,
    :correlation_id,
    :causation_id,
    :data,
    :metadata
  ]

  @derive {Jason.Encoder, only: @fields}

  @enforce_keys [:id, :type, :time]
  defstruct [
    :id,
    :type,
    :source,
    :subject,
    :time,
    :correlation_id,
    :causation_id,
    data: %{},
    metadata: %{}
  ]

  @new_options [
    :id,
    :source,
    :subject,
    :time,
    :correlation_id,
    :causation_id,
    metadata: %{}
  ]

  @child_options [
    :id,
    :source,
    :subject,
    :time,
    :correlation_id,
    metadata: %{}
  ]

  @correlation_metadata_keys [:traceparent, :correlation_id, :causation_id]
  @type_regex ~r/\A[A-Za-z0-9_-]+(?:\.[A-Za-z0-9_-]+)*\z/

  @type t :: %__MODULE__{
          id: String.t(),
          type: String.t(),
          source: String.t() | nil,
          subject: String.t() | nil,
          time: DateTime.t(),
          correlation_id: String.t() | nil,
          causation_id: String.t() | nil,
          data: term(),
          metadata: map()
        }

  @type option ::
          {:id, String.t()}
          | {:source, String.t() | nil}
          | {:subject, String.t() | nil}
          | {:time, DateTime.t()}
          | {:correlation_id, String.t() | nil}
          | {:causation_id, String.t() | nil}
          | {:metadata, map()}

  @type child_option ::
          {:id, String.t()}
          | {:source, String.t() | nil}
          | {:subject, String.t() | nil}
          | {:time, DateTime.t()}
          | {:correlation_id, String.t() | nil}
          | {:metadata, map()}

  @type cloudevent_error ::
          :invalid_attribute
          | :invalid_json
          | :too_large
          | :unrepresentable
          | :unsupported_version
          | :unsupported_content

  @doc """
  Encodes a signal as a string-keyed CloudEvents 1.0 map. Supply a URI-reference
  source and JSON data. Scalar metadata with CloudEvents names becomes extension
  attributes. Other string-keyed JSON metadata travels in a JSON string extension
  named `exagentmetadata`. The native `:traceparent` key retains its identity.
  Returns a bounded error for an unrepresentable envelope or data term.
  `:max_bytes` bounds its JSON representation (default 1 MiB).
  """
  @doc validated_options: {[max_bytes: 1_048_576], []}
  @spec to_cloudevent(t(), keyword()) :: {:ok, map()} | {:error, cloudevent_error()}
  defdelegate to_cloudevent(signal, opts \\ []), to: __MODULE__.CloudEvent, as: :encode

  @doc """
  Reads a structured CloudEvent map or JSON binary, accepting 1.0 and 1.0.x.
  Requires an explicit time representable by a UTC DateTime. Optional fields,
  extensions and errors are described in the
  [signals guide](signals.md#exchange-cloudevents). Binary length
  is checked against `:max_bytes` (default 1 MiB) before JSON decoding.
  """
  @doc validated_options: {[max_bytes: 1_048_576], []}
  @spec from_cloudevent(map() | binary(), keyword()) :: {:ok, t()} | {:error, cloudevent_error()}
  defdelegate from_cloudevent(input, opts \\ []), to: __MODULE__.CloudEvent, as: :decode

  @doc """
  Returns `true` if `type` is a valid hierarchical signal type string.

  A valid type is a non-empty binary of dot-separated ASCII segments matching
  `[A-Za-z0-9_-]+`. Atoms, wildcards, empty segments, and trailing newlines are
  rejected.
  """
  @spec valid_type?(term()) :: boolean()
  def valid_type?(type) when is_binary(type), do: Regex.match?(@type_regex, type)
  def valid_type?(_), do: false

  @doc validated_options: {@new_options, []}
  @doc """
  Builds a validated signal envelope.

  Returns `{:ok, signal}` on success or `{:error, :invalid_type}` when `type`
  is not a valid hierarchical signal type string. Invalid configuration options
  raise `ArgumentError` at the call boundary.
  """
  @spec new(term(), term(), [option()]) :: {:ok, t()} | {:error, :invalid_type}
  def new(type, data \\ %{}, opts \\ []) do
    opts = validate_new_options!(opts, "Coordination.Signal")

    if valid_type?(type) do
      {:ok, build_signal(type, data, opts)}
    else
      {:error, :invalid_type}
    end
  end

  @doc validated_options: {@new_options, []}
  @doc """
  Builds a validated signal envelope, raising `ArgumentError` on an invalid
  `type` or invalid options.
  """
  @spec new!(String.t(), term(), [option()]) :: t()
  def new!(type, data \\ %{}, opts \\ []) do
    case new(type, data, opts) do
      {:ok, signal} ->
        signal

      {:error, :invalid_type} ->
        raise ArgumentError,
              "invalid Coordination.Signal type: expected dot-separated segments matching [A-Za-z0-9_-]+"
    end
  end

  @doc validated_options: {@child_options, []}
  @doc """
  Builds a child signal linked causally to `parent`.

  The child inherits `parent.correlation_id` (falling back to `parent.id` when
  `parent.correlation_id` is `nil`) unless a non-nil `:correlation_id` is
  given, which must be a nonempty UTF-8 string. It sets `causation_id` to `parent.id`, and
  copies `parent.metadata[:traceparent]` verbatim if present and not explicitly
  supplied in the child's `:metadata`.

  Returns `{:ok, signal}` or `{:error, :invalid_type}`. Raises `ArgumentError`
  if `parent` is not a `%ExAgent.Coordination.Signal{}` or if options are
  invalid.
  """
  @spec child(t(), term(), term(), [child_option()]) :: {:ok, t()} | {:error, :invalid_type}
  def child(parent, type, data \\ %{}, opts \\ [])

  def child(%__MODULE__{} = parent, type, data, opts) do
    Options.check!(
      nonempty_text?(parent.id),
      "Coordination.Signal.child",
      :parent,
      "a signal with a nonempty UTF-8 string :id"
    )

    Options.check!(
      is_nil(parent.correlation_id) or nonempty_text?(parent.correlation_id),
      "Coordination.Signal.child",
      :parent,
      "a signal with nil or a nonempty UTF-8 string :correlation_id"
    )

    opts = Options.validate!(opts, "Coordination.Signal.child", @child_options)
    metadata = opts[:metadata]

    Options.check!(
      non_struct_map?(metadata),
      "Coordination.Signal.child",
      :metadata,
      "a map"
    )

    merged_metadata = propagate_traceparent(metadata, parent.metadata)
    # Only nil inherits; any other explicit value is validated by new/3.
    correlation_id =
      case Keyword.get(opts, :correlation_id) do
        nil -> parent.correlation_id || parent.id
        explicit -> explicit
      end

    child_opts =
      opts
      |> Keyword.put(:correlation_id, correlation_id)
      |> Keyword.put(:causation_id, parent.id)
      |> Keyword.put(:metadata, merged_metadata)

    new(type, data, child_opts)
  end

  def child(_parent, _type, _data, _opts) do
    raise ArgumentError,
          "invalid Coordination.Signal.child parent: expected a %ExAgent.Coordination.Signal{}"
  end

  @doc validated_options: {@child_options, []}
  @doc """
  Builds a child signal linked causally to `parent`, raising `ArgumentError` on
  an invalid `parent`, `type`, or options.
  """
  @spec child!(t(), String.t(), term(), [child_option()]) :: t()
  def child!(parent, type, data \\ %{}, opts \\ []) do
    case child(parent, type, data, opts) do
      {:ok, signal} ->
        signal

      {:error, :invalid_type} ->
        raise ArgumentError,
              "invalid Coordination.Signal type: expected dot-separated segments matching [A-Za-z0-9_-]+"
    end
  end

  @doc """
  Returns a copy of `signal` with `data` emptied to `%{}` and `metadata`
  restricted to correlation keys (`:traceparent`, `:correlation_id`,
  `:causation_id`).

  Envelope routing and correlation fields (`id`, `type`, `source`, `subject`,
  `time`, `correlation_id`, `causation_id`) are preserved. Raises
  `ArgumentError` if `signal` is not a `%ExAgent.Coordination.Signal{}`.
  """
  @spec strip_content(t()) :: t()
  def strip_content(%__MODULE__{} = signal) do
    stripped_metadata =
      if non_struct_map?(signal.metadata) do
        for key <- @correlation_metadata_keys,
            {:ok, value} <- [Map.fetch(signal.metadata, key)],
            nonempty_text?(value),
            into: %{} do
          {key, value}
        end
      else
        %{}
      end

    %{signal | data: %{}, metadata: stripped_metadata}
  end

  def strip_content(_) do
    raise ArgumentError,
          "invalid Coordination.Signal.strip_content argument: expected a %ExAgent.Coordination.Signal{}"
  end

  @doc false
  # The envelope that new/3 builds: Bus.publish rejects hand-made structs outside it.
  def valid?(%__MODULE__{} = signal) do
    nonempty_text?(signal.id) and valid_type?(signal.type) and
      match?(%DateTime{time_zone: "Etc/UTC"}, signal.time) and
      Enum.all?(
        [signal.source, signal.subject, signal.correlation_id, signal.causation_id],
        &(is_nil(&1) or nonempty_text?(&1))
      ) and non_struct_map?(signal.metadata)
  end

  def valid?(_), do: false

  defp validate_new_options!(opts, label) do
    opts = Options.validate!(opts, label, @new_options)

    if Keyword.has_key?(opts, :id) do
      Options.check!(nonempty_text?(opts[:id]), label, :id, "a nonempty UTF-8 string")
    end

    for key <- [:source, :subject, :correlation_id, :causation_id] do
      value = Keyword.get(opts, key)

      Options.check!(
        is_nil(value) or nonempty_text?(value),
        label,
        key,
        "nil or a nonempty UTF-8 string"
      )
    end

    if Keyword.has_key?(opts, :time) do
      Options.check!(match?(%DateTime{}, opts[:time]), label, :time, "a DateTime")
    end

    metadata = Keyword.fetch!(opts, :metadata)
    Options.check!(non_struct_map?(metadata), label, :metadata, "a map")

    case Map.fetch(metadata, :traceparent) do
      {:ok, traceparent} ->
        Options.check!(
          is_nil(traceparent) or nonempty_text?(traceparent),
          label,
          :metadata,
          "a map with nil or a nonempty UTF-8 string :traceparent"
        )

      :error ->
        :ok
    end

    opts
  end

  defp build_signal(type, data, opts) do
    %__MODULE__{
      id: Keyword.get(opts, :id) || generate_id(),
      type: type,
      source: Keyword.get(opts, :source),
      subject: Keyword.get(opts, :subject),
      time: utc(Keyword.get(opts, :time)),
      correlation_id: Keyword.get(opts, :correlation_id),
      causation_id: Keyword.get(opts, :causation_id),
      data: data,
      metadata: Keyword.fetch!(opts, :metadata)
    }
  end

  defp utc(nil), do: DateTime.utc_now()
  defp utc(time), do: DateTime.shift_zone!(time, "Etc/UTC", Calendar.UTCOnlyTimeZoneDatabase)

  defp propagate_traceparent(child_metadata, parent_metadata)
       when is_map(parent_metadata) and not is_struct(parent_metadata) do
    case Map.fetch(parent_metadata, :traceparent) do
      {:ok, traceparent} when is_binary(traceparent) and traceparent != "" ->
        Map.put_new(child_metadata, :traceparent, traceparent)

      _ ->
        child_metadata
    end
  end

  defp propagate_traceparent(child_metadata, _parent_metadata), do: child_metadata

  defp nonempty_text?(value), do: is_binary(value) and value != "" and String.valid?(value)
  defp non_struct_map?(value), do: is_map(value) and not is_struct(value)

  defp generate_id do
    "sig_" <> Base.encode16(:crypto.strong_rand_bytes(12), case: :lower)
  end
end
