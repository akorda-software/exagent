defmodule ExAgent.Mix.CatalogLock do
  @moduledoc false

  alias ExAgent.Catalog
  alias ExAgent.Catalog.Fingerprint
  alias ExAgent.Continuation.{Outcome, Record}
  alias ExAgent.Run.Config

  @path "priv/exagent/catalog.lock"
  @redacted_message "[message redacted]"
  @redaction_budget 4_096

  def check(app, path \\ @path, warn \\ nil) do
    with {:ok, lock} <- read(path),
         {:ok, [{active, _} | _] = targets} <- targets(app),
         :ok <- warn_unpinned(targets, lock["entries"], warn),
         :ok <- verify(lock["entries"], targets) do
      pinned = MapSet.new(lock["entries"], & &1["reference"])

      if lock["active"] == active and Enum.all?(targets, &MapSet.member?(pinned, elem(&1, 0))) do
        {:ok, active}
      else
        with {:ok, _} <- current_entries(targets), do: {:error, :refresh_lock}
      end
    end
  end

  def write(app, path \\ @path, warn \\ nil) do
    with {:ok, [{active, _} | _] = targets} <- targets(app),
         {:ok, entries} <- retained(path),
         :ok <- warn_unpinned(targets, entries, warn),
         :ok <- verify(entries, targets),
         {:ok, current} <- current_entries(targets) do
      entries =
        (current ++ entries)
        |> Enum.uniq_by(& &1["reference"])
        |> Enum.sort_by(&{&1["reference"]["id"], &1["reference"]["version"]})

      lock = %{"schema_version" => 1, "active" => active, "entries" => entries}
      with :ok <- write_file(path, lock), do: {:ok, active}
    end
  end

  def protects_definition?(bytes, id) do
    case decode(bytes) do
      {:ok, lock} -> Enum.any?(lock["entries"], &(get_in(&1, ["reference", "id"]) == id))
      {:error, _} -> false
    end
  end

  def action(:missing_lock),
    do: "Run mix exagent.catalog.lock and commit #{@path} before deploying."

  def action(:refresh_lock),
    do: "Run mix exagent.catalog.lock and commit the updated #{@path} before deploying."

  def action(:invalid_lock),
    do: "Restore a valid #{@path} from the deployed revision and rerun the check."

  def action(:lock_io), do: "Check filesystem access to #{@path} and retry."

  def action(:target),
    do: "Configure :exagent_catalog_lock with an MFA returning {active_reference, catalog}."

  def action(:invalid_target),
    do: "Set :exagent_catalog_lock to an exported {module, function, args} callback."

  def action(:invalid_callback_result),
    do: "The catalog lock callback must return {active_reference, %ExAgent.Catalog{}}."

  def action(:invalid_background_catalogs),
    do: "Configure :exagent_background_catalogs as a keyword list of catalogue lock callbacks."

  def action({:duplicate_version, ref}),
    do: "Keep #{version(ref)} in only one catalogue registered for the lock."

  def action({:callback_failed, type, message}),
    do: "The catalog lock callback failed (#{inspect(type)}): #{message}"

  def action(:req_llm),
    do: "Check the local ReqLLM configuration and compile its dependencies before retrying."

  def action({:missing_version, ref}),
    do: "Restore #{version(ref)} in the catalog before running mix exagent.catalog.lock."

  def action({:changed_version, ref}),
    do:
      "Restore the original definition of #{version(ref)} and give changed code a new reference."

  defp version(%{"id" => id, "version" => version}), do: "#{id} version #{version}"

  defp warn_unpinned(_, _, nil), do: :ok

  defp warn_unpinned(targets, entries, warn) do
    refs = Enum.uniq(Enum.map(targets, &elem(&1, 0)) ++ Enum.map(entries, & &1["reference"]))

    names =
      refs
      |> Enum.flat_map(fn ref ->
        case resolve(targets, ref) do
          {:ok, %{kind: :agent, agent: agent}} -> unpinned_mcp(agent)
          _ -> []
        end
      end)
      |> Enum.uniq()
      |> Enum.sort()

    if names != [], do: warn.(names)
    :ok
  end

  defp unpinned_mcp(agent) do
    local = for tool <- agent.tools, unpinned_mcp_tool?(tool), do: tool.name
    local ++ Enum.flat_map(agent.handoffs, &unpinned_mcp(&1.agent))
  end

  defp unpinned_mcp_tool?(%{mcp_pinned: true}), do: false
  defp unpinned_mcp_tool?(%{execution_binding: %{"adapter" => "mcp"}}), do: true
  defp unpinned_mcp_tool?(%{execution_binding: :unbound}), do: true
  defp unpinned_mcp_tool?(_), do: false

  defp targets(app) do
    primary =
      case Application.fetch_env(app, :exagent_catalog_lock) do
        {:ok, callback} -> [callback]
        :error -> []
      end

    background = Application.get_env(app, :exagent_background_catalogs, [])

    cond do
      not Keyword.keyword?(background) ->
        {:error, :invalid_background_catalogs}

      primary == [] and background == [] ->
        {:error, :target}

      true ->
        with :ok <- start_req_llm() do
          background = background |> Enum.sort_by(&elem(&1, 0)) |> Keyword.values()
          collect(primary ++ background, &target/1)
        end
    end
  end

  defp target(mfa) do
    with {:ok, {module, function, args}} <- configured_callback(mfa),
         {:ok, {ref, %Catalog{} = catalog}} <- invoke_callback(module, function, args),
         true <- Record.reference?(ref) do
      {:ok, {ref, catalog}}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_callback_result}
    end
  end

  defp configured_callback({module, function, args} = mfa)
       when is_atom(module) and is_atom(function) and is_list(args) do
    if not List.improper?(args) and Code.ensure_loaded?(module) and
         function_exported?(module, function, length(args)) do
      {:ok, mfa}
    else
      {:error, :invalid_target}
    end
  end

  defp configured_callback(_), do: {:error, :invalid_target}

  defp invoke_callback(module, function, args) do
    {:ok, apply(module, function, args)}
  rescue
    error ->
      {:error, {:callback_failed, error.__struct__, callback_message(error, args)}}
  catch
    :exit, _ -> {:error, {:callback_failed, :exit, "the callback exited"}}
    :throw, _ -> {:error, {:callback_failed, :throw, "the callback threw a value"}}
  end

  # Formatting an exception may inspect arbitrary terms, including on failure
  # of a custom message/1. Only read explicit text from known exception types.
  defp callback_message(%{__struct__: type, message: message}, args)
       when type in [ArgumentError, RuntimeError] and is_binary(message) and
              byte_size(message) <= @redaction_budget do
    case argument_strings(args, @redaction_budget, []) do
      {_, []} -> message
      {_, strings} -> :binary.replace(message, strings, "[redacted]", [:global])
      :over_budget -> @redacted_message
    end
  end

  defp callback_message(_, _), do: @redacted_message

  defp argument_strings(_, remaining, _) when remaining <= 0, do: :over_budget

  defp argument_strings([head | tail], remaining, strings) do
    with {remaining, strings} <- argument_strings(head, remaining - 1, strings) do
      argument_strings(tail, remaining, strings)
    end
  end

  defp argument_strings(tuple, remaining, strings) when is_tuple(tuple) do
    if tuple_size(tuple) < remaining,
      do: argument_strings(Tuple.to_list(tuple), remaining - 1, strings),
      else: :over_budget
  end

  defp argument_strings(map, remaining, strings) when is_map(map) do
    if map_size(map) < remaining,
      do: argument_strings(Map.to_list(map), remaining - 1, strings),
      else: :over_budget
  end

  defp argument_strings(value, remaining, strings) when is_binary(value) and value != "" do
    if byte_size(value) < remaining,
      do: {remaining - byte_size(value), [value, inspect(value) | strings]},
      else: :over_budget
  end

  defp argument_strings(_, remaining, strings), do: {remaining - 1, strings}

  defp start_req_llm do
    if Enum.any?(Application.started_applications(), &(elem(&1, 0) == :req_llm)),
      do: :ok,
      else: start_req_llm_without_dotenv()
  end

  # The stock provider registry is initialized when ReqLLM starts. Loading a
  # compiled host's binding needs that registry even when its Repo is stopped.
  defp start_req_llm_without_dotenv do
    _ = Application.load(:req_llm)
    dotenv = Application.fetch_env(:req_llm, :load_dotenv)
    Application.put_env(:req_llm, :load_dotenv, false)

    try do
      case Application.ensure_all_started(:req_llm) do
        {:ok, _} -> :ok
        {:error, _} -> {:error, :req_llm}
      end
    after
      case dotenv do
        {:ok, value} -> Application.put_env(:req_llm, :load_dotenv, value)
        :error -> Application.delete_env(:req_llm, :load_dotenv)
      end
    end
  end

  defp retained(path) do
    case read(path) do
      {:ok, lock} -> {:ok, lock["entries"]}
      {:error, :missing_lock} -> {:ok, []}
      error -> error
    end
  end

  defp read(path) do
    case File.read(path) do
      {:ok, bytes} -> decode(bytes)
      {:error, :enoent} -> {:error, :missing_lock}
      {:error, _} -> {:error, :lock_io}
    end
  end

  defp decode(bytes) do
    with {:ok, ordered} <- ExAgent.Tool.JSON.decode_ordered(bytes),
         {:ok, %{"schema_version" => 1, "active" => active, "entries" => entries} = lock} <-
           ExAgent.Tool.JSON.unique_value(ordered),
         true <- Record.exact?(lock, ~w(schema_version active entries)),
         true <- Record.reference?(active),
         true <- is_list(entries) and Enum.all?(entries, &entry?/1),
         refs = Enum.map(entries, & &1["reference"]),
         true <- active in refs and Enum.uniq(refs) == refs do
      {:ok, lock}
    else
      _ -> {:error, :invalid_lock}
    end
  end

  defp entry?(entry),
    do:
      Record.exact?(entry, ~w(reference fingerprint)) and
        Record.reference?(entry["reference"]) and Outcome.hash?(entry["fingerprint"])

  defp verify(entries, targets) do
    Enum.reduce_while(entries, :ok, fn entry, :ok ->
      case fingerprint(targets, entry["reference"], entry["fingerprint"]) do
        {:ok, _} -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp current_entries(targets) do
    collect(targets, fn {ref, _} ->
      with {:ok, fingerprint} <- fingerprint(targets, ref),
           do: {:ok, %{"reference" => ref, "fingerprint" => fingerprint}}
    end)
  end

  defp collect(items, fetch) do
    Enum.reduce_while(items, {:ok, []}, fn item, {:ok, acc} ->
      case fetch.(item) do
        {:ok, result} -> {:cont, {:ok, [result | acc]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, results} -> {:ok, Enum.reverse(results)}
      error -> error
    end
  end

  defp resolve(targets, ref) do
    entries =
      for {_, catalog} <- targets, {:ok, entry} <- [Catalog.resolve(catalog, ref)], do: entry

    case entries do
      [entry] -> {:ok, entry}
      [] -> {:error, {:missing_version, ref}}
      _ -> {:error, {:duplicate_version, ref}}
    end
  end

  defp fingerprint(targets, ref, expected \\ nil) do
    with {:ok, %{kind: :agent, agent: agent, binding: binding}} <- resolve(targets, ref),
         agent = Config.definition!(agent),
         :ok <- Config.nested_output_policies!(agent),
         {:ok, %{"version" => fingerprint}} when is_nil(expected) or expected == fingerprint <-
           Fingerprint.reference(agent, Map.put(binding, :id, ref["id"])) do
      {:ok, fingerprint}
    else
      {:error, {reason, ^ref}} = error when reason in [:missing_version, :duplicate_version] ->
        error

      _ ->
        {:error, {:changed_version, ref}}
    end
  rescue
    _ -> {:error, {:changed_version, ref}}
  end

  defp write_file(path, lock) do
    tmp = path <> "." <> Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
    {:ok, bytes} = Record.canonical(lock)

    try do
      with :ok <- File.mkdir_p(Path.dirname(path)),
           :ok <- File.write(tmp, [bytes, "\n"], [:exclusive]),
           :ok <- File.rename(tmp, path) do
        :ok
      else
        {:error, _} -> {:error, :lock_io}
      end
    after
      File.rm(tmp)
    end
  end
end
