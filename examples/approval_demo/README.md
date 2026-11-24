# Review, edit and complete a release-note run

From the checkout, with Elixir 1.18+, Hex and PostgreSQL server tools
(`initdb` and `pg_ctl` on PATH), run:

```sh
bash examples/approval_demo/run.sh
```

The first start downloads and compiles dependencies. Open
`http://127.0.0.1:4100` and choose **Start review**. Oban runs a scripted agent
(`ExAgent.Models.Test`, no provider) against a private PostgreSQL cluster. In
one batch it asks to **publish** a note and **notify** all customers, two tools
with `requires_approval: true`, and calls **translate**, which queues a request
for an outside translation desk and returns `{:defer, meta}`. The counters
query the actual tables.

1. Wait for **pending**: three open items, no published note or notice, and
   one translation request.
2. Change the title and choose **Approve**. Nothing is published yet: a
   decision only records data. An empty title is rejected by the tool's schema.
3. Type a message and choose **Deny** on notify. The run stays pending because
   the translation is still out.
4. Stop the launcher with Ctrl-C. Run the same command and reload the page.
   The open translation is still listed, and both decisions are stored.
5. Type the translated text and choose **Supply result**. Wait for
   **completed**. One note is published with your title, no notice was sent
   and there is still one translation request: the deferring tool did not run
   again. The agent's reply quotes your denial message and the translation.
   Each tool line shows where its arguments came from. Publish shows
   **reviewer** because it ran with your edit. The model's tool call is not
   rewritten.
6. Choose **Deliver the job again**. The worker reads the terminal record and
   nothing changes.

Each approval accepts approve, approve with edited arguments, or deny with an
optional message. A denial is per call, and the run continues. To try another
run, set `EXAGENT_DEMO_DIR` to a fresh private directory and use that same
directory across restarts. The default is
`${XDG_STATE_HOME:-$HOME/.local/state}/exagent-approval-demo-3`.
Set `EXAGENT_DEMO_PORT` to use a different loopback port.

`EXAGENT_DEMO_SELFTEST=1 bash examples/approval_demo/run.sh` checks these steps
without a browser, in a temporary directory. It starts the launcher twice.
The first run pauses, edits and denies. The second run uses a new VM and
database server and supplies the result. Both runs call the functions behind
the page's forms, read the page over HTTP, and exit with 0 or 1.

The loopback UI treats its local user as the reviewer. A deployed application
supplies its own authentication and tenant authorization. The decision or
result that makes the run ready commits in one database transaction with its
Oban wake-up. The page shows the agent's reply from a copy the worker saves
after the run. This walkthrough exercises a restart while the run waits for
the reviewer or the desk. A crash during external IO can require explicit
reconciliation.
