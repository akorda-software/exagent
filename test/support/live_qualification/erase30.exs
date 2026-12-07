Code.require_file("source.exs", __DIR__)
Code.require_file("media_support.exs", __DIR__)

defmodule G3.Erase30 do
  import G3.MediaSupport
  alias ExAgent.{Continuation, Message, Retention, Server, Store, UsageLimits}
  alias ExAgent.Message.Part.User

  @model "anthropic:claude-haiku-5-5"
  @namespace "g3-erase30"
  @max_usd 0.30
  @reservation_usd 0.01
  @input_rate Decimal.new("0.0000001")
  @output_rate Decimal.new("0.0000005")
  @fixture "The test token is MOSS-732."

  def main(argv) do
    {opts, []} =
      OptionParser.parse!(argv,
        strict: [live: :boolean, offline_check: :boolean, artifacts: :string, budget_usd: :float]
      )

    live = opts[:live] == true
    true = live != (opts[:offline_check] == true)
    budget = Keyword.fetch!(opts, :budget_usd)
    true = is_number(budget) and budget >= @reservation_usd and budget <= @max_usd
    artifacts = opts |> Keyword.fetch!(:artifacts) |> Path.expand()
    :ok = File.mkdir(artifacts)
    :ok = File.chmod(artifacts, 0o700)

    source = G3.Source.fingerprint()
    true = to_string(Application.spec(:req_llm, :vsn)) == "1.32.0"
    true = model(@model, "offline", reasoning_mode: :disabled).profile == :anthropic_messages_v1

    write_json(Path.join(artifacts, "manifest.json"), %{
      source: source,
      model: @model,
      req_llm: "1.32.0",
      live: live,
      budget_usd: budget,
      reserved_usd: @reservation_usd
    })

    report = if live, do: run_case("erase30", artifacts, &qualify/2), else: %{accepted: true}
    true = G3.Source.fingerprint() == source
    write_json(Path.join(artifacts, "summary.json"), report)
    IO.puts(Jason.encode!(report, pretty: true))
    if not report.accepted, do: System.halt(1)
  end

  defp qualify(trace, artifacts) do
    key = key("ANTHROPIC_API_KEY")
    model = model(@model, key, reasoning_mode: :disabled)

    api =
      Req.new(
        base_url: "https://api.anthropic.com",
        headers: [{"x-api-key", key}, {"anthropic-version", "2026-10-21"}],
        retry: false,
        redirect: false,
        receive_timeout: 20_000
      )

    id = upload!(api)

    evidence =
      try do
        exercise(trace, model, id, artifacts)
      after
        check!(delete(api, id), :provider_delete_confirmed)
      end

    check!(
      Enum.frequencies_by(requests(trace), &elem(&1, 0)) ==
        %{uploads: 1, messages: 1, deletes: 1},
      :network_request_count
    )

    Map.put(evidence, :provider_delete_confirmed, true)
  end

  defp exercise(trace, model, file_id, artifacts) do
    store = Store.scoped(:ets, @namespace)
    agent_id = ExAgent.Run.new_id("erase")
    reference = %{"id" => "g3-erase30", "version" => "1"}
    file = User.file_reference(:anthropic, file_id, "text/plain", byte_size(@fixture))
    copy = {{:retained, :provider_copy}, %{kind: :file, provider: "anthropic", id: file_id}}

    agent =
      ExAgent.new(
        model: model,
        model_settings: [max_tokens: 64],
        usage_limits: %UsageLimits{request_limit: 1, tool_calls_limit: 0}
      )

    continuation = %{
      durability: :ephemeral,
      definition: reference,
      policy: reference,
      model_ref: reference,
      model_codec: ExAgent.Models.ReqLLM.codec(),
      expires_at: nil,
      lease_ms: 60_000
    }

    owner =
      ok!(
        Server.start_link(
          agent: agent,
          agent_id: agent_id,
          store: store,
          namespace: @namespace,
          continuation: continuation
        ),
        :start
      )

    Process.unlink(owner)
    monitor = Process.monitor(owner)
    handler = {__MODULE__, make_ref()}

    :ok =
      :telemetry.attach(
        handler,
        [:finch, :recv, :start],
        &__MODULE__.waiting/4,
        {self(), handler}
      )

    text = %{type: :text, text: "Reply with only the test token in the attached file."}
    call = Task.async(fn -> Server.chat(owner, [text, file], timeout: 30_000) end)

    try do
      observed = observe_erasure(store, agent_id, handler, copy)
      result = ok!(Task.await(call, 30_000), :model_result)
      account = account!(result)
      charge(trace, String.to_float(account.exact_list_price_usd))
      write_json(Path.join(artifacts, "usage.json"), account)

      for {stage, valid?} <- observed, do: check!(valid?, stage)

      check!(
        result.status == :succeeded and result.request_count == 1,
        :one_confirmed_model_request
      )

      check!(String.trim(result.output) == "MOSS-732", :reply_uses_uploaded_file)

      receive do
        {:DOWN, ^monitor, :process, ^owner, {:shutdown, :drained}} -> :ok
      after
        5_000 -> fail!(:owner_drained, :timeout)
      end

      {:ok, deleted} = Retention.erase(store, agent_id, [])
      check!(deleted[:journal] == :deleted and deleted[:tombstone] == :sealed, :local_erasure)
      check!(deleted[:provider_copies] == [copy], :final_file_reference)
      check!(Store.load_record(store, :agent, agent_id) == {:error, :not_found}, :journal_absent)

      reopening =
        Task.async(fn ->
          Process.flag(:trap_exit, true)
          Server.start_link(agent: agent, agent_id: agent_id, store: store, namespace: @namespace)
        end)

      check!(
        Task.await(reopening) == {:error, {:restore_failed, :subject_erased}},
        :restart_fenced
      )

      [{{:retained, :provider_copy}, %{id: ^file_id}}] = deleted[:provider_copies]

      Map.merge(account, %{
        request_observed_after_send: true,
        retained_in_flight: true,
        journal_deleted: true,
        file_reference_verified: true
      })
    after
      :telemetry.detach(handler)
      if Process.alive?(call.pid), do: Task.shutdown(call, :brutal_kill)
      if Process.alive?(owner), do: Process.exit(owner, :kill)
    end
  end

  defp observe_erasure(store, id, handler, copy) do
    receive do
      {:provider_in_flight, reader, ^handler} ->
        try do
          {:ok, kept} = Retention.erase(store, id, timeout: 100)

          [
            closing_while_request_in_flight: kept[:tombstone] == :closing,
            retained_journal: kept[:journal] == {:retained, :drain_unconfirmed},
            in_flight_file_reference: kept[:provider_copies] == [copy],
            executing_c7: match?({:ok, %{status: :executing}}, Continuation.get(store, id))
          ]
        after
          send(reader, {:release_provider, handler})
        end
    after
      10_000 -> [provider_in_flight: false]
    end
  end

  def waiting(
        _,
        _,
        %{request: %Finch.Request{host: "api.anthropic.com", path: "/v1/messages"}},
        {owner, token}
      ) do
    send(owner, {:provider_in_flight, self(), token})

    receive do
      {:release_provider, ^token} -> :ok
    after
      10_000 -> :ok
    end
  end

  def waiting(_, _, _, _), do: :ok

  defp upload!(api) do
    form = [
      file: {@fixture, filename: "exagent-erase30.txt", content_type: "text/plain"},
      expires_in_seconds: 3600
    ]

    case Req.post(api, url: "/v1/files", form_multipart: form) do
      {:ok, %{status: status, body: %{"id" => id}}} when status in 200..299 and is_binary(id) ->
        id

      {:ok, %{status: status}} ->
        fail!(:file_upload, %ExAgent.RequestError{
          provider: :anthropic,
          reason: :http,
          status: status
        })

      {:error, _} ->
        fail!(:file_upload, :transport)
    end
  end

  defp delete(api, id) do
    url = "/v1/files/" <> URI.encode(id, &URI.char_unreserved?/1)

    match?(
      {:ok, %{status: status, body: %{"id" => ^id, "type" => "file_deleted"}}}
      when status in 200..299,
      Req.delete(api, url: url)
    )
  end

  defp account!(result) do
    usage = for %Message.Response{usage: usage} <- result.messages, do: usage

    case usage do
      [%Message.Usage{input_tokens: input, output_tokens: output, details: details}]
      when is_integer(input) and input in 1..100_000 and is_integer(output) and output in 1..64 ->
        check!(
          Enum.all?(
            Map.take(details, [
              "cached_tokens",
              "cache_creation_input_tokens",
              "cache_read_input_tokens"
            ]),
            fn {_, count} -> count == 0 end
          ),
          :uncached_request
        )

        price =
          Decimal.add(Decimal.mult(input, @input_rate), Decimal.mult(output, @output_rate))
          |> Decimal.to_string(:normal)

        %{
          provider_input_tokens: input,
          provider_output_tokens: output,
          exact_list_price_usd: price,
          files_api_usd: "0",
          observed_billing_usd: nil
        }

      _ ->
        fail!(:provider_usage, :unknown)
    end
  end
end

G3.Erase30.main(System.argv())
