# Run offline with MIX_ENV=test mix run examples/stream_failure.exs
alias ExAgent.{Message.Response, Models.Fallback, Models.Test, RequestError, RunError}

timeout = %RequestError{provider: :test, reason: :timeout, transport: :timeout}

run = fn previews ->
  primary = %Test{script: [Test.stream(previews, {:error, timeout})]}

  group =
    Fallback.new(models: [primary, %Test{label: "backup"}], retry_transport: true, max_retries: 0)

  ExAgent.new(model: group) |> ExAgent.run_stream("Hello") |> Enum.to_list()
end

# With no output delivered the backup can answer. Its tokens only cover its attempt.
{:result, %{output: "backup", usage_status: :partial}} = List.last(run.([]))

# After these deltas, the same timeout belongs to the committed stream.
events = run.(text_delta: "Hel", text_delta: "lo", usage: :unknown)
["Hel", "lo"] = for {:text_delta, %{text: chunk}} <- events, do: chunk

{:error,
 %RunError{partial: partial, reason: {:model_request_failed, %RequestError{transport: :timeout}}}} =
  List.last(events)

"Hello" = Response.text(partial.pending_response)
%{request_count: 1, output: nil, usage: %{input_tokens: nil, output_tokens: nil}} = partial
IO.puts("Early timeout recovered. Late timeout preserved the draft and unknown token counts.")
