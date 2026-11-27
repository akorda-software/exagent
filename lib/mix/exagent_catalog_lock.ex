defmodule ExAgent.Mix.CatalogLock do
  @moduledoc false

  alias ExAgent.Catalog
  alias ExAgent.Continuation.{Outcome, Record}

  @path "priv/exagent/catalog.lock"

  def check(app, path \\ @path) do
    with {:ok, lock} <- read(path),
         {:ok, active, catalog} <- target(app),
         :ok <- verify(lock["entries"], catalog),
         {:ok, _} <- fingerprint(catalog, active) do
      if lock["active"] == active, do: {:ok, active}, else: {:error, :refresh_lock}
    end
  end

  def write(app, path \\ @path) do
    with {:ok, active, catalog} <- target(app),
         {:ok, entries} <- retained(path),
         :ok <- verify(entries, catalog),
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

  def action(:req_llm),
    do: "Check the local ReqLLM configuration and compile its dependencies before retrying."

  def action({:missing_version, ref}),
    do: "Restore #{version(ref)} in the catalog before running mix exagent.catalog.lock."

  def action({:changed_version, ref}),
    do:
      "Restore the original definition of #{version(ref)} and give changed code a new reference."

  defp version(%{"id" => id, "version" => version}), do: "#{id} version #{version}"

  defp target(app) do
    with {module, function, args} <- Application.get_env(app, :exagent_catalog_lock),
         true <- is_atom(module) and is_atom(function) and is_list(args),
         true <-
           Code.ensure_loaded?(module) and function_exported?(module, function, length(args)),
         :ok <- start_req_llm(),
         {ref, %Catalog{} = catalog} <- apply(module, function, args),
         true <- Record.reference?(ref) do
      {:ok, ref, catalog}
    else
      {:error, :req_llm} = error -> error
      _ -> {:error, :target}
    end
  rescue
    _ -> {:error, :target}
  end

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
    Enum.reduce_while(entries, :ok, fn %{"reference" => ref, "fingerprint" => expected}, :ok ->
      case fingerprint(catalog, ref) do
        {:ok, ^expected} -> {:cont, :ok}
        {:ok, _} -> {:halt, {:error, {:changed_version, ref}}}
        error -> {:halt, error}
      end
    end)
  end

  defp fingerprint(catalog, ref) do
    with {:ok, %{kind: :agent, agent: agent, binding: binding}} <- Catalog.resolve(catalog, ref),
         {:ok, %{"version" => fingerprint}} <-
           Catalog.fingerprint(
             id: ref["id"],
             agent: agent,
             policy: binding.policy,
             model_ref: binding.model_ref,
             model_codec: binding.model_codec,
             rehydrate_tools: binding[:rehydrate_tools]
           ) do
      {:ok, fingerprint}
    else
      {:error, {:definition_unavailable, _}} -> {:error, {:missing_version, ref}}
      _ -> {:error, {:changed_version, ref}}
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
