defmodule ExAgent.Permissions do
  @moduledoc stability: :stable
  @moduledoc """
  Per-tool admission control with `:allow`, `:ask` and `:deny`. Rules match tool
  names. Candidate argument rules also match globs or structured comparators
  on validated arguments.

  **Stability — Stable.**

  Rules are evaluated in order and the **last matching rule wins** (so put a
  catch-all `*` first, then more specific rules after it). Anything that matches
  no rule falls back to `:default` (`:allow` by default).

  `new!/1` rejects invalid configuration instead of silently granting access.
  `:approve` is a callback result, not a rule or default action. Only an explicit
  `:allow` decision, or `:ask` approved by its callback, authorizes execution.

  * `:allow` — run the tool.
  * `:deny` — never run it; the model receives a "permission denied" tool return
    so it can adapt.
  * `:ask` — require human approval. In a one-shot `ExAgent.run/3` you pass an
    `:approve` callback `(tool_call -> decision())`; the run calls it (it may
    block on a PubSub round-trip in a LiveView). With no callback, `:ask` is
    treated as `:deny` (fail closed). A durable continuation persists the same
    decisions through `ExAgent.Continuation.decide/4` instead.

  A `t:decision/0` is `:approve`, `{:approve, args: map}` (run the call with
  the reviewer's arguments, revalidated against the tool before it runs; the
  model's tool call in the history is not rewritten), `:deny` or
  `{:deny, message: text}` (the model receives a `:denied` tool return with
  the message, 1 to 4096 bytes of UTF-8, and continues). Any other callback
  result denies. Edited arguments that fail the tool's validation fail the run
  with `{:tool_approval_failed, tool_name, {:invalid_args, errors}}` and record
  the call as `:not_executed`.

  During a run, if the approval callback raises, throws or exits, the run
  fails with `{:tool_approval_failed, tool_name, cause}` and records the tool
  as `:not_executed`. The callback runs within the call's admission, whose
  budget equals the tool's timeout: a slower decision stops the call before it
  runs, records it as `:not_executed` and fails the run with
  `{:tool_admission_timeout, tool_name}`. Use a durable `:continuation` for
  reviews that take longer.

  ## Example

      perms =
        ExAgent.Permissions.new!(
          rules: [{"*", :deny}, {"read", :allow}, {"search_*", :allow}, {"bash", :ask}],
          default: :deny
        )

      ExAgent.Permissions.decide(perms, "bash")        #=> :ask
      ExAgent.Permissions.decide(perms, "search_web")  #=> :allow
      ExAgent.Permissions.decide(perms, "write")       #=> :deny
  """

  alias ExAgent.Permissions.Comparator

  @type action :: ExAgent.Verdict.t()

  @typedoc "A reviewer decision for an `:ask` tool call."
  @type decision ::
          :approve | {:approve, [args: map()]} | :deny | {:deny, [message: String.t()]}

  defstruct rules: [], default: :allow
  @actions [:allow, :ask, :deny]
  @new_options [:rules, :default]
  @rules_description "a list of {tool_glob, action} or {tool_glob, action, args: %{path => predicate}} rules"

  @typep path :: [String.t(), ...]
  @typep compiled_predicate ::
           {path(), String.t(), Regex.t()} | {path(), map(), Comparator.t()}
  @typep compiled_rule ::
           {Regex.t(), action()}
           | {Regex.t(), action(), String.t(), [compiled_predicate()]}

  @type t :: %__MODULE__{
          rules: [compiled_rule()],
          default: action()
        }

  @doc validated_options: {@new_options, []},
       candidate_variants: [:argument_rules, :argument_comparators]
  @doc """
  Build a permissions set from `:rules` and a `:default` action. A rule is
  `{tool_glob, action}` or `{tool_glob, action, args: %{path => predicate}}`. Use a
  string for a top-level argument key and a list of strings for a nested
  object path. All predicates must match. Rules use the JSON names of argument
  keys.

  Argument globs match the entire string. `*` matches zero or more bytes
  and `?` matches one byte, including line breaks. Use literal text to match
  a specific multibyte character. Tool-name globs follow the same whole-string
  and byte rules. A failed match operation denies the call.

  Structured argument comparators are candidate variants.

  * `{:command, prefix}` compares complete argv words. Supply an argv list or
    literal words separated by spaces or tabs. Shell syntax is rejected.
  * `{:url, prefix}` compares the normalized HTTP(S) origin and path segments.
    The origin includes the effective port. The prefix has no query or fragment.
    DNS and IPv4 hosts require `{:idna, "~> 8.0"}`.
  * `{:path, directory}` expands the directory at construction and compares
    normalized absolute path components. Resolution of symlinks and filesystem
    aliases belongs to the callable.

  URL and path arguments can be nonempty lists. An `:allow` or `:ask` rule
  requires every member to match and a `:deny` rule needs any member to match.
  A missing operand makes the rule inapplicable. A supplied malformed operand
  of a comparator for the tool denies the call.

  Raises `ArgumentError` for unknown or duplicate options, malformed rules, or
  actions other than `:allow`, `:ask` and `:deny`. The message names the option,
  never the rule or action given.
  """
  @spec new!(keyword()) :: t()
  def new!(opts) do
    opts = ExAgent.Options.validate!(opts, "Permissions", @new_options)
    default = Keyword.get(opts, :default, :allow)
    ExAgent.Options.check!(default in @actions, "Permissions", :default, ":allow, :ask or :deny")
    rules = Keyword.get(opts, :rules, [])

    ExAgent.Options.check!(
      is_list(rules) and not List.improper?(rules),
      "Permissions",
      :rules,
      @rules_description
    )

    %__MODULE__{rules: Enum.map(rules, &compile_rule!/1), default: default}
  end

  @doc """
  Decide the action for a tool name with no arguments.

  An unknown selected action in a manually constructed or modified struct is
  treated as `:deny`. Prefer `new!/1` to reject invalid configuration up front.
  """
  @spec decide(t(), String.t()) :: action()
  def decide(permissions, tool_name), do: decide(permissions, tool_name, %{})

  @doc stability: :candidate
  @doc """
  Decide the action for a tool name and its validated argument map. The last
  matching rule wins. Use the default when no rule matches.
  """
  @spec decide(t(), String.t(), map()) :: action()
  def decide(%__MODULE__{} = permissions, tool_name, args)
      when is_binary(tool_name) and is_map(args) do
    case select(permissions, tool_name, args) do
      nil -> checked_action(permissions.default)
      :match_failed -> :deny
      {rule, _} -> checked_action(elem(rule, 1))
    end
  end

  @doc stability: :candidate
  @doc """
  Return the decision and the winning rule's reference. References use
  `rule-<position>-<hash>` with a one-based position and a lowercase
  SHA-256 hash of the rule. The reference is `nil` when no rule decided.
  """
  @spec match_rule(t(), String.t(), map()) :: {action(), String.t() | nil}
  def match_rule(%__MODULE__{} = permissions, tool_name, args)
      when is_binary(tool_name) and is_map(args) do
    case select(permissions, tool_name, args) do
      nil ->
        {checked_action(permissions.default), nil}

      {rule, index} when elem(rule, 1) in @actions ->
        {:ok, hash} = ExAgent.Continuation.Record.digest(rule_data(rule))
        {elem(rule, 1), "rule-#{index}-#{hash}"}

      _ ->
        {:deny, nil}
    end
  end

  @doc false
  def rule_ref?(value),
    do: is_binary(value) and Regex.match?(~r/\Arule-[1-9][0-9]{0,17}-[0-9a-f]{64}\z/, value)

  @doc false
  def intersect(matches, requires_approval?) do
    cond do
      Enum.any?(matches, &match?({:deny, _}, &1)) ->
        {:deny, nil}

      rule = Enum.find_value(matches, fn {action, rule} -> action == :ask && rule end) ->
        {:ask, rule}

      requires_approval? or {:ask, nil} in matches ->
        {:ask, nil}

      true ->
        {:allow, nil}
    end
  end

  @doc false
  def permits_edit?(%__MODULE__{} = permissions, name, original, edited) do
    case match_rule(permissions, name, edited) do
      {:deny, _} -> false
      match -> match === match_rule(permissions, name, original)
    end
  end

  @doc false
  def possible?(%__MODULE__{rules: rules} = permissions, name, action) do
    decide(permissions, name) == action or
      Enum.any?(rules, fn
        {regex, ^action, _, _} -> matches_name?(regex, name)
        _ -> false
      end)
  catch
    :permission_match_failed -> false
  end

  defp select(%__MODULE__{rules: rules}, name, args) do
    rules
    |> Enum.with_index(1)
    |> Enum.reduce(nil, fn {rule, _} = entry, selected ->
      if matches?(rule, name, args), do: entry, else: selected
    end)
  catch
    :permission_match_failed -> :match_failed
  end

  defp checked_action(action) when action in @actions, do: action
  defp checked_action(_), do: :deny

  defp matches?({regex, _}, name, _args), do: matches_name?(regex, name)

  defp matches?({regex, action, _, predicates}, name, args) do
    matches_name?(regex, name) and
      Enum.reduce(predicates, true, fn
        {path, glob, pattern}, matched? when is_binary(glob) ->
          matched? and matches_text?(argument(args, path), pattern)

        {path, _, comparator}, matched? ->
          # A malformed structured operand denies even if an earlier predicate missed.
          matches_comparator?(argument(args, path), comparator, action) and matched?
      end)
  end

  defp matches_text?({:ok, text}, pattern) when is_binary(text),
    do: String.valid?(text) and text_matches?(pattern, text)

  defp matches_text?(_, _), do: false

  defp matches_comparator?({:ok, value}, comparator, action) do
    case Comparator.matches?(comparator, value, action) do
      :invalid -> throw(:permission_match_failed)
      matched? -> matched?
    end
  end

  defp matches_comparator?(:error, _, _), do: false

  # C7 and rule references store the original ^...$ expression. Only a name
  # containing LF needs different compile options for . and the final $.
  defp matches_name?(regex, name) do
    if :binary.match(name, "\n") != :nomatch and Regex.opts(regex) in [[], ""] do
      run_match(Regex.source(regex), name, [:dotall, :dollar_endonly])
    else
      text_matches?(regex, name)
    end
  end

  defp text_matches?(pattern, text), do: run_match(Regex.re_pattern(pattern), text, [])

  defp run_match(pattern, text, opts) do
    case :re.run(text, pattern, [:report_errors, {:capture, :none} | opts]) do
      :match -> true
      :nomatch -> false
      {:error, _} -> throw(:permission_match_failed)
    end
  end

  defp argument(value, []), do: {:ok, value}

  defp argument(map, [key | rest]) when is_map(map) and not is_struct(map) do
    case Map.fetch(map, key) do
      {:ok, value} ->
        argument(value, rest)

      :error ->
        Enum.find_value(map, :error, fn {candidate, value} ->
          if is_atom(candidate) and Atom.to_string(candidate) == key, do: argument(value, rest)
        end)
    end
  end

  defp argument(_, _), do: :error

  @doc """
  Resolve an `:ask` decision through an optional `approve` callback.

  * `:allow` → `:allow`.
  * `:deny` → `:deny`.
  * `:ask` with a callback → calls it with `tool_call` and maps `:approve` to
    `:allow`, `{:approve, args: map}` to `{:allow, map}`,
    `{:deny, message: text}` with a valid message to `{:deny, text}` and
    anything else to `:deny`.
  * `:ask` without a callable one-argument callback → `:deny` (fail closed).
  * An unknown action → `:deny` (fail closed).
  """
  @spec resolve(action(), term(), (term() -> decision() | term()) | nil) ::
          :allow | {:allow, map()} | :deny | {:deny, String.t()}
  def resolve(:allow, _tool_call, _approve), do: :allow

  def resolve(:ask, tool_call, approve) when is_function(approve, 1) do
    case approve.(tool_call) do
      :approve ->
        :allow

      {:approve, [args: args]} when is_map(args) and not is_struct(args) ->
        {:allow, args}

      {:deny, [message: message]} ->
        if ExAgent.Continuation.Approval.message?(message), do: {:deny, message}, else: :deny

      _ ->
        :deny
    end
  end

  def resolve(_action, _tool_call, _approve), do: :deny

  @doc false
  def dump(%__MODULE__{} = permissions) do
    rules = Enum.map(permissions.rules, &rule_data/1)
    data = %{"default" => Atom.to_string(permissions.default), "rules" => rules}

    if Enum.any?(rules, &is_map/1), do: Map.put(data, "version", 2), else: data
  end

  @doc false
  def comparators?(%__MODULE__{rules: rules}) do
    Enum.any?(rules, fn
      {_, _, _, predicates} -> Enum.any?(predicates, fn {_, data, _} -> is_map(data) end)
      _ -> false
    end)
  end

  @doc false
  def load!(%{"version" => 2} = data) do
    permissions = load_policy!(data, &load_rule!/1)
    true = dump(permissions) === data
    permissions
  end

  def load!(data) when map_size(data) == 2, do: load_policy!(data, &load_name_rule!/1)

  defp load_policy!(%{"default" => default, "rules" => rules}, load_rule) when is_list(rules) do
    %__MODULE__{default: action!(default), rules: Enum.map(rules, load_rule)}
  end

  defp rule_data({regex, action}),
    do: [Regex.source(regex), Regex.opts(regex), Atom.to_string(action)]

  defp rule_data({_, action, tool, predicates}),
    do: %{
      "tool" => tool,
      "action" => Atom.to_string(action),
      "args" => Enum.map(predicates, fn {path, data, _} -> [path, data] end)
    }

  defp load_rule!(%{"tool" => tool, "action" => action, "args" => args}) when is_list(args) do
    args = Map.new(args, fn [path, data] -> {path, load_predicate!(data)} end)
    compile_rule!({tool, action!(action), args: args})
  end

  defp load_rule!(rule), do: load_name_rule!(rule)

  defp load_name_rule!([pattern, opts, action]),
    do: {Regex.compile!(pattern, opts), action!(action)}

  defp load_predicate!(glob) when is_binary(glob), do: glob
  defp load_predicate!(%{"type" => "command", "value" => value}), do: {:command, value}
  defp load_predicate!(%{"type" => "url", "value" => value}), do: {:url, value}
  defp load_predicate!(%{"type" => "path", "value" => value}), do: {:path, value}

  defp action!("allow"), do: :allow
  defp action!("ask"), do: :ask
  defp action!("deny"), do: :deny

  defp compile_rule!({glob, action}) when is_binary(glob) and action in @actions,
    do: {compile_glob!(glob), action}

  defp compile_rule!({glob, action, [args: args]})
       when is_binary(glob) and action in @actions and is_map(args) and not is_struct(args) and
              map_size(args) > 0 do
    predicates =
      args
      |> Enum.map(fn {path, pattern} -> {path!(path), pattern} end)
      |> Enum.sort()

    if predicates |> Enum.uniq_by(&elem(&1, 0)) |> length() != map_size(args),
      do: invalid_rules!()

    {compile_glob!(glob), action, glob, Enum.map(predicates, &compile_predicate!/1)}
  end

  defp compile_rule!(_), do: invalid_rules!()

  defp path!(key) when is_binary(key), do: path!([key])

  defp path!([_ | _] = keys) do
    if not List.improper?(keys) and Enum.all?(keys, &key?/1), do: keys, else: invalid_rules!()
  end

  defp path!(_), do: invalid_rules!()
  defp key?(key), do: is_binary(key) and key != "" and String.valid?(key)

  defp compile_predicate!({path, glob}) when is_binary(glob),
    do: {path, glob, compile_text_glob!(glob)}

  defp compile_predicate!({path, predicate}) do
    case Comparator.compile(predicate) do
      {:ok, data, comparator} -> {path, data, comparator}
      :error -> invalid_rules!()
    end
  end

  defp compile_glob!(glob) do
    if not String.valid?(glob), do: invalid_rules!()

    pattern =
      glob
      |> Regex.escape()
      |> String.replace("\\*", ".*")
      |> String.replace("\\?", ".")
      |> then(&"^#{&1}$")

    compile_regex!(pattern, "")
  end

  defp compile_text_glob!(glob) do
    if not (is_binary(glob) and String.valid?(glob)), do: invalid_rules!()
    [first | rest] = String.split(glob, "*")
    pattern = IO.iodata_to_binary(["\\A", text_fragment(first), text_wildcards(rest), "\\z"])
    compile_regex!(pattern, "s")
  end

  # Interior fragments have a fixed width. Keeping their earliest match avoids
  # retrying the same suffix for different allocations of the preceding stars.
  defp text_wildcards([]), do: []
  defp text_wildcards([last]), do: [".*", text_fragment(last)]
  defp text_wildcards(["" | rest]), do: text_wildcards(rest)

  defp text_wildcards([next | rest]),
    do: ["(?>.*?", text_fragment(next), ")", text_wildcards(rest)]

  defp text_fragment(fragment), do: fragment |> Regex.escape() |> String.replace("\\?", ".")

  defp compile_regex!(pattern, opts) do
    case Regex.compile(pattern, opts) do
      {:ok, regex} -> regex
      {:error, _} -> invalid_rules!()
    end
  end

  @spec invalid_rules!() :: no_return()
  defp invalid_rules!, do: ExAgent.Options.invalid!("Permissions", :rules, @rules_description)
end
