defmodule ExAgent.Handoff do
  @moduledoc stability: :candidate
  @moduledoc """
  A destination a model may ask to take over the current user turn.

  **Stability — Candidate.**

  List these definitions in `:handoffs` on the source agent. ExAgent exposes
  one `transfer_to_<id>` tool per destination. The tool takes an optional
  `note` (up to 1,000 characters). Permissions and approvals apply to the
  tool name. The destination starts after the batch settles successfully.

  The destination receives a bounded, provider-neutral history view.
  Set `:share_images`, `:share_audio` or `:share_file_references` to grant
  access to those attachments. Each grant defaults to false.
  """

  alias ExAgent.{Options, Tool}
  alias ExAgent.Continuation.Record
  alias ExAgent.Run.Config

  @sharing_options [
    share_images: false,
    share_audio: false,
    share_file_references: false,
    max_history_bytes: 65_536
  ]
  @enforce_keys [:id, :agent, :description]
  @derive {Inspect,
           only: [:id, :share_images, :share_audio, :share_file_references, :max_history_bytes]}
  defstruct @enforce_keys ++ [policy: nil] ++ @sharing_options

  @type t :: %__MODULE__{
          id: String.t(),
          agent: ExAgent.t(),
          description: String.t(),
          policy: %{required(String.t()) => String.t()} | nil,
          share_images: boolean(),
          share_audio: boolean(),
          share_file_references: boolean(),
          max_history_bytes: pos_integer()
        }

  @doc """
  Build a destination. Give it an ASCII identifier (1–48 letters, digits,
  underscores or hyphens), a description of when to transfer, and an agent.
  `:max_history_bytes` limits the view including attachments (256 bytes to
  1 MiB, default 64 KiB). Invalid configuration raises `ArgumentError`.

  `:share_audio` grants portable audio files from the latest turn input.
  Each transfer needs its own grant. The view omits audio filenames and
  keeps only clips that fit its attachment budget alongside any images.
  A request carrying audio requires support from the effective model.

  `:share_file_references` grants provider file references from the latest
  turn input under the same attachment budget. Grant access only when the
  destination's credentials may use the file. The effective model still
  has to support the owning provider and file type.

  In a root continuation, `:policy` versions this destination's guardrails.
  It is a map with string keys `"id"` and `"version"`. If omitted, the
  destination uses the continuation's policy reference for its own rules.
  """
  @spec new(keyword()) :: t()
  def new(opts) do
    opts =
      Options.validate!(
        opts,
        "Handoff",
        [:id, :agent, :description, policy: nil] ++ @sharing_options,
        [:id, :agent, :description]
      )

    entry = validate!(struct!(__MODULE__, opts))
    %{entry | agent: Config.definition!(entry.agent)}
  end

  @doc false
  def catalog!(entries, occupied) do
    Options.check!(
      is_list(entries) and not List.improper?(entries) and length(entries) <= 32,
      "ExAgent.new",
      :handoffs,
      "a list of up to 32 ExAgent.Handoff destinations"
    )

    names = Enum.map(entries, &tool_name(validate!(&1)))

    Options.check!(
      length(Enum.uniq(names)) == length(names) and Enum.all?(names, &(&1 not in occupied)),
      "ExAgent.new",
      :handoffs,
      "distinct destinations whose tool names do not collide with other tools"
    )
  end

  defp validate!(%__MODULE__{} = entry) do
    Options.check!(id?(entry.id), "Handoff", :id, "1–48 ASCII identifier characters")
    Options.check!(is_struct(entry.agent, ExAgent), "Handoff", :agent, "an ExAgent definition")

    description = entry.description

    Options.check!(
      is_binary(description) and byte_size(description) in 1..512 and String.valid?(description),
      "Handoff",
      :description,
      "a UTF-8 description up to 512 bytes"
    )

    validate_grants!(entry, "Handoff")

    Options.check!(
      is_nil(entry.policy) or Record.reference?(entry.policy),
      "Handoff",
      :policy,
      "nil or a map with string keys id and version and non-empty string values"
    )

    validate_history_bytes!(entry.max_history_bytes, "Handoff")
    entry
  end

  defp validate!(_),
    do: Options.invalid!("ExAgent.new", :handoffs, "ExAgent.Handoff destinations")

  @doc false
  def sharing_options, do: @sharing_options

  @doc false
  def validate_sharing!(settings, label) do
    validate_grants!(settings, label)
    validate_history_bytes!(settings.max_history_bytes, label)
  end

  defp validate_grants!(settings, label) do
    for key <- [:share_images, :share_audio, :share_file_references] do
      Options.check!(is_boolean(Map.fetch!(settings, key)), label, key, "a boolean")
    end
  end

  defp validate_history_bytes!(bytes, label) do
    Options.check!(
      is_integer(bytes) and bytes in 256..1_048_576,
      label,
      :max_history_bytes,
      "an integer from 256 to 1048576"
    )
  end

  @doc false
  def shares_attachments?(settings),
    do: settings.share_images or settings.share_audio or settings.share_file_references

  @doc false
  def id?(value) when is_binary(value) and byte_size(value) in 1..48,
    do: Regex.match?(~r/\A[A-Za-z0-9_-]+\z/, value)

  def id?(_), do: false

  @doc false
  def tool_name(%__MODULE__{id: id}), do: "transfer_to_" <> id

  @doc false
  def tools(entries), do: Enum.map(entries, &tool/1)

  @doc false
  def attachment_grants(%__MODULE__{} = entry) do
    for key <- [:share_audio, :share_file_references], Map.fetch!(entry, key), into: %{} do
      {Atom.to_string(key), true}
    end
  end

  @doc """
  Return the tool offered for this destination. Pass it as `:tool` to
  `ExAgent.Continuation.decide/4` when editing a handoff's arguments.
  """
  @spec tool(t()) :: Tool.t()
  def tool(%__MODULE__{} = entry) do
    Tool.new(
      name: tool_name(entry),
      description:
        "Hand the current turn to a specialist who answers the user. " <> entry.description,
      takes_ctx: false,
      call: fn _args -> %{"requested" => true} end,
      parameters_json_schema: %{
        "type" => "object",
        "properties" => %{
          "note" => %{
            "type" => "string",
            "description" => "Optional context for the specialist.",
            "maxLength" => 1_000
          }
        },
        "additionalProperties" => false
      }
    )
  end
end
