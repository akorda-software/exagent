defmodule ExAgent.ReqLLMMain.BackgroundTest do
  use ExUnit.Case, async: true

  alias ExAgent.Test.MCPHTTPServer
  alias ReqLLM.{Response, OpenAI.Responses.Background}
  alias ReqLLM.Error.API.Request

  @model "gpt-6-luna"
  @specification "openai:" <> @model
  @id "resp_background_fixture"
  @path "/v1/responses"
  @lookup @path <> "/" <> @id
  @cancel @lookup <> "/cancel"

  test "submits a deferred response and retrieves and cancels it by its returned ID" do
    {server, opts} =
      fixture(fn
        %{method: "POST", path: @path} ->
          response("queued")

        %{method: "GET", path: @lookup <> "?" <> _query} ->
          response("in_progress")

        %{method: "POST", path: @cancel} ->
          response("cancelled")
      end)

    assert {:ok, %Response{id: @id, finish_reason: nil, usage: nil, provider_meta: queued}} =
             Background.submit(
               @specification,
               "Say OK",
               [
                 background_options: [completion_window: "8h", continuation_id: "fixture"]
               ] ++ opts
             )

    assert %{"status" => "queued", "output" => [], "completion_window" => "8h"} = queued

    assert {:ok,
            %Response{id: @id, finish_reason: nil, provider_meta: %{"status" => "in_progress"}}} =
             Background.retrieve(
               @id,
               [include: ["reasoning.encrypted_content"], completion_window: "8h"] ++ opts
             )

    assert {:ok,
            %Response{
              id: @id,
              finish_reason: :cancelled,
              provider_meta: %{"status" => "cancelled"}
            }} =
             Background.cancel(@id, opts)

    assert [
             %{method: "POST", path: @path, json: body},
             %{method: "GET", path: lookup},
             %{method: "POST", path: @cancel}
           ] = MCPHTTPServer.journal(server)

    assert %{
             "model" => @model,
             "background" => true,
             "store" => false,
             "service_tier" => "default",
             "background_options" => %{
               "completion_window" => "8h",
               "continuation_id" => "fixture"
             }
           } = body

    refute body["stream"]
    assert %URI{path: @lookup, query: query} = URI.parse(lookup)
    assert URI.decode_query(query) == %{"include[]" => "reasoning.encrypted_content"}
  end

  test "a lost submit acknowledgement returns a transport error after exactly one POST" do
    {server, opts} = fixture(fn _ -> :disconnect end)

    assert {:error, %Request{status: nil, cause: %Req.TransportError{reason: :closed}}} =
             Background.submit(@specification, "Say OK", opts)

    assert [%{method: "POST", path: @path, json: %{"background" => true}}] =
             MCPHTTPServer.journal(server)
  end

  test "a lost cancel acknowledgement leaves the known ID available for retrieval" do
    {server, opts} =
      fixture(fn
        %{method: "POST", path: @cancel} -> :disconnect
        %{method: "GET", path: @lookup} -> response("cancelled")
      end)

    assert {:error, %Request{status: nil, cause: %Req.TransportError{reason: :closed}}} =
             Background.cancel(@id, opts)

    assert {:ok, %Response{id: @id, finish_reason: :cancelled}} =
             Background.retrieve(@id, opts)

    assert [%{method: "POST", path: @cancel}, %{method: "GET", path: @lookup}] =
             MCPHTTPServer.journal(server)
  end

  defp fixture(handler) do
    server = start_supervised!({MCPHTTPServer, owner: self(), handler: handler})
    base_url = String.replace_suffix(MCPHTTPServer.url(server), "/mcp", "/v1")

    {server,
     [
       api_key: "fixture",
       base_url: base_url,
       receive_timeout: 2_000,
       req_http_options: [retry: :transient, max_retries: 2, retry_delay: fn _ -> 0 end]
     ]}
  end

  defp response(status) do
    body = %{"id" => @id, "object" => "response", "model" => @model, "status" => status}
    {200, [{"content-type", "application/json"}], Jason.encode!(body)}
  end
end
