defmodule ExAgent.Tool.ResultStore do
  @moduledoc stability: :candidate
  @moduledoc """
  Storage for the UTF-8 representation of a large tool return.

  **Stability — Candidate.**

  Configure `ExAgent.Tool.OutputLimit` with `offload: {module, handle}`.
  The runtime supplies the run ID and a fresh random reference on each write.
  Implementations must key reads by **both**, enforce bounded retention,
  detach slices, and return `{:error, :expired}` for missing or foreign keys.
  The supplied ETS implementation is ephemeral. The optional PostgreSQL
  implementation retains results across application restarts. References are ordinary text
  in history and can outlive a store. Treat stored results as private tool data.
  """

  @type t :: {module(), term()}
  @type scope :: String.t()
  @type ref_id :: String.t()
  @doc "Store the full text under the supplied run ID and unique reference."
  @callback put(term(), scope(), ref_id(), String.t()) ::
              :ok | {:error, :too_large | :unavailable}
  @doc "Fetch the text for this run or report an expired or unavailable result."
  @callback fetch(term(), scope(), ref_id()) ::
              {:ok, String.t()} | {:error, :expired | :unavailable}

  @doc "Erase all results for one run in this store for `ExAgent.Retention.erase/3`."
  @callback erase_run(term(), scope()) :: ExAgent.Retention.outcome() | {:error, term()}
  @optional_callbacks erase_run: 2

  @doc false
  def valid?({mod, _}) when is_atom(mod),
    do:
      Code.ensure_loaded?(mod) and function_exported?(mod, :put, 4) and
        function_exported?(mod, :fetch, 3)

  def valid?(_), do: false

  @doc false
  def write({module, handle}, scope, text) when is_binary(scope) and scope != "" do
    ref = Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)

    case module.put(handle, scope, ref, text) do
      :ok -> {:ok, ref}
      _ -> {:error, :unavailable}
    end
  rescue
    _ -> {:error, :unavailable}
  catch
    :throw, :exagent_stream_cancelled -> throw(:exagent_stream_cancelled)
    _, _ -> {:error, :unavailable}
  end

  def write(_, _, _), do: {:error, :unavailable}

  @doc false
  def read({module, handle}, scope, ref) when is_binary(scope) and scope != "" do
    case module.fetch(handle, scope, ref) do
      {:ok, text} when is_binary(text) -> {:ok, text}
      {:error, :expired} = expired -> expired
      _ -> {:error, :unavailable}
    end
  rescue
    _ -> {:error, :unavailable}
  catch
    :throw, :exagent_stream_cancelled -> throw(:exagent_stream_cancelled)
    _, _ -> {:error, :unavailable}
  end

  def read(_, _, _), do: {:error, :expired}
end
