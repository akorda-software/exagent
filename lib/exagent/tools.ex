defmodule ExAgent.Tools do
  @moduledoc stability: :stable
  @moduledoc ~S"""
  Define tools as plain Elixir functions, with their JSON Schema derived from
  `::` type annotations and `@doc` strings — no hand-written schemas.

  **Stability — Stable.**

  Define a module of tools with derived schemas:

      defmodule MyApp.Tools do
        use ExAgent.Tools

        @doc "Get the weather for a city."
        deftool get_weather(ctx, city :: String.t()) do
          {:ok, ~s(#{city}: 22C, clear)}
        end

        @doc "Add two numbers."
        tool_plain add(a :: integer(), b :: integer()) do
          {:ok, a + b}
        end
      end

  Then wire them into an agent:

      agent = ExAgent.new(model: "test", tools: MyApp.Tools.tools())

  Rules:
    * `deftool` — the **first argument is the `RunContext`** (named `ctx` by
      convention); remaining typed args become the tool's parameters.
    * `tool_plain` — no context; every typed arg is a parameter.
    * Each parameter is described by `name :: type`; supported types live in
      `ExAgent.Schema`. Untyped params collapse to an unconstrained schema.
      Use named variables in the signature and match patterns in the body.
      For an optional argument, use `ExAgent.Tool.new/1`, omit the property
      from `required`, and supply its fallback in the callback.
    * A `when` guard applies to the generated Elixir function. A call that
      passes schema validation but misses the guard raises `FunctionClauseError`
      if no clause matches. An annotation such as `value :: 1..5` advertises
      the inclusive integer range to the model and validates it before the call.
    * The function returns an `t:ExAgent.Tool.result/0`: `value`, `{:ok, value}`,
      `{:tool_error, message}` for a final outcome the model can act on,
      `{:retry, message}` (or `raise ExAgent.ModelRetry`) to ask for corrected
      input, or `{:error, reason}` for a failure that ends the run.
  """

  alias ExAgent.{Options, Schema, Tool}

  @deftool_options [:effect, :requires_deferral]

  @doc "Import the tool definition macros and generate the module's `tools/0`."
  defmacro __using__(_opts) do
    quote do
      import ExAgent.Tools, only: [deftool: 2, deftool: 3, tool_plain: 2]
      Module.register_attribute(__MODULE__, :exagent_tools, accumulate: true)
      @before_compile ExAgent.Tools
    end
  end

  @doc "Define a tool that receives the `RunContext` as its first argument."
  defmacro deftool(head, do: body), do: define_context_tool(head, [], body)

  @doc validated_options: {@deftool_options, []}
  @doc """
  Define a context-aware tool with execution controls. Pass `effect: :read`
  for a read-only tool or `effect: :write` (the default) for a write.
  Pass `requires_deferral: true` for a tool that needs an inbox for its result.
  The flag defaults to `false`. Unknown, repeated or invalid controls raise
  `ArgumentError` when the host tool module compiles.
  """
  defmacro deftool(head, opts, do: body), do: define_context_tool(head, opts, body)

  defp define_context_tool(head, opts, body) do
    {name, arg_asts, guard} = normalize_head(head)

    case arg_asts do
      [] ->
        raise ArgumentError, "deftool #{name}/0 must take a `ctx` argument"

      [ctx_ast | param_asts] ->
        {ctx_var, _schema_param} = extract_arg(ctx_ast)
        params = Enum.map(param_asts, &extract_arg/1)
        build_tool(name, ctx_var, params, guard, opts, body)
    end
  end

  @doc "Define a tool that takes only its parameters (no context)."
  defmacro tool_plain(head, do: body) do
    {name, arg_asts, guard} = normalize_head(head)
    params = Enum.map(arg_asts, &extract_arg/1)
    build_tool(name, nil, params, guard, [], body)
  end

  @doc false
  defp build_tool(name, ctx_var, params, guard, opts, body) do
    {param_vars, schema_params} = Enum.unzip(params)
    schema = Schema.object_schema(schema_params)
    param_names = Enum.map(schema_params, &elem(&1, 0))

    # Keep the caller's variables so generated heads bind references in guards and bodies.
    fn_args = if ctx_var, do: [ctx_var | param_vars], else: param_vars
    call = {name, [], fn_args}

    head =
      case guard do
        {:when, meta, expression} -> {:when, meta, [call, expression]}
        nil -> call
      end

    meta = %{
      name: Atom.to_string(name),
      parameters_json_schema: schema,
      takes_ctx: ctx_var != nil,
      function: name,
      arity: length(fn_args),
      args: param_names
    }

    quote do
      @exagent_tools ExAgent.Tools.capture_description(
                       __MODULE__,
                       unquote(Macro.escape(meta)),
                       unquote(opts)
                     )

      def unquote(head) do
        unquote(body)
      end
    end
  end

  @doc false
  def capture_description(mod, meta, opts) do
    opts = Options.validate!(opts, "deftool", @deftool_options)
    _ = Tool.new(opts)
    meta = Map.put(meta, :options, opts)

    case Module.get_attribute(mod, :doc) do
      {_line, text} when is_binary(text) ->
        Map.put(meta, :description, String.trim(text))

      nil ->
        # A separate function head can already own the documentation on disk.
        if Module.defines?(mod, {meta.function, meta.arity}),
          do: meta,
          else: Map.put(meta, :description, nil)

      _ ->
        Map.put(meta, :description, nil)
    end
  end

  defp normalize_head({:when, meta, [head, expression]}) do
    {name, args, nil} = normalize_head(head)
    {name, args, {:when, meta, expression}}
  end

  defp normalize_head({name, _meta, args}) when is_atom(name) and is_list(args),
    do: {name, args, nil}

  defp normalize_head({name, _meta, nil}) when is_atom(name), do: {name, [], nil}

  defp extract_arg({:"::", _, [var, type]}), do: {var, {arg_name(var), type}}
  defp extract_arg(var), do: {var, {arg_name(var), nil}}

  defp arg_name({name, _, context}) when is_atom(name) and is_atom(context), do: name

  defp arg_name(_) do
    raise ArgumentError,
          "tool parameters must be named variables, optionally annotated with ::. " <>
            "Defaults and patterns are unsupported in the signature. Match in the body " <>
            "or use ExAgent.Tool.new/1 for optional properties."
  end

  # ----- runtime construction of Tool structs (called from tools/0) --------
  @doc false
  @spec build(module(), map()) :: Tool.t()
  def build(mod, meta) do
    tool = %Tool{
      name: meta.name,
      description:
        Map.get_lazy(meta, :description, fn -> fetch_doc(mod, meta.function, meta.arity) end),
      parameters_json_schema: meta.parameters_json_schema,
      takes_ctx: meta.takes_ctx,
      call: build_call(mod, meta.function, meta.args, meta.takes_ctx),
      max_retries: 1
    }

    struct!(tool, Map.get(meta, :options, []))
  end

  defp fetch_doc(mod, name, arity) do
    with {:docs_v1, _, _, _, _, _, docs} <- Code.fetch_docs(mod),
         {_, _, _, doc, _} <- Enum.find(docs, &match_entry(&1, name, arity)) do
      case doc do
        %{"en" => text} -> String.trim(text)
        _ -> nil
      end
    else
      _ -> nil
    end
  end

  defp match_entry({{:function, name, arity}, _, _, _, _}, name, arity), do: true
  defp match_entry(_, _, _), do: false

  defp build_call(mod, function, arg_names, true) do
    fn ctx, args ->
      apply(mod, function, [ctx | positional(args, arg_names)])
    end
  end

  defp build_call(mod, function, arg_names, false) do
    fn args ->
      apply(mod, function, positional(args, arg_names))
    end
  end

  defp positional(args, arg_names) do
    Enum.map(arg_names, fn name ->
      key = Atom.to_string(name)

      case Map.fetch(args, key) do
        {:ok, value} -> value
        :error -> Map.get(args, name)
      end
    end)
  end

  # ----- generated by @before_compile --------------------------------------
  @doc false
  defmacro __before_compile__(env) do
    metas =
      env.module
      |> Module.get_attribute(:exagent_tools)
      |> Enum.reverse()

    names = Enum.map(metas, & &1.name)

    quote do
      def __exagent_tools__,
        do: Enum.map(unquote(Macro.escape(metas)), &ExAgent.Tools.build(__MODULE__, &1))

      def tools, do: __exagent_tools__()
      def tool(name) when is_binary(name), do: Enum.find(tools(), &(&1.name == name))
      def tool(name) when is_atom(name), do: tool(Atom.to_string(name))
      def __exagent_tool_names__, do: unquote(names)
    end
  end
end
