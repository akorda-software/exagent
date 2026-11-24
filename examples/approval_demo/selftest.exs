# `EXAGENT_DEMO_SELFTEST=1 bash run.sh` starts the launcher twice on a fresh
# directory. Each phase drives the functions behind the page's forms, reads the
# page over HTTP and halts with 0 or 1.
defmodule ApprovalDemo.SelfTest do
  alias ApprovalDemo.{Repo, Reviews}
  alias ExAgent.Continuation.{ApprovalRequest, DeferredCall}

  @title "ExAgent 3.0 release notes"
  @message "Notify only the beta list"
  @translation "Notas de la versión de ExAgent 3.0"

  def run(phase) do
    phase(phase)
    IO.puts("#{phase}: passed")
    0
  rescue
    error ->
      IO.puts("#{phase}: FAILED\n" <> Exception.format(:error, error, __STACKTRACE__))
      1
  end

  # Before the restart: pause, edit one call and deny another with a message.
  defp phase("pause") do
    Reviews.deliver()
    s = wait(&(&1.status == :pending))
    [%ApprovalRequest{} = publish, %ApprovalRequest{} = notify] = approvals(s)
    [%DeferredCall{kind: :external, meta: %{"request_id" => _}}] = deferred(s)
    check(s.published == [] and s.notices == [] and s.translations == ["Spanish"], s)

    {:error, {:invalid_args, _}} =
      Reviews.submit(publish, "approve", %{"args" => %{"title" => ""}})

    {:ok, %{status: :pending, pending: 2}} =
      Reviews.submit(publish, "approve", %{"args" => %{"title" => @title}})

    {:ok, %{status: :pending, pending: 1, continuation: nil}} =
      Reviews.submit(notify, "deny", %{"message" => @message})

    # A decision records data only: nothing has been published yet.
    s = wait(&(&1.status == :pending))
    check(s.published == [] and length(s.items) == 1, s)
    page(~s(id="status">pending<), "translate waits for translation request")
    say(s)
  end

  # After restarting the VM and PostgreSQL: supply the outside result.
  defp phase("resume") do
    s = Reviews.snapshot()
    [%DeferredCall{tool_name: "translate"} = call] = s.items

    {:ok, %{status: :approved, continuation: %{}}} =
      Reviews.submit(call, "supply", %{"result" => @translation})

    s = wait(&(&1.status == :completed and &1.reply != nil))
    # Edited arguments ran once, the denied call did not, the deferring tool
    # did not run again and the scripted model saw the message and result.
    check(s.published == [@title] and s.notices == [] and s.translations == ["Spanish"], s)
    check(s.reply =~ @title and s.reply =~ "notify denied: #{@message}", s)
    check(s.reply =~ "translate succeeded: #{@translation}", s)
    check(Enum.find(s.effects, &(&1.tool_name == "publish")).args_source == :reviewer, s)
    page(~s(id="status">completed<), @translation)
    say(s)

    Reviews.deliver()
    counts = [:published, :notices, :translations, :reply]
    again = wait(&(&1.status == :completed))
    check(Map.take(again, counts) == Map.take(s, counts), again)
    IO.puts("resume: a redelivered job read the terminal record")
  end

  defp approvals(s),
    do: Enum.sort_by(for(%ApprovalRequest{} = r <- s.items, do: r), &(&1.tool_name != "publish"))

  defp deferred(s), do: for(%DeferredCall{} = c <- s.items, do: c)

  # Poll until the state holds and no Oban job is still queued or running.
  defp wait(ready?, tries \\ 300) do
    s = Reviews.snapshot()

    cond do
      ready?.(s) and idle?() ->
        s

      tries == 0 ->
        raise "timed out at status #{s.status}"

      true ->
        Process.sleep(100)
        wait(ready?, tries - 1)
    end
  end

  defp idle? do
    sql =
      "SELECT count(*) FROM oban_jobs WHERE state IN ('available', 'scheduled', 'executing', 'retryable')"

    Repo.query!(sql, []).rows == [[0]]
  end

  defp check(true, _s), do: :ok
  defp check(false, s), do: raise("unexpected state: #{inspect(Map.drop(s, [:items]))}")

  defp page(status, text) do
    {:ok, _} = Application.ensure_all_started(:inets)
    url = ~c"http://127.0.0.1:#{ApprovalDemo.port()}/"
    {:ok, {{_, 200, _}, _, body}} = :httpc.request(:get, {url, []}, [], body_format: :binary)
    check(body =~ status and body =~ text, %{page: body})
  end

  defp say(s) do
    IO.puts("""
      status: #{s.status}, open items: #{length(s.items)}
      published: #{inspect(s.published)}, notices: #{inspect(s.notices)}, translation requests: #{length(s.translations)}
      reply: #{inspect(s.reply)}
      journal: #{inspect(Enum.map(s.effects, &{&1.tool_name, &1.status, &1.args_source}))}\
    """)
  end
end
