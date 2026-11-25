defmodule ExAgent.Testing do
  @moduledoc """
  Per-run tool substitutes for integration tests using an `ExAgent.Fixture`.
  """
  alias ExAgent.{Fixture, Options, Tool}
  alias ExAgent.Continuation.Record
  @policy_id "exagent.strict_tools"

  @type tool_stubs :: %{optional(String.t()) => Tool.callback() | :delegate}

  @doc """
  Return a strict view of an open cassette. Each admitted tool name must have
  a substitute accepting the validated arguments, or the context and arguments.
  Substitutes use the normal tool return contract. An empty map rejects all
  admitted calls. Recording and replay both honor the map.

  For a durable delegation descriptor, use `:delegate` to run its journaled
  child under the same fixture and test bindings. For a volatile delegation,
  supply a test callback which calls `ExAgent.run_child/4`.
  """
  @spec with_tool_stubs(Fixture.t(), tool_stubs()) :: Fixture.t()
  def with_tool_stubs(%Fixture{} = fixture, stubs) do
    validate!(stubs, "Testing.with_tool_stubs")
    %{fixture | tool_stubs: stubs}
  end

  @doc false
  def validate!(stubs, label) do
    Options.check!(
      valid?(stubs),
      label,
      :tool_stubs,
      "a map of tool names to callbacks or :delegate"
    )
  end

  @doc false
  def valid?(stubs) do
    is_map(stubs) and not is_struct(stubs) and
      Enum.all?(stubs, fn {name, stub} ->
        is_binary(name) and name != "" and String.valid?(name) and
          (is_function(stub, 1) or is_function(stub, 2) or stub == :delegate)
      end)
  end

  # Admission runs after authorization and before a tool intent. Durable
  # delegation has a different journal shape and requires a real child node.
  @doc false
  def admit(%Fixture{tool_stubs: stubs}, tool, durable?) when is_map(stubs) do
    case Map.fetch(stubs, tool.name) do
      :error ->
        {:error, {:tool_execution_failed, tool.name, :missing_tool_stub}}

      {:ok, stub} ->
        delegation? = durable? and not is_nil(tool.delegation)

        if (delegation? and stub == :delegate) or (not delegation? and is_function(stub)),
          do: :ok,
          else: {:error, {:tool_execution_failed, tool.name, :invalid_delegate_stub}}
    end
  end

  def admit(_, _, _), do: :ok

  @doc false
  def callable(%Fixture{tool_stubs: stubs}, tool) when is_map(stubs) do
    callback = Map.fetch!(stubs, tool.name)
    %{tool | call: callback, takes_ctx: is_function(callback, 2)}
  end

  def callable(_, tool), do: tool

  # Bind the strict mode and its inventory using the existing C7 policy
  # reference. The host versions callback semantics with its test policy.
  @doc false
  def bind_policy(%{policy: %{"id" => @policy_id}}, _fixture) do
    Options.invalid!(
      "run",
      :continuation,
      "a host policy reference outside the reserved exagent.strict_tools ID"
    )
  end

  def bind_policy(%{policy: policy} = config, %Fixture{tool_stubs: stubs}) when is_map(stubs) do
    if Record.reference?(policy) do
      inventory =
        Map.new(stubs, fn {name, stub} ->
          {name, if(stub == :delegate, do: "delegate", else: "callback")}
        end)

      {:ok, version} = Record.digest([policy, inventory])
      %{config | policy: %{"id" => @policy_id, "version" => version}}
    else
      config
    end
  end

  def bind_policy(config, _), do: config
end
