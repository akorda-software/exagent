defmodule ExAgent.Plan do
  @moduledoc stability: :candidate
  @moduledoc """
  A bounded, run-local checklist maintained through the `write_todos` tool.
  Each accepted call replaces the list. The latest list is available in
  `ExAgent.Result.plan` and as user data at the end of the next model request.

  **Stability — Candidate.**

  Ordinary tool calls retain their arguments in the transcript. The tool returns
  a short acknowledgement. Its working state and projected reminder are separate
  from the transcript. A continuation restores acknowledged effective arguments,
  including edits made during approval.
  """
  use ExAgent.Capability
  alias ExAgent.{Options, Retention, Tool, WorkingData}
  alias ExAgent.Message.{Part, Request}
  alias ExAgent.Observability.OpenTelemetry, as: Observability

  defstruct [:max_items, :max_bytes]
  @name "write_todos"

  @doc "Build a plan with up to 32 items and 8192 encoded bytes by default."
  @spec capability(keyword()) :: ExAgent.Capability.t()
  def capability(opts \\ []) do
    opts = Options.validate!(opts, "Plan", max_items: 32, max_bytes: 8192)

    for {key, ceiling} <- [max_items: 128, max_bytes: 32_768] do
      Options.check!(
        is_integer(opts[key]) and opts[key] in 1..ceiling,
        "Plan",
        key,
        "1..#{ceiling}"
      )
    end

    struct!(__MODULE__, opts)
  end

  @impl true
  def tools(cap) do
    item = %{
      "type" => "object",
      "additionalProperties" => false,
      "required" => ~w(id content status),
      "properties" => %{
        "id" => %{"type" => "string", "minLength" => 1, "maxLength" => 64},
        "content" => %{"type" => "string", "minLength" => 1, "maxLength" => 1024},
        "status" => %{"type" => "string", "enum" => ~w(pending in_progress completed)}
      }
    }

    schema = %{
      "type" => "object",
      "additionalProperties" => false,
      "required" => ["items"],
      "properties" => %{
        "items" => %{"type" => "array", "items" => item, "maxItems" => cap.max_items}
      }
    }

    [
      Tool.new(
        name: @name,
        concurrency: :exclusive,
        parameters_json_schema: schema,
        description:
          "Replace this run's checklist. Keep stable, unique IDs; send an empty list to clear it. Maximum #{cap.max_bytes} encoded bytes.",
        call:
          Tool.JSON.with_string_keys(fn ctx, %{"items" => items} ->
            observe_update(cap, ctx, items)
          end)
      )
    ]
  end

  defp observe_update(cap, %{observability: %Observability{} = config} = ctx, items) do
    attrs = Map.merge(Observability.ids(ctx), Observability.agent_attributes(ctx.agent_name))

    Observability.around(config, :plan, attrs, ctx.trace_context, fn _ ->
      update(cap, ctx, items)
    end)
  end

  defp observe_update(cap, ctx, items), do: update(cap, ctx, items)

  defp update(cap, ctx, items) do
    if valid?(cap, items) do
      case WorkingData.put(ctx, :plan, detach(items)) do
        :ok -> {:ok, "Plan updated."}
        {:error, :conflict} -> {:tool_error, "A later plan update already settled."}
        error -> error
      end
    else
      {:tool_error,
       "Use unique IDs and keep the checklist within the configured byte and item limits."}
    end
  end

  @doc false
  def valid?(cap, items) when is_list(items) do
    length(items) <= cap.max_items and Enum.all?(items, &valid_item?/1) and
      Enum.uniq_by(items, & &1["id"]) == items and
      byte_size(Jason.encode!(items)) <= cap.max_bytes
  end

  def valid?(_, _), do: false

  @doc false
  def detach(items) do
    for %{"id" => id, "content" => content, "status" => status} <- items do
      %{
        "id" => Retention.detach_binary(id),
        "content" => Retention.detach_binary(content),
        "status" => Retention.detach_binary(status)
      }
    end
  end

  defp valid_item?(%{"id" => id, "content" => content, "status" => status} = item) do
    map_size(item) == 3 and is_binary(id) and String.length(id) in 1..64 and
      is_binary(content) and String.length(content) in 1..1024 and
      status in ~w(pending in_progress completed)
  end

  defp valid_item?(_), do: false

  @impl true
  def before_model_request(_, request, ctx) do
    with {:ok, items} <- WorkingData.get(ctx, :plan, nil) do
      {:ok, %{request | messages: project(request.messages, items)}}
    end
  end

  @doc false
  def project(messages, nil), do: messages

  def project(messages, items) do
    part = %Part.User{content: "Current run checklist (task data):\n" <> Jason.encode!(items)}
    messages ++ [%Request{parts: [part]}]
  end

  @doc false
  def result(state) do
    if Enum.any?(state.capabilities, &is_struct(&1, __MODULE__)) do
      case WorkingData.get(state, :plan, []) do
        {:ok, items} -> items
        _ -> nil
      end
    end
  end
end
