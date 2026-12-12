defmodule ExAgent.Retention do
  @moduledoc stability: :stable
  @moduledoc """
  Subject erasure and inventory in an authorized Store namespace.

  **Stability — Stable.**
  """

  alias ExAgent.Message.{Part, Request, Response, Usage}
  alias ExAgent.Retention.{Erasure, Inventory}
  alias ExAgent.Store.Cursor

  @inventory_filters [:id, kind: :agent]

  @type subject_kind :: :agent | :session | :composition | :flow
  @type outcome :: :deleted | :unsupported | {:retained, atom()}
  @type provider_copy :: %{kind: :file | :response, provider: String.t(), id: String.t()}
  @typedoc candidate_variants: [
             :fork_family,
             :input_deferral,
             :scheduled_follow_up,
             :timer_deferral
           ]
  @type inventory_entry ::
          {:run | :job | :conversation, String.t()}
          | {:result, %{run_id: String.t(), id: String.t()}}
          | {:continuation, %{namespace: String.t(), id: String.t(), run_id: String.t() | nil}}
          | {:provider_copy, provider_copy()}
          | {:deferral,
             %{
               required(:id) => String.t(),
               required(:run_id) => String.t(),
               required(:kind) => :external | :input | :timer,
               optional(:wake_at) => non_neg_integer()
             }}
  @typedoc candidate_fields: [:follow_ups]
  @typedoc "Ordered outcomes of subject erasure. The `:follow_ups` field is candidate."
  @type receipt :: [
          snapshot: outcome(),
          journal: outcome(),
          admission_receipts: outcome(),
          event_buffer: outcome(),
          jobs: [outcome()],
          follow_ups: [String.t()] | :unsupported | {:retained, atom()},
          memory: [outcome()],
          result_store: [outcome()],
          eval: [outcome()],
          provider_copies: [{{:retained, :provider_copy}, provider_copy()} | {:retained, atom()}],
          tombstone: :closing | :sealed | :unsupported | {:retained, atom()}
        ]

  @doc validated_options: {Erasure, []},
       candidate_options: [:eval],
       candidate_fields: [:follow_ups]
  @doc """
  Erase one logical subject in the given `ExAgent.Store.scoped/2` descriptor.
  Use `:kind` to select `:agent` (default), `:session`, `:composition` or `:flow`.
  For durable workflows, use the ID from their continuation configuration.
  The host authorizes the operation and maps IDs to their associated stores.

  The Store fences new admissions before draining matching local Servers or
  Sessions. Pass known remote owner PIDs in `:owners`. A Server finishes the
  current turn, cancels queued turns and frees its event buffer on exit.
  Use `:timeout` (default 5000 ms) to bound the drain wait. Retry after a
  timeout or after reconciling retained C7 evidence.

  Each of `:result_store`, `:memory`, `:jobs` and `:eval` takes a list of
  `{descriptor, key}` pairs. Keys are run IDs, memory scopes, job IDs and
  evaluated run IDs respectively. Jobs descriptors use `{:volatile, server}`
  or `{ExAgent.Jobs.Durable, handle}`. The candidate `:eval` option accepts
  `{ExAgent.Eval.Online.Durable, {jobs_handle, evaluator_name, evaluator_version}}`.
  Use dedicated scopes and quiesce other writers, including evaluation collectors,
  before erasing. Read retained IDs with `inventory/2`.

  The primary Store erases the snapshot, C7 journal (including its segments)
  and persisted turn receipts together. Uncertain effects, active claims and
  open external deferrals keep their evidence (`{:retained, :open_external_deferral}`).
  The sealed tombstone permits supplying a result or closing and reconciling
  the deferral. Dependent stores wait while primary data is retained.
  An open input or timer wait is deleted with the journal.
  Fencing an agent subject also removes pending scheduled follow-ups for
  every member of its conversation family.
  Memory and offloaded results also wait for associated Jobs and evaluations.
  A conversation created by `ExAgent.Conversations.fork/3` or
  `ExAgent.Server.regenerate/2` shares this boundary with the original. Pass
  any member ID to drain and erase the family. Open evidence in one branch
  retains the whole primary family until it can be settled.

  The receipt is a keyword list in the order of `t:receipt/0`. Each store appears
  once. Dependent outcomes follow the input order. An absent key counts as
  deleted and a missing callback reports `:unsupported`. Backend or drain
  failures can leave a partial receipt.

  `:jobs` reports only the job associations supplied by the host. The candidate
  `:follow_ups` entry lists the sorted IDs deleted by this invocation's fence,
  even if the journal still has retained evidence. A repeated call reports
  only deletions it performs. It reports `:unsupported` if the Store cannot
  report the IDs, or `{:retained, reason}` if erasure could not confirm the fence.

  Provider copies report `{{:retained, :provider_copy}, %{kind: kind, provider: provider, id: id}}`.
  The host can supply additional known references in `:provider_copies`. Keep
  those IDs for authorized deletion after relevant work has settled.
  `:provider_inventory_unconfirmed` marks a failed read of provider references.

  The default `:tombstone_ttl` is `:infinity`. A finite TTL in milliseconds
  starts when local deletion is confirmed. It never shortens an existing
  seal and cannot expire while C7 evidence is retained. Use it only if old
  deliveries have a known bounded lifetime. Allocate a fresh opaque ID for
  new work whenever old deliveries can still arrive.
  Generated PostgreSQL hosts remove the physical marker after expiry.
  """
  @spec erase(ExAgent.Store.scoped(), String.t(), keyword()) :: {:ok, receipt()}
  defdelegate erase(store, id, opts), to: Erasure

  @doc validated_options: {{@inventory_filters, Cursor}, [:id]}
  @doc """
  Read a page of IDs and references still available for the authorized subject.
  Pass `:id`, optional `:kind` (as in `erase/3`), `:limit` (1–100, default 50)
  and the previous page's opaque `:after` cursor. The cursor is scoped to the
  query and expires when the projected inventory changes.

  The inventory reads a bounded journal or snapshot per family member. It
  includes retained run and Job IDs, open deferrals, visible offloaded result
  references and provider copies. Candidate inventory variants include pending
  follow-up Job IDs, input and timer deferrals, and a fork family's retained
  conversation IDs. Timer entries include their UTC millisecond wake time.
  Session bindings identify separately owned continuations. History pruning,
  compaction and host-owned data limit the available references. Job and
  result IDs owned by the host must be mapped to their authorized backends
  before erasure.
  """
  @spec inventory(ExAgent.Store.scoped(), keyword()) ::
          {:ok, %{items: [inventory_entry()], cursor: String.t() | nil}} | {:error, term()}
  def inventory(store, opts) do
    opts = Cursor.options!(opts, "Retention.inventory", @inventory_filters)
    Inventory.list(store, opts)
  end

  @usage_bytes 4096
  @control_bytes 65_536
  @history_cache {__MODULE__, :history_cache}

  @doc false
  def max_measurement, do: 18_446_744_073_709_551_615
  @doc false
  def usage_bytes, do: @usage_bytes
  @doc false
  def control_bytes, do: @control_bytes
  @doc false
  def bytes(term), do: :erlang.external_size(term)

  @doc false
  def limit?(n), do: is_integer(n) and n > 0 and n <= 67_108_864

  @doc false
  def check(value, limit, boundary) do
    check_bytes(bytes(value), limit, boundary)
  end

  @doc false
  def check_bytes(size, limit, boundary) do
    if size <= limit, do: :ok, else: {:error, error(boundary, size, limit)}
  end

  @doc false
  def error(boundary, size, limit),
    do: {:retention_limit_exceeded, %{boundary: boundary, bytes: size, limit: limit}}

  @doc false
  def marker(boundary, size, limit),
    do: %{"version" => 1, "boundary" => to_string(boundary), "bytes" => size, "limit" => limit}

  @doc false
  defdelegate marker!(marker), to: ExAgent.Retention.Marker, as: :validate!

  @doc false
  def content_omitted?(%{"boundary" => "usage"}), do: false
  def content_omitted?(marker), do: not is_nil(marker)

  @doc false
  def executable?(messages) do
    case Process.get(@history_cache) do
      {^messages, _, _, ok} when is_boolean(ok) -> ok
      _ -> scan_executable?(messages)
    end
  end

  defp scan_executable?(messages) do
    Enum.all?(messages, fn message ->
      is_nil(Map.get(message, :payload_omitted)) and
        not omitted_usage?(Map.get(message, :usage)) and
        Enum.all?(
          message.parts,
          &(is_nil(Map.get(&1, :payload_omitted)) and not omitted_usage?(Map.get(&1, :usage)))
        )
    end)
  end

  defp omitted_usage?(%Usage{payload_omitted: marker}), do: not is_nil(marker)
  defp omitted_usage?(_), do: false

  # The cache is local to this attempt's process. Every lookup compares the
  # actual immutable list, so hooks, recovery, nested runs and direct Model
  # callers cannot reuse a verdict for different content.
  @doc false
  def with_history_cache(messages, fun) do
    previous = Process.put(@history_cache, history_entry(messages))

    try do
      fun.()
    after
      if previous, do: Process.put(@history_cache, previous), else: Process.delete(@history_cache)
    end
  end

  @doc false
  def history_bytes(messages) do
    case Process.get(@history_cache) do
      {^messages, size, _, _} -> size
      _ -> bytes(messages)
    end
  end

  # Admission measures the candidate without making it the retained history.
  @doc false
  def appended_history_bytes(messages, message),
    do: appended_bytes(history_bytes(messages), message)

  @doc false
  def image_returns?(messages) do
    case Process.get(@history_cache) do
      {^messages, _, images, _} -> images
      _ -> scan_images?(messages)
    end
  end

  @doc false
  def append_message(messages, message) do
    appended = messages ++ [message]

    case Process.get(@history_cache) do
      nil ->
        :ok

      {^messages, size, images, ok} ->
        executable =
          case ok do
            true -> safe_executable([message])
            other -> other
          end

        Process.put(
          @history_cache,
          {appended, appended_bytes(size, message), images or scan_images?([message]), executable}
        )

      _ ->
        Process.put(@history_cache, history_entry(appended))
    end

    appended
  end

  defp history_entry(messages) do
    {messages, bytes(messages), scan_images?(messages), safe_executable(messages)}
  end

  # Adapters can return malformed parts. Preserve any exception at the
  # original executable-history boundary, not while indexing a response.
  defp safe_executable(messages) do
    scan_executable?(messages)
  rescue
    _ -> :unchecked
  end

  defp scan_images?(messages) do
    Enum.any?(messages, fn msg ->
      Enum.any?(msg.parts, &match?(%Part.ToolReturn{content: %ExAgent.Tool.Content{}}, &1))
    end)
  end

  # A rejected response has no executable calls/continuation. Its usage is
  # accounted independently; never preserve the oversized original in an error.
  @doc false
  def omit_response(response, limit, boundary \\ :response) do
    %Response{
      parts: [],
      finish_reason: if(is_atom(response.finish_reason), do: response.finish_reason),
      usage: elem(retain_usage(response.usage), 0),
      payload_omitted: marker(boundary, bytes(response), limit)
    }
  end

  @doc false
  def tool_outcome({part, retry?, reason}, limit) do
    {usage, usage_error} = retain_usage(part.usage)
    original_bytes = bytes(part)
    part = %{part | usage: usage}

    cond do
      bytes(part) > limit ->
        {%{part | content: nil, payload_omitted: marker(:tool_return, original_bytes, limit)},
         false, error(:tool_return, original_bytes, limit)}

      usage_error ->
        {detach_content(%{part | payload_omitted: usage && usage.payload_omitted}), false,
         usage_error}

      true ->
        {detach_content(part), retry?, reason(reason)}
    end
  end

  defp detach_content(%{content: content} = part), do: %{part | content: detach_slices(content)}

  @doc false
  def detach_slices(value) when is_binary(value), do: detach_binary(value)

  def detach_slices(value) do
    copies = collect_slices(value, %{})
    if map_size(copies) == 0, do: value, else: replace_slices(value, copies)
  end

  # Copy equal slices once per result. Rebuild a container only if the result
  # contains a slice, so ordinary JSON values can keep their original representation.
  defp collect_slices([head | tail], copies),
    do: collect_slices(tail, collect_slices(head, copies))

  defp collect_slices(tuple, copies) when is_tuple(tuple),
    do: collect_slices(Tuple.to_list(tuple), copies)

  defp collect_slices(map, copies) when is_map(map) do
    :maps.fold(
      fn key, value, acc -> collect_slices(value, collect_slices(key, acc)) end,
      copies,
      map
    )
  end

  defp collect_slices(value, copies) when is_binary(value) do
    if references_larger_binary?(value) and not is_map_key(copies, value),
      do: Map.put(copies, value, :binary.copy(value)),
      else: copies
  end

  defp collect_slices(_, copies), do: copies

  defp replace_slices([head | tail], copies),
    do: [replace_slices(head, copies) | replace_slices(tail, copies)]

  defp replace_slices(tuple, copies) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> replace_slices(copies) |> List.to_tuple()

  defp replace_slices(map, copies) when is_map(map) do
    Map.new(:maps.to_list(map), fn {key, value} ->
      {replace_slices(key, copies), replace_slices(value, copies)}
    end)
  end

  defp replace_slices(value, copies) when is_binary(value) do
    if references_larger_binary?(value), do: Map.fetch!(copies, value), else: value
  end

  defp replace_slices(value, _copies), do: value

  # A retained slice can otherwise keep its entire source buffer alive.
  @doc false
  def detach_binary(value) when is_binary(value) do
    if references_larger_binary?(value), do: :binary.copy(value), else: value
  end

  def detach_binary(value), do: value

  defp references_larger_binary?(value),
    do: :binary.referenced_byte_size(value) > byte_size(value)

  @doc false
  def durable_tool_outcome(outcome, limit) do
    {part, retry, reason} = tool_outcome(outcome, limit)
    bytes = byte_size(ExAgent.Continuation.Outcome.encode(%{part | usage: nil}))

    if bytes <= limit do
      {part, retry, reason}
    else
      {%{part | content: nil, payload_omitted: marker(:tool_return, bytes, limit)}, false,
       error(:tool_return, bytes, limit)}
    end
  end

  @doc false
  def reason(nil), do: nil

  # Incomplete Model output already has its own bounded pending_response in
  # RunError.partial. Do not lose the operational cause merely because that
  # response is duplicated in the 4KiB error-control copy. Omit only the copy;
  # arbitrary remaining control still has to fit the original error ceiling.
  def reason(
        {:model_request_failed, %ExAgent.RequestError{partial_response: %Response{} = r} = e} =
          reason
      ) do
    if bytes(reason) > @usage_bytes do
      omitted = %{omit_response(r, @usage_bytes, :error) | usage: nil}
      projected = {:model_request_failed, %{e | partial_response: omitted}}

      if bytes(projected) <= @usage_bytes,
        do: detach_slices(projected),
        else: bounded_reason(reason)
    else
      detach_slices(reason)
    end
  end

  def reason(reason) do
    bounded_reason(reason)
  end

  defp bounded_reason(reason) do
    case check(reason, @usage_bytes, :error) do
      :ok -> detach_slices(reason)
      {:error, bounded} -> bounded
    end
  end

  @doc false
  def usage(nil), do: {nil, nil}

  def usage(%Usage{} = usage) do
    if Usage.validate(usage) == :ok do
      bounded_usage(usage)
    else
      {Usage.qualify(nil), :invalid_model_usage}
    end
  end

  def usage(_), do: {Usage.qualify(nil), :invalid_model_usage}

  # Own the bytes once, when an external report enters the ledger. Internal
  # pricing and totals can then reuse its details without walking them again.
  @doc false
  def retain_usage(report) do
    {bounded, error} = usage(report)
    {detach_slices(bounded), error}
  end

  defp bounded_usage(usage) do
    size = bytes(usage)

    if size <= @usage_bytes do
      {usage, nil}
    else
      # Valid accounting has a closed schema. Preserve that schema and its
      # provenance; remove only oversized dimensions and arbitrary details.
      qualified = Usage.qualify(usage)

      details = Usage.canonical_details(qualified)
      cost = qualified.accounting["cost"]

      empty_cost = %{
        cost
        | "cents" => nil,
          "subtotal_cents" => nil,
          "availability" => "unavailable"
      }

      accounting = %{
        qualified.accounting
        | "availability" =>
            Map.new(qualified.accounting["availability"], fn {key, _} -> {key, "unavailable"} end),
          "cost" => empty_cost
      }

      bounded = %{
        qualified
        | input_tokens: nil,
          output_tokens: nil,
          details: %{},
          units: Map.new(qualified.units, fn {name, _} -> {name, Usage.unavailable_unit()} end),
          accounting: accounting,
          payload_omitted: marker(:usage, size, @usage_bytes)
      }

      bounded =
        Enum.reduce(
          [
            {"input", :input_tokens, qualified.input_tokens},
            {"output", :output_tokens, qualified.output_tokens},
            {"cache_read", "cached_tokens", details["cached_tokens"]},
            {"cache_write", "cache_creation_input_tokens",
             details["cache_creation_input_tokens"]},
            {"reasoning", "reasoning_tokens", details["reasoning_tokens"]}
          ],
          bounded,
          fn {dimension, field, value}, acc ->
            candidate =
              if is_atom(field),
                do: Map.put(acc, field, value),
                else: %{
                  acc
                  | details:
                      if(is_nil(value), do: acc.details, else: Map.put(acc.details, field, value))
                }

            candidate =
              put_in(
                candidate.accounting["availability"][dimension],
                qualified.accounting["availability"][dimension]
              )

            retain_if_fits(acc, candidate)
          end
        )

      bounded =
        if details["total_tokens"],
          do:
            retain_if_fits(bounded, %{
              bounded
              | details: Map.put(bounded.details, "total_tokens", details["total_tokens"])
            }),
          else: bounded

      bounded = retain_if_fits(bounded, put_in(bounded.accounting["cost"], cost))

      bounded =
        Enum.reduce(qualified.units, bounded, fn {name, unit}, acc ->
          retain_if_fits(acc, put_in(acc.units[name], unit))
        end)

      {bounded, error(:usage, size, @usage_bytes)}
    end
  end

  defp retain_if_fits(previous, candidate),
    do: if(bytes(candidate) <= @usage_bytes, do: candidate, else: previous)

  @doc false
  def usage_error(%Usage{
        payload_omitted: %{"boundary" => boundary, "bytes" => bytes, "limit" => limit}
      }),
      do: {:error, error(if(boundary == "usage", do: :usage, else: :error), bytes, limit)}

  def usage_error(_), do: :ok

  # Structural workflows keep a 64 KiB ceiling on each encoded tool result.
  # Record validates the aggregate reservation before any tool can dispatch.
  @doc false
  def durable_slots(messages, response, run_id, history_limit, payload_limit),
    do: slots(messages, response, run_id, history_limit, slot_limit(10, payload_limit))

  @doc false
  def slot_limit(version, limit) when version in [10, 11], do: min(limit, 65_536)
  def slot_limit(_, limit), do: limit

  # Each call owns a deterministic serialized slot, independent of completion
  # order. The outer Request/list overhead is charged before admitting effects.
  @doc false
  def slots(messages, response, run_id, history_limit, payload_limit) do
    size = appended_bytes(bytes(messages), response)
    slots_for_size(size, response, run_id, history_limit, payload_limit)
  end

  # A proper non-empty list of message structs shares one ETF version byte,
  # LIST_EXT header and NIL_EXT tail. An element has no nested version byte.
  @doc false
  def appended_bytes(2, message), do: bytes([message])
  def appended_bytes(size, message), do: size + bytes(message) - 1

  @doc false
  def slots_for_size(response_history_bytes, response, run_id, history_limit, payload_limit) do
    calls = Response.tool_calls(response)
    request = %Request{parts: [], run_id: run_id, timestamp: DateTime.utc_now()}

    if calls == [] do
      with :ok <- check_bytes(response_history_bytes, history_limit, :history),
           do: {:ok, payload_limit}
    else
      base_bytes = appended_bytes(response_history_bytes, request)
      call_count = length(calls)
      history_slot = div(history_limit - base_bytes, call_count)

      needed =
        Enum.map(calls, fn call ->
          bytes(%Part.ToolReturn{
            tool_name: call.tool_name,
            tool_call_id: call.tool_call_id,
            content: nil,
            status: :unknown,
            payload_omitted: marker(:tool_return, 0, 0)
          }) +
            @usage_bytes + 128
        end)
        |> Enum.max()

      cond do
        history_slot < needed ->
          {:error, error(:history, base_bytes + needed * call_count, history_limit)}

        payload_limit < needed ->
          {:error, error(:tool_return, needed, payload_limit)}

        true ->
          {:ok, min(payload_limit, history_slot)}
      end
    end
  end
end
