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
         {:ok, active, catalog} <- target(app),
         :ok <- warn_unpinned(catalog, active, lock["entries"], warn),
         {:ok, _} <- verify(lock["entries"], catalog) do
      if lock["active"] == active do
        {:ok, active}
      else
        with {:ok, _} <- fingerprint(catalog, active), do: {:error, :refresh_lock}
      end
    end
  end

  def write(app, path \\ @path, warn \\ nil) do
    with {:ok, active, catalog} <- target(app),
         {:ok, entries} <- retained(path),
         :ok <- warn_unpinned(catalog, active, entries, warn),
         {:ok, entries} <- verify(entries, catalog),
         {:ok, fingerprint} <- fingerprint(catalog, active) do
      entries =
        [%{"reference" => active, "fingerprint" => fingerprint} | entries]
        |> Enum.uniq_by(& &1["reference"])
        |> Enum.sort_by(&{&1["reference"]["id"], &1["reference"]["version"]})

      lock = %{"schema_version" => 1, "active" => active, "entries" => entries}
      with :ok <- write_file(path, lock), do: {:ok, active}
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

  defp warn_unpinned(_, _, _, nil), do: :ok

  defp warn_unpinned(catalog, active, entries, warn) do
    refs = Enum.uniq([active | Enum.map(entries, & &1["reference"])])

    names =
      refs
      |> Enum.flat_map(fn ref ->
        case Catalog.resolve(catalog, ref) do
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

  defp target(app) do
    with {:ok, mfa} <- Application.fetch_env(app, :exagent_catalog_lock),
         {:ok, {module, function, args}} <- configured_callback(mfa),
         :ok <- start_req_llm(),
         {:ok, {ref, %Catalog{} = catalog}} <- invoke_callback(module, function, args),
         true <- Record.reference?(ref) do
      {:ok, ref, catalog}
    else
      :error -> {:error, :target}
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

  defp verify(entries, catalog) do
    Enum.reduce_while(entries, {:ok, []}, fn entry, {:ok, verified} ->
      case fingerprint(catalog, entry["reference"], entry["fingerprint"]) do
        {:ok, digest} -> {:cont, {:ok, [%{entry | "fingerprint" => digest} | verified]}}
        error -> {:halt, error}
      end
    end)
  end

  defp fingerprint(catalog, ref, expected \\ nil) do
    with {:ok, %{kind: :agent, agent: agent, binding: binding}} <- Catalog.resolve(catalog, ref),
         agent = Config.definition!(agent),
         config = Map.put(binding, :id, ref["id"]),
         {:ok, fingerprint} <- verified_fingerprint(agent, config, expected) do
      {:ok, fingerprint}
    else
      {:error, {:definition_unavailable, _}} -> {:error, {:missing_version, ref}}
      _ -> {:error, {:changed_version, ref}}
    end
  rescue
    _ -> {:error, {:changed_version, ref}}
  end

  defp verified_fingerprint(agent, config, expected) do
    current = Fingerprint.reference(agent, config)

    case current do
      {:ok, %{"version" => digest}} when is_nil(expected) or digest == expected ->
        {:ok, digest}

      _ when is_binary(expected) ->
        if match?({:ok, %{"version" => ^expected}}, Fingerprint.legacy_reference(agent, config)) do
          # Bind the settings on the next write. Legacy definitions with opaque
          # settings can still be retained under their existing digest.
          case current do
            {:ok, %{"version" => digest}} -> {:ok, digest}
            _ -> {:ok, expected}
          end
        else
          {:error, :fingerprint_mismatch}
        end

      _ ->
        current
    end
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
