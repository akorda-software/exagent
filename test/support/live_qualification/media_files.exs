defmodule G3.MediaFiles do
  import G3.MediaSupport
  alias ExAgent.{Continuation, Message, Run, Store, Tool}
  alias ExAgent.Message.Part.User

  @model "anthropic:claude-haiku-5-5"
  @files [
    {"hosted.pdf", "application/pdf", "document"},
    {"hosted.txt", "text/plain", "document"},
    {"hosted.png", "image/png", "image"}
  ]
  @review "review_hosted_files"
  @answer "LARK-485|MOSS-732|3"

  def model_id, do: @model

  def run(trace, _) do
    key = key("ANTHROPIC_API_KEY")
    model = model(@model, key, reasoning_mode: :disabled)
    profile = ExAgent.Model.profile(model)

    check!(model.profile == :anthropic_messages_v1, :anthropic_messages_profile)

    for {_, mime, _} <- @files do
      check!({"anthropic", mime} in profile.file_references, :anthropic_file_modality)
    end

    api =
      Req.new(
        base_url: "https://api.anthropic.com",
        headers: [{"x-api-key", key}, {"anthropic-version", "2026-10-21"}],
        retry: false,
        redirect: false,
        receive_timeout: 20_000
      )

    {:ok, uploads} = Agent.start_link(fn -> [] end)

    results =
      try do
        references = Enum.map(@files, &upload!(api, uploads, &1))

        for surface <- [:buffered, :stream], into: %{} do
          {surface, run_turn(trace, model, references, surface)}
        end
      after
        ids = Agent.get(uploads, & &1)
        Agent.stop(uploads)
        deletes = Enum.map(ids, &delete(api, &1))
        check!(Enum.all?(deletes), :anthropic_file_cleanup)
      end

    check!(
      Enum.frequencies_by(requests(trace), &elem(&1, 0)) ==
        %{uploads: 3, messages: 4, deletes: 3},
      :anthropic_request_count
    )

    Map.merge(results, %{uploaded: 3, deleted: 3, mime_types: Enum.map(@files, &elem(&1, 1))})
  end

  defp upload!(api, uploads, {name, mime, type}) do
    data = fixture(name)

    form = [
      file: {data, filename: "exagent-g3-" <> name, content_type: mime},
      expires_in_seconds: 3600
    ]

    case Req.post(api, url: "/v1/files", form_multipart: form) do
      {:ok, %{status: status, body: %{"id" => id} = response}}
      when status in 200..299 and is_binary(id) ->
        # Record the ID before validating the metadata so cleanup covers failures.
        Agent.update(uploads, &[id | &1])
        check!(response["mime_type"] == mime, :uploaded_mime)
        check!(response["size_bytes"] == byte_size(data), :uploaded_size)
        check!(is_binary(response["expires_at"]), :uploaded_expiry)
        {type, User.file_reference(:anthropic, id, mime, byte_size(data))}

      {:ok, %{status: status}} ->
        fail!(:anthropic_file_upload, %ExAgent.RequestError{
          provider: :anthropic,
          reason: :http,
          status: status
        })

      {:error, _} ->
        fail!(:anthropic_file_upload, :transport)
    end
  end

  defp delete(api, id) do
    url = "/v1/files/" <> URI.encode(id, &URI.char_unreserved?/1)

    case Req.delete(api, url: url) do
      {:ok, %{status: status, body: %{"id" => ^id, "type" => "file_deleted"}}}
      when status in 200..299 ->
        true

      _ ->
        false
    end
  rescue
    _ -> false
  end

  defp run_turn(trace, model, references, surface) do
    {:ok, calls} = Agent.start_link(fn -> 0 end)
    reference = %{"id" => "g3-media-files", "version" => "1"}

    config = %{
      store: Store.scoped({Store.ETS, Store.ETS}, "g3-media-files"),
      id: Run.new_id("files"),
      durability: :ephemeral,
      expires_at: nil,
      lease_ms: 60_000,
      definition: reference,
      policy: reference,
      model_ref: reference,
      model_codec: ExAgent.Models.ReqLLM.codec()
    }

    tool =
      Tool.new(
        name: @review,
        description: "Request a review of the attached files.",
        requires_approval: true,
        max_retries: 0,
        parameters_json_schema: %{
          type: "object",
          properties: %{action: %{type: "string", enum: ["review"]}},
          required: ["action"],
          additionalProperties: false
        },
        call: fn _, _ ->
          Agent.update(calls, &(&1 + 1))
          "Review approved. Read the three original attachments and give the requested answer."
        end
      )

    agent = agent(model, 2, [tool])
    opts = [continuation: config]
    parts = Enum.map(references, &elem(&1, 1))
    wire_refs = Enum.map(references, fn {type, part} -> {type, part["file_id"]} end)
    already_sent = length(requests(trace))

    prompt =
      [
        %{
          type: :text,
          text: """
          Call #{@review} with action "review" exactly once before answering. Wait for its result.
          After review, read the code from the PDF, the code from the plain-text file,
          and count the blue circles in the image. Reply with those three values,
          in that order, separated by |, with no labels or extra text.
          """
        }
        | parts
      ]

    try do
      paused = start(agent, prompt, opts, surface)
      model_charges(trace, paused.messages, @model)
      check!(paused.status == :paused and paused.request_count == 1, :paused_after_one_request)
      check!(Agent.get(calls, & &1) == 0, :approval_precedes_execution)
      check!(history_refs(paused.messages) == parts, :paused_file_references)

      saved = ok!(Continuation.get(config.store, config.id), :paused_continuation)
      check!(saved.status == :pending and saved.run_id == paused.run_id, :persisted_pause)
      pending = ok!(Continuation.pending(config.store, config.id), :pending_approval)
      check!(match?([%{tool_name: @review}], pending), :approval_tool)

      approved =
        Continuation.decide(config.store, hd(pending), :approve,
          actor: "g3",
          authorize: fn "g3", :approve, _ -> {:ok, "g3"} end
        )
        |> ok!(:approve)

      check!(length(requests(trace)) == already_sent + 1, :approval_makes_no_provider_call)
      {result, events} = resume(agent, approved.continuation, opts, surface)

      model_charges(trace, [List.last(result.messages)], @model)
      check!(result.run_id == paused.run_id and result.status == :succeeded, :resumed_run)
      check!(result.request_count == 2 and Agent.get(calls, & &1) == 1, :single_approved_effect)
      check!(history_refs(result.messages) == parts, :restored_file_references)

      answer = result.output |> String.split("|") |> Enum.map_join("|", &String.trim/1)
      check!(answer == @answer, :answer_uses_all_three_files)

      expected = {:messages, %{stream: surface == :stream, refs: wire_refs}}
      check!(Enum.drop(requests(trace), already_sent) == [expected, expected], :file_id_replay)

      if surface == :stream do
        check!(
          Enum.any?(events, &match?({:text_delta, %{text: <<_, _::binary>>}}, &1)),
          :answer_deltas
        )
      end

      %{paused: true, resumed: true, retained_refs: 3, approved_effects: 1, model_requests: 2}
    after
      Agent.stop(calls)
    end
  end

  defp history_refs(messages) do
    for %Message.Request{parts: parts} <- messages,
        %User{content: content} when is_list(content) <- parts,
        %{"type" => "file_reference"} = part <- content,
        do: part
  end

  defp start(agent, prompt, opts, :buffered),
    do: ExAgent.run(agent, prompt, opts) |> ok!(:buffered_start)

  defp start(agent, prompt, opts, :stream),
    do: ExAgent.run_stream(agent, prompt, opts) |> stream_result!(:stream_start) |> elem(0)

  defp resume(agent, reference, opts, :buffered),
    do: {ExAgent.resume(agent, reference, opts) |> ok!(:buffered_resume), []}

  defp resume(agent, reference, opts, :stream),
    do: ExAgent.resume_stream(agent, reference, opts) |> stream_result!(:stream_resume)

  defp stream_result!(stream, stage) do
    events = Enum.to_list(stream)

    case Enum.filter(events, fn {tag, _} -> tag in [:result, :error] end) do
      [{:result, result}] -> {result, events}
      [{:error, error}] -> fail!(stage, error)
      _ -> fail!(stage, :invalid_terminals)
    end
  end
end
