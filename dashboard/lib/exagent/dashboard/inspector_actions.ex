defmodule ExAgent.Dashboard.InspectorActions do
  @moduledoc false

  alias ExAgent.{Continuation, Conversations, Store}
  alias ExAgent.Eval.Capture

  def config!(nil), do: nil

  def config!(opts) do
    opts = Keyword.validate!(opts, [:authorize, fork: false, export: nil])

    unless is_boolean(opts[:fork]) do
      raise ArgumentError, "ExAgent.Dashboard :inspector_actions :fork must be a boolean"
    end

    %{
      authorize: callback!(opts[:authorize], :authorize),
      fork: opts[:fork],
      export: export!(opts[:export])
    }
  end

  defp export!(nil), do: nil

  defp export!(opts) do
    opts = Keyword.validate!(opts, [:target, :redact])
    %{target: callback!(opts[:target], :target), redact: callback!(opts[:redact], :redact)}
  end

  defp callback!({m, f, a} = callback, _key) when is_atom(m) and is_atom(f) and is_list(a),
    do: callback

  defp callback!(_, key) do
    raise ArgumentError, "ExAgent.Dashboard :inspector_actions #{inspect(key)} must be an MFA"
  end

  def offers(_view, nil, _selection), do: %{}
  def offers(%{source: nil}, _actions, _selection), do: %{}

  def offers(view, actions, selection) do
    forks =
      if actions.fork do
        points = for group <- view.groups, row <- group.rows, do: row.fork_point
        for point <- [view.fork_point | points], is_binary(point), do: {:fork, point}
      else
        []
      end

    exports = if actions.export && view.export_point, do: [{:export, view.export_point}], else: []

    Map.new(forks ++ exports, fn offer ->
      token = :crypto.hash(:sha256, :erlang.term_to_binary({selection, view.source, offer}))
      {offer, Base.url_encode64(token, padding: false)}
    end)
  end

  def run(actions, scope, target, source, operator, {{operation, run_id}, token}) do
    resource = %{
      namespace: target.namespace,
      id: target.id,
      run_id: run_id,
      record_id: source[:record_id],
      revision: source.revision
    }

    resource =
      if operation == :fork,
        do: Map.put(resource, :destination_id, "fork_" <> token),
        else: resource

    case invoke(actions.authorize, [operator, operation, resource]) do
      :ok -> perform(operation, actions, scope, source, operator, resource)
      _ -> {:error, :denied}
    end
  end

  defp perform(:fork, _actions, scope, source, _operator, resource) do
    with :ok <- check_source(scope, resource.id, source) do
      case Conversations.fork({scope, resource.id}, resource.destination_id, at: resource.run_id) do
        {:ok, %{id: id}} -> {:ok, {:fork, id}}
        {:error, :result_unconfirmed} -> {:error, {:fork_unconfirmed, resource.destination_id}}
        {:error, _} = error -> error
      end
    end
  end

  defp perform(:export, %{export: export}, scope, source, operator, resource) do
    with {:ok, details} <- current_run(scope, resource.id, source, diagnostics: true),
         {:ok, %ExAgent{} = agent, opts} when is_list(opts) <-
           invoke(export.target, [operator, resource]),
         redact = fn field, value -> invoke(export.redact, [field, value]) end,
         {:ok, _files} <- Capture.from_run(details, agent, Keyword.put(opts, :redact, redact)) do
      {:ok, :export}
    else
      {:error, _} = error -> error
      _ -> {:error, :export_unavailable}
    end
  end

  defp check_source(scope, id, %{kind: :snapshot, revision: revision, saved_at: saved_at}) do
    case Store.load_agent_snapshot(scope, id) do
      {:ok, %{revision: ^revision, saved_at: ^saved_at}} -> :ok
      _ -> {:error, :selection_changed}
    end
  end

  defp check_source(scope, id, source) do
    with {:ok, _} <- current_run(scope, id, source, []), do: :ok
  end

  defp current_run(scope, id, source, opts) do
    %{kind: kind, record_id: record_id, run_id: run_id, revision: revision} = source

    case Continuation.get(scope, id, opts) do
      {:ok, %{kind: ^kind, record_id: ^record_id, run_id: ^run_id, revision: ^revision} = run} ->
        {:ok, run}

      _ ->
        {:error, :selection_changed}
    end
  end

  defp invoke({m, f, a}, args) do
    apply(m, f, args ++ a)
  catch
    _, _ -> {:error, :callback_failed}
  end

  def feedback({:ok, {:fork, id}}), do: {:ok, "Created conversation #{id}."}
  def feedback({:ok, :export}), do: {:ok, "Saved the redacted Eval case and cassette."}
  def feedback({:error, :denied}), do: {:error, "Access denied for this inspector action."}

  def feedback({:error, :selection_changed}),
    do: {:error, "The selected run, turn or Store changed. Open the inspector again."}

  def feedback({:error, reason}) when reason in [:open_effects, :turn_not_closed],
    do: {:error, "Only a closed turn with confirmed effects can be forked."}

  def feedback({:error, {:fork_unconfirmed, id}}),
    do: {:error, "The fork result is unconfirmed. Check for conversation #{id}."}

  def feedback({:error, :destination_exists}),
    do: {:error, "The destination conversation already exists."}

  def feedback({:error, :fork_limit}), do: {:error, "This conversation's fork limit was reached."}
  def feedback({:error, :capture_exists}), do: {:error, "This Eval case already exists."}

  def feedback({:error, :unconfirmed_terminal}),
    do: {:error, "Only a settled run can be exported."}

  def feedback({:error, {:redaction_failed, _}}), do: {:error, "Eval redaction failed."}
  def feedback({:error, _}), do: {:error, "Could not complete the inspector action."}
end
