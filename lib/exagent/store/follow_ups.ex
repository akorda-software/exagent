defmodule ExAgent.Store.FollowUps do
  @moduledoc false

  alias ExAgent.{Options, RuntimeIdentity, Store}
  alias ExAgent.Continuation.Record

  @adapters [Store.ETS, Store.Postgres]
  @max_topic_bytes 2_048

  def definition_store!(store, label) do
    store = Store.normalize(store)

    adapter =
      case Store.scope_parts(store) do
        {:ok, _, descriptor, _} -> descriptor
        :error -> store
      end

    Options.check!(
      match?({mod, _} when mod in @adapters, adapter),
      label,
      :store,
      "an ETS or PostgreSQL Store"
    )

    store
  end

  @spec scope!(term(), String.t()) :: Store.scoped()
  def scope!(store, label) do
    case Store.scope_parts(Store.normalize(store)) do
      {:ok, scope, {mod, _}, _} when mod in @adapters -> scope
      _ -> Options.invalid!(label, :store, "a scoped ETS or PostgreSQL Store")
    end
  end

  def access(store, action) do
    case Store.scope_parts(store) do
      {:ok, _, {mod, config}, namespace} when mod in @adapters ->
        Store.protect(fn -> mod.follow_ups(config, namespace, action) end, :load)

      _ ->
        {:error, :unsupported_store_capability}
    end
  end

  def reference(key) do
    "follow_up_" <> Base.url_encode64(:crypto.hash(:sha256, key), padding: false)
  end

  def reference?("follow_up_" <> encoded) when byte_size(encoded) == 43,
    do: Regex.match?(~r/\A[A-Za-z0-9_-]+\z/, encoded)

  def reference?(_), do: false

  def run_id(ref), do: "run_" <> ref

  def from_run_id("run_" <> ref), do: if(reference?(ref), do: ref)
  def from_run_id(_), do: nil

  def initial_operation?(run_id, operation),
    do: operation in ["create", "start"] and not is_nil(from_run_id(run_id))

  # The Server reserves this run ID namespace for typed scheduled notices.
  # Store adapters consume the job in the same write as the run's first receipt.
  def consumption(%{"operation" => op, "payload" => %{"execution" => execution}})
      when op in ["create", "start", "create_cancelled"] do
    case from_run_id(execution["run_id"]) do
      ref when is_binary(ref) ->
        if execution["request_id"] == ref do
          {if(op == "create_cancelled", do: :cancel, else: :start), ref}
        end

      nil ->
        nil
    end
  end

  def consumption(%{"operation" => "fence_admission", "payload" => %{"run_id" => run_id}}) do
    if ref = from_run_id(run_id), do: {:cancel, ref}
  end

  def consumption(_), do: nil

  def topic?(text),
    do:
      is_binary(text) and byte_size(text) in 1..@max_topic_bytes and String.valid?(text) and
        not String.contains?(text, <<0>>) and String.trim(text) != ""

  def max_topic_bytes, do: @max_topic_bytes

  def subject(namespace, conversation) do
    with {:ok, {:agent, encoded}} <- Record.key({namespace, :agent, conversation}),
         do: {:ok, encoded}
  end

  def row(namespace, subject, id, retry_at, topic) do
    with {:ok, {^namespace, :agent, conversation}} <- RuntimeIdentity.decode(subject),
         true <- reference?(id) and Record.timestamp?(retry_at) and topic?(topic) do
      {:ok,
       %{
         subject: subject,
         conversation: conversation,
         id: id,
         retry_at: retry_at,
         topic: topic
       }}
    else
      _ -> {:error, :invalid_follow_up}
    end
  end

  def check_source(
        %{"execution" => %{"state" => "claimed", "run_id" => run, "attempt_id" => attempt} = e},
        {run, attempt},
        now
      ) do
    if e["lease_until"] > now, do: :ok, else: {:error, :follow_up_turn_closed}
  end

  def check_source(_, _, _), do: {:error, :follow_up_turn_closed}

  def check_time(at, now, {min, max}) do
    if (at - now) in min..max, do: :ok, else: {:error, :follow_up_time_out_of_range}
  end

  def page(rows, limit) do
    {items, rest} = Enum.split(rows, limit)
    cursor = if rest != [], do: position(List.last(items))
    %{items: items, cursor: cursor}
  end

  def position(row), do: {row.retry_at, row.id}
end
