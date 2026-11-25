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
  # A Server that stops with `{:shutdown, :idle | :superseded | :stopped}` has
  # replied to every request it read, including its active turn, so an exit
  # with one of those reasons means the request was still unread in its mailbox.
  # Every other exit, including `:nodedown` and timeouts, stays unconfirmed.
  @unread [:idle, :superseded, :stopped]

  # Registry can disappear before GenServer.call even monitors a pid. Its
  # :via resolver raises ArgumentError when its lookup tables are absent.
  def read({:via, Registry, _} = server, request, timeout) do
    call(server, request, timeout, :unavailable)
  rescue
    ArgumentError -> {:error, :unavailable}
  end

  def read(server, request, timeout), do: call(server, request, timeout, :unavailable)

  def call(server, request, timeout, unconfirmed) do
    GenServer.call(server, request, timeout)
  catch
    :exit, {:noproc, {GenServer, :call, _}} ->
      {:error, :unavailable}

    :exit, {{:shutdown, reason}, {GenServer, :call, _}} when reason in @unread ->
      {:error, :unavailable}

    :exit, _ ->
      {:error, unconfirmed}
  end

  @doc false
  def unread_exit?({:noproc, {GenServer, :call, _}}), do: true
  def unread_exit?({{:shutdown, reason}, {GenServer, :call, _}}), do: reason in @unread
  def unread_exit?(_), do: false
end
