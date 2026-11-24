defmodule ExAgent.Capability do
  @moduledoc """
  The single extension point of an agent: a package of tools, settings and
  instructions plus optional hooks around each model request and tool call.

  A capability is a module or a configured struct. That value is passed as the
  first argument to its callbacks, so configuration stays explicit without
  global state. Every callback is optional: implement only the ones you need.
  `use ExAgent.Capability` declares the behaviour and refuses, at compile time,
  a module that still defines a 2.x hook (see "Migrating from 2.x").

  ## Package

    * `tools(cap)` — function tools the capability contributes. `ExAgent.new/1`
      resolves them once into the agent's inventory, after the agent's own
      `:tools` and in capability order. An identical tool is kept once; another
      tool with the same name raises `ArgumentError`. Inventory tools are
      validated, authorized and persisted in continuations like any other tool.
      Keep it pure and cheap: each run checks that it is still in the inventory.
    * `settings(cap)` — options of `ExAgent.ModelSettings.new/1`. In increasing
      precedence: capabilities (in list order), the agent's `:model_settings`,
      the run's `:model_settings` and a `before_model_request/3` hook.
    * `instructions(cap, ctx)` — `nil`, a string or a list of strings, evaluated
      once per run attempt, before its first model request. They enter the
      request projection as `ExAgent.Message.Part.System` parts after the
      instructions of its first request and the agent's instruction functions,
      never the history or `new_messages`,
      so they are fresh in every run (and every `ExAgent.Server` turn).

  ## Hooks

  `before_*` hooks run in list order; `after_*` and `on_*_error` hooks run in
  reverse order, so the first capability wraps the others.

    * `before_model_request(cap, request, ctx)` — receives an
      `ExAgent.ModelRequest` and returns `{:ok, request}` or `{:error, reason}`.
      Only `:messages`, `:tools`, `:settings` and `:model` are writable. Each
      request starts from the whole inventory and the run's settings, and from
      the model the previous request used (the struct carries its state).
    * `after_model_request(cap, response, request, ctx)` — returns
      `{:ok, response}` or `{:error, reason}`. Only `:parts` may change; the
      reported usage, finish reason and other fields are read-only.
    * `on_model_request_error(cap, reason, request, ctx)` — observes a
      `{:model_request_failed, %ExAgent.RequestError{}}` failure and returns
      `{:error, reason}` with the reason it received. Guard reasons (deadline,
      limits, accounting, retention, cancellation) never reach it.
    * `before_tool_call(cap, call, ctx)` — runs in the tool's task and returns
      `{:ok, call}` or `{:error, reason}`. Only `:args` may change; the runtime
      validates the effective arguments against the schema and authorizes the
      effective call after every hook.
    * `after_tool_call(cap, tool_return, call, ctx)` — runs after the outcome is
      confirmed and returns `{:ok, tool_return}` or `{:error, reason}`. Only the
      `:content` of a `:succeeded`, `:tool_error` or `:validation_error` return
      may change; it is validated again as JSON.

  `ctx` is the `ExAgent.RunContext` of the run (of the call, in tool hooks).

  ## Policy outside the chain

  Hooks cannot widen authority. The runtime always applies, on the hooks'
  output: immutable call identity and schema validation of effective
  arguments; `ExAgent.Permissions`, ancestor policies and approvals after all
  `before_tool_call` hooks; limits, deadline, concurrency and retention at
  admission and before dispatch; and `request.tools ⊆ request.inventory`.
  The history is append-only and the projection is validated as before.

  ## Errors

  `{:error, reason}`, an exception, a throw, an exit or an invalid return value
  fails the run with `{:capability_failed, module, hook, reason}`, where
  `reason` is the returned reason, the exception, `{kind, value}`,
  `:invalid_return`, `{:read_only, field}`, `{:invalid_field, field}` or
  `{:unknown_tool, name}`. A failure always closes its stage: before the model,
  without IO; before a tool, with the call `:not_executed` and the run failing
  after the batch; after a tool, keeping the confirmed effect. Stream
  cancellation passes through every hook.

  ## Example

      defmodule MyApp.Guard do
        use ExAgent.Capability

        @impl true
        def before_model_request(_cap, req, _ctx),
          do: {:ok, %{req | messages: redact(req.messages)}}

        @impl true
        def before_tool_call(_cap, call, _ctx), do: {:ok, call}
      end

      ExAgent.new(model: model, capabilities: [ExAgent.Tool.Search.new(deferred: tools), MyApp.Guard])

  ## Migrating from 2.x

  Rename `before_tool_execute/3` to `before_tool_call/3` and
  `after_tool_execute/4` to `after_tool_call/4`, read the request from
  `ExAgent.ModelRequest` instead of the run state, return `{:ok, value}`, and
  move tools injected by a hook into `tools/1`. After-hooks now run in reverse
  order. `use ExAgent.Capability` raises `CompileError` for a module that
  defines a 2.x hook, and `ExAgent.new/1` raises `ArgumentError` for one that
  exports it, so a 2.x hook never stays silently inert.
  """

  alias ExAgent.{ModelRequest, RunContext, Tool}
  alias ExAgent.Message.{Part, Response}

  @type t :: module() | struct()

  @callback tools(cap :: t()) :: [Tool.t()]
  @callback settings(cap :: t()) :: keyword()
  @callback instructions(cap :: t(), RunContext.t()) :: nil | String.t() | [String.t()]
  @callback before_model_request(cap :: t(), ModelRequest.t(), RunContext.t()) ::
              {:ok, ModelRequest.t()} | {:error, term()}
  @callback after_model_request(cap :: t(), Response.t(), ModelRequest.t(), RunContext.t()) ::
              {:ok, Response.t()} | {:error, term()}
  @callback on_model_request_error(cap :: t(), term(), ModelRequest.t(), RunContext.t()) ::
              {:error, term()}
  @callback before_tool_call(cap :: t(), Part.ToolCall.t(), RunContext.t()) ::
              {:ok, Part.ToolCall.t()} | {:error, term()}
  @callback after_tool_call(cap :: t(), Part.ToolReturn.t(), Part.ToolCall.t(), RunContext.t()) ::
              {:ok, Part.ToolReturn.t()} | {:error, term()}

  @optional_callbacks tools: 1,
                      settings: 1,
                      instructions: 2,
                      before_model_request: 3,
                      after_model_request: 4,
                      on_model_request_error: 4,
                      before_tool_call: 3,
                      after_tool_call: 4

  @legacy [
    before_model_request: 2,
    after_model_request: 2,
    before_tool_execute: 3,
    after_tool_execute: 4
  ]

  @doc false
  # 2.x hooks: their names or arities changed, so they would never run.
  def legacy_hooks, do: @legacy

  defmacro __using__(_opts) do
    quote do
      @behaviour ExAgent.Capability
      @before_compile ExAgent.Capability
    end
  end

  defmacro __before_compile__(env) do
    case Enum.filter(@legacy, &Module.defines?(env.module, &1)) do
      [] ->
        :ok

      legacy ->
        hooks = Enum.map_join(legacy, ", ", fn {name, arity} -> "#{name}/#{arity}" end)

        raise CompileError,
          file: env.file,
          line: env.line,
          description:
            "#{inspect(env.module)} defines 2.x capability hooks (#{hooks}); " <>
              "see \"Migrating from 2.x\" in ExAgent.Capability"
    end
  end
end
