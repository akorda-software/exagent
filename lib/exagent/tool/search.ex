defmodule ExAgent.Tool.Search do
  @moduledoc stability: :candidate
  @moduledoc """
  Capability that hides a large tool catalogue behind a `search_tools` tool.

  **Stability — Candidate.**

  Every advertised tool schema is sent with every model request. With dozens of
  MCP tools that costs many tokens per step and makes the model pick worse. With
  this capability the model first sees your regular tools plus `search_tools`;
  a search returns the best matching deferred tools by name and description, and
  those tools are offered from the next request on, for the rest of the
  conversation.

      ExAgent.new(
        model: model,
        tools: [lookup_order],
        capabilities: [ExAgent.Tool.Search.new(deferred: mcp_tools, max_results: 5)]
      )

  Configure it only in `:capabilities`: its `c:ExAgent.Capability.tools/1`
  contributes the `search_tools` tool followed by the deferred tools to the
  agent's inventory, so validation, permissions, approvals and persisted
  continuations treat them like any other tool. Which tools are loaded
  is derived from the `search_tools` results in the history, so it survives
  restore without extra state. Loaded tools follow the regular tools in load
  order, in this and later runs, so the tool list only changes when a search
  finds a new tool; provider prompt caches are invalidated then, not on every
  step or turn. On ReqLLM models with `reasoning_binding: :prefix`, opening
  the catalogue changes the prefix. The adapter retires affected reasoning
  and emits `[:exagent, :model, :reasoning_prefix, :reset]`.

  Use `mode: :bridge` to keep the offered catalogue fixed during discovery.
  The model uses `search_tools` to find names, `describe_tool` to read a
  tool's argument schema, and `call_tool` with its name and arguments. The
  runtime applies validation, permissions, approval and effects to the
  selected tool. The provider sees the original bridge call on replay.

  Searching ranks by keyword overlap with tool names (weighted) and
  descriptions, using Unicode NFC for keywords and folding simple plurals.
  Keyword matching splits camelCase at Unicode case transitions and keeps
  combining marks within words, including vowel signs in Indic scripts.
  When neither matches, Search tries top-level argument names, then their
  descriptions if the names also yield no matches. Separate exact tool names with commas
  or whitespace, including newlines, to select them in catalogue order up to
  `:max_results`. A miss suggests up to 200 names in catalogue order and
  indicates when more exist. These suggestions do not load tools.
  Hiding a tool is not a security boundary;
  use `ExAgent.Permissions` for authority. A loaded tool is offered even if an
  earlier capability, such as a skill gate, removed it; do not filter deferred
  tools with other capabilities. Search reads names from plain result maps
  with string or atom keys, including `%{tools: [%{name: "list_logs"}]}`.
  If a hook shortens the result to text, Search reruns the query recorded in
  the preceding model call against the current catalogue and keyword rules.
  Rebuild live search capabilities after a tokenizer upgrade to refresh
  the catalogue's stored keywords. If
  `before_tool_call` changed that query, the recorded query can select
  different tools. In that case, preserve the structured result and apply
  `ExAgent.Tool.OutputLimit` to the other tools. Call IDs can be reused in
  later turns. A tool result or retry consumes the pending query for its ID,
  and a user part clears outstanding queries. If trimming removes the matching
  call, preserve the structured names or run the search again.

  Options for `new/1` include `:deferred` (required), `:max_results`
  (default `5`), `:name` (default `"search_tools"`) and `:mode`
  (`:load` by default, or `:bridge`). Bridge mode reserves `"describe_tool"`
  and `"call_tool"` in the tool inventory.
  """

  use ExAgent.Capability

  alias ExAgent.Message.{Part, Request, Response}
  alias ExAgent.Tool
  alias ExAgent.Tool.Search.Bridge

  @suggestion_limit 200
  @options ~w(deferred max_results name mode)a

  @enforce_keys [:deferred, :names, :index, :tool]
  defstruct [:deferred, :names, :index, :tool, max_results: 5, mode: :load, bridge_tools: []]

  @type t :: %__MODULE__{
          deferred: [Tool.t()],
          names: MapSet.t(String.t()),
          index: list(),
          tool: Tool.t(),
          max_results: pos_integer(),
          mode: :load | :bridge,
          bridge_tools: [Tool.t()]
        }

  @doc validated_options: {@options, [:deferred]}
  @doc """
  Build a search capability from a keyword list. Accepts `:deferred` (required),
  `:name`, `:max_results` (1 to 50), and `:mode`. Unknown keys, duplicate keys and
  invalid options raise `ArgumentError`.
  """
  @spec new(keyword()) :: t()
  def new(opts) do
    ExAgent.Options.validate!(opts, "Tool.Search", @options, [:deferred])

    deferred = Keyword.get(opts, :deferred)
    max_results = Keyword.get(opts, :max_results, 5)
    name = Keyword.get(opts, :name, "search_tools")
    mode = Keyword.get(opts, :mode, :load)

    unless is_list(deferred) and deferred != [] and
             Enum.all?(deferred, &match?(%Tool{kind: :function}, &1)),
           do: raise(ArgumentError, "deferred must be a non-empty list of function tools")

    names = Enum.map(deferred, & &1.name)

    unless is_binary(name) and name != "",
      do: raise(ArgumentError, "search tool name must be a non-empty string")

    unless length(Enum.uniq(names)) == length(names) and name not in names,
      do: raise(ArgumentError, "deferred tool names must be unique and differ from #{name}")

    unless is_integer(max_results) and max_results in 1..50,
      do: raise(ArgumentError, "max_results must be an integer from 1 to 50")

    unless mode in [:load, :bridge],
      do: raise(ArgumentError, "Tool.Search mode must be :load or :bridge")

    bridge_tools = if mode == :bridge, do: Bridge.tools(deferred, name), else: []

    index =
      for tool <- deferred do
        {arg_names, arg_descriptions} = argument_terms(tool.parameters_json_schema)

        {tool.name, tool.description, terms(tool.name), terms(tool.description), arg_names,
         arg_descriptions}
      end

    tool =
      Tool.new(
        name: name,
        description: search_description(length(deferred), mode),
        parameters_json_schema: %{
          "type" => "object",
          "properties" => %{
            "query" => %{
              "type" => "string",
              "description" => "Keywords for the capability you need, or tool names."
            }
          },
          "required" => ["query"],
          "additionalProperties" => false
        },
        takes_ctx: false,
        effect: if(mode == :bridge, do: :read, else: :write),
        call:
          Tool.JSON.with_string_keys(fn
            %{"query" => query} when is_binary(query) -> search(index, query, max_results, mode)
            _ -> {:error, "Expected a string query."}
          end)
      )

    %__MODULE__{
      deferred: deferred,
      names: MapSet.new(names),
      index: index,
      tool: tool,
      max_results: max_results,
      mode: mode,
      bridge_tools: bridge_tools
    }
  end

  @doc "The search tool, any bridge tools, and the deferred tools in the agent inventory."
  @impl true
  @spec tools(t()) :: [Tool.t()]
  def tools(%__MODULE__{} = search), do: [search.tool | search.bridge_tools ++ search.deferred]

  @impl true
  def before_model_request(%__MODULE__{mode: :bridge} = search, req, _ctx),
    do: {:ok, %{req | tools: Bridge.visible_tools(req.tools, search)}}

  def before_model_request(%__MODULE__{} = search, req, _ctx) do
    offered = req.tools

    # Regular tools keep their order and loaded tools follow in load order, so a
    # new run over the same history offers the same list as the last request.
    names = loaded(search, req.history)

    {_, found} =
      case collect_tools(offered, Map.from_keys(names, true), %{}) do
        {missing, found} when map_size(missing) > 0 ->
          collect_tools(req.inventory, missing, found)

        complete ->
          complete
      end

    loaded = for name <- names, tool = found[name], do: tool

    kept = Enum.reject(offered, &deferred?(search, &1))
    {:ok, %{req | tools: kept ++ loaded}}
  end

  defp collect_tools(_tools, missing, found) when map_size(missing) == 0, do: {missing, found}
  defp collect_tools([], missing, found), do: {missing, found}

  defp collect_tools([%{name: name} = tool | rest], missing, found)
       when is_map_key(missing, name),
       do: collect_tools(rest, Map.delete(missing, name), Map.put(found, name, tool))

  defp collect_tools([_ | rest], missing, found), do: collect_tools(rest, missing, found)

  # Names returned by successful searches, in first-load order. A result that a
  # later capability rewrote (for example shortened to text) is recomputed from
  # the call's query; the search is a pure function of the query and catalogue.
  defp loaded(search, messages) do
    name = search.tool.name

    messages
    |> Stream.transform(%{}, fn
      %Response{parts: parts}, _previous when is_list(parts) ->
        queries =
          for %Part.ToolCall{tool_name: ^name} = call <- parts,
              {:ok, args} <- [Part.ToolCall.args_as_map(call)],
              {:ok, %{"query" => query}} when is_binary(query) <- [Tool.JSON.normalize(args)],
              into: %{},
              do: {call.tool_call_id, query}

        {[], queries}

      %Request{parts: parts}, queries when is_list(parts) ->
        Enum.flat_map_reduce(parts, queries, fn
          %Part.ToolReturn{tool_name: ^name, status: :succeeded} = part, pending ->
            {query, pending} = Map.pop(pending, part.tool_call_id)
            {found(search, part, query), pending}

          %type{tool_call_id: id}, pending when type in [Part.ToolReturn, Part.Retry] ->
            {[], Map.delete(pending, id)}

          %type{}, _pending when type in [Part.User, Part.JobNotice] ->
            {[], %{}}

          _part, pending ->
            {[], pending}
        end)

      _, queries ->
        {[], queries}
    end)
    |> Stream.filter(&MapSet.member?(search.names, &1))
    |> Enum.uniq()
  end

  defp found(_search, %Part.ToolReturn{content: %{"tools" => tools} = content}, _query)
       when is_list(tools) and not is_struct(content),
       do: result_names(tools)

  defp found(_search, %Part.ToolReturn{content: %{tools: tools} = content}, _query)
       when is_list(tools) and not is_struct(content),
       do: result_names(tools)

  defp found(search, _part, query) when is_binary(query),
    do: result_names(search(search.index, query, search.max_results)["tools"])

  defp found(_search, _part, nil), do: []

  defp result_names(tools), do: for(entry <- tools, name = result_name(entry), do: name)

  defp result_name(entry) when is_struct(entry), do: nil
  defp result_name(%{"name" => name}), do: json_name(name)
  defp result_name(%{name: name}), do: json_name(name)
  defp result_name(_), do: nil

  defp json_name(name) when is_binary(name), do: name

  defp json_name(name) when is_atom(name) and name not in [nil, true, false],
    do: Atom.to_string(name)

  defp json_name(_), do: nil

  defp deferred?(search, tool), do: MapSet.member?(search.names, tool.name)

  defp search_description(count, :load) do
    "Search #{count} more tools by keywords or exact names. Matching " <>
      "tools become callable from your next step. Search before saying a task cannot be done."
  end

  defp search_description(count, :bridge) do
    "Search #{count} more tools by keywords or exact names. Use describe_tool for a match's " <>
      "argument schema and call_tool to invoke it."
  end

  @doc false
  def search(index, query, max_results, mode \\ :load) when is_binary(query) do
    exact = query |> String.split(~r/[,\s]+/u, trim: true) |> Map.from_keys(true)

    found =
      case exact_matches(index, exact, min(max_results, map_size(exact))) do
        [] -> keyword_matches(index, query)
        exact_matches -> exact_matches
      end

    found =
      found
      |> Enum.take(max_results)
      |> Enum.map(fn {name, description, _, _, _, _} ->
        %{"name" => name, "description" => description || ""}
      end)

    if found == [] do
      {shown, rest} = Enum.split(index, @suggestion_limit)

      label =
        if rest == [],
          do: "Available tool names",
          else: "First #{@suggestion_limit} available tool names"

      names = Enum.map_join(shown, ", ", &elem(&1, 0))

      %{
        "tools" => [],
        "message" => "No tools matched. Try other keywords. #{label}: #{names}"
      }
    else
      message =
        case mode do
          :load -> "These tools are now available. Call them on your next step."
          :bridge -> "Use describe_tool to inspect a match and call_tool to run it."
        end

      %{
        "tools" => found,
        "message" => message
      }
    end
  end

  # Catalogue names are unique. Stop at the result limit or once every
  # distinct query name has matched, whichever comes first.
  defp exact_matches(_, _, 0), do: []
  defp exact_matches([], _, _), do: []

  defp exact_matches([entry | rest], exact, remaining) when is_map_key(exact, elem(entry, 0)),
    do: [entry | exact_matches(rest, exact, remaining - 1)]

  defp exact_matches([_ | rest], exact, remaining), do: exact_matches(rest, exact, remaining)

  defp keyword_matches(index, query) do
    wanted = terms(query)

    if MapSet.size(wanted) == 0 do
      []
    else
      overlap = overlap_counter(wanted)

      with [] <-
             rank(index, fn {_, _, names, descriptions, _, _} ->
               3 * overlap.(names) + overlap.(descriptions)
             end),
           [] <- rank(index, fn {_, _, _, _, names, _} -> overlap.(names) end) do
        rank(index, fn {_, _, _, _, _, descriptions} -> overlap.(descriptions) end)
      end
    end
  end

  # The stable sort keeps catalogue order for equal scores.
  defp rank(index, score) do
    matches = for entry <- index, n = score.(entry), n > 0, do: {n, entry}
    matches |> Enum.sort_by(&elem(&1, 0), :desc) |> Enum.map(&elem(&1, 1))
  end

  defp argument_terms(schema) when is_map(schema) do
    case Map.get(schema, "properties", Map.get(schema, :properties)) do
      props when is_map(props) ->
        for {key, property} <- props,
            is_binary(key) or is_atom(key),
            reduce: {MapSet.new(), MapSet.new()} do
          {names, descriptions} ->
            {MapSet.union(names, terms(to_string(key))),
             MapSet.union(descriptions, property_description_terms(property))}
        end

      _ ->
        {MapSet.new(), MapSet.new()}
    end
  end

  defp argument_terms(_schema), do: {MapSet.new(), MapSet.new()}

  defp property_description_terms(%{"description" => text}) when is_binary(text), do: terms(text)
  defp property_description_terms(%{description: text}) when is_binary(text), do: terms(text)
  defp property_description_terms(_property), do: MapSet.new()

  # Lower-case words, splitting snake_case, kebab-case and camelCase.
  defp terms(nil), do: MapSet.new()

  defp terms(text) do
    normalized =
      text
      |> String.normalize(:nfc)
      |> String.replace(~r/(?<=\p{Lu}{2})(?=\p{Lu}\p{Ll})/u, " ")
      |> String.replace(~r/([\p{Ll}\p{Nd}]\p{M}*)(\p{Lu})/u, "\\1 \\2")
      |> String.downcase()

    for [word] <- Regex.scan(~r/[\p{L}\p{N}][\p{L}\p{M}\p{N}]*/u, normalized),
        String.length(word) >= 2,
        into: MapSet.new(),
        do: stem(word)
  end

  # Minimal plural folding, applied alike to queries and tools, so "files"
  # finds "file" and "searches" finds "search".
  defp stem(word) do
    cond do
      String.length(word) > 4 and String.ends_with?(word, "ies") ->
        String.slice(word, 0..-4//1) <> "y"

      String.length(word) > 4 and String.ends_with?(word, ["ches", "shes", "sses", "xes"]) ->
        String.slice(word, 0..-3//1)

      String.length(word) > 3 and String.ends_with?(word, "s") and
          not String.ends_with?(word, "ss") ->
        String.slice(word, 0..-2//1)

      true ->
        word
    end
  end

  defp overlap_counter(wanted) do
    words = MapSet.to_list(wanted)
    size = MapSet.size(wanted)

    fn terms ->
      if size <= MapSet.size(terms) do
        Enum.count(words, &MapSet.member?(terms, &1))
      else
        wanted |> MapSet.intersection(terms) |> MapSet.size()
      end
    end
  end
end
