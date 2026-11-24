defmodule ExAgent.ServerCall do
  @moduledoc false

  # One vocabulary for calls that end without a reply, shared by Server,
  # Session, Jobs, BoundedProcessor and the ReqLLM maintenance child:
  #
  #   {:error, :unavailable}  the request was not delivered: no process had
  #                           that pid or name when the call was made;
  #   {:error, unconfirmed}   the request was sent and its reply was lost,
  #                           so its effect may have happened. The caller
  #                           chooses `:result_unconfirmed` or
  #                           `{:delivery_unconfirmed, request_id}`.
  #
  # `:noproc` is reported by `:gen` before sending to an unregistered name, and
  # by the monitor of a pid that no longer exists, whose messages are dropped.
  # Every other exit, including `:nodedown` and timeouts, stays unconfirmed.
  def call(server, request, timeout, unconfirmed) do
    GenServer.call(server, request, timeout)
  catch
    :exit, {:noproc, {GenServer, :call, _}} -> {:error, :unavailable}
    :exit, _ -> {:error, unconfirmed}
  end
end
