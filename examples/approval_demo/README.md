# Restart a release-note review

From the checkout, with Elixir 1.18+, Hex and PostgreSQL server tools
(`initdb` and `pg_ctl` on PATH), run:

```sh
bash examples/approval_demo/run.sh
```

The first start downloads and compiles dependencies. Open
`http://127.0.0.1:4100` and choose **Start review**. A scripted agent asks
to publish a release note. Oban runs the agent against a private PostgreSQL
cluster, and the counter queries the actual publication table.

1. Wait for **pending**, with zero published notes. Stop the launcher with
   Ctrl-C.
2. Run the same command and reload the page. The review and count survive.
3. Choose **Approve**. Wait for **completed** and one published note.
4. Choose **Deliver the job again**. The worker reads the terminal record and
   the published count stays at one.

Choose **Deny** during a fresh pending review to finish with zero publications.
To try another run, set `EXAGENT_DEMO_DIR` to a fresh private directory and
use that same directory across restarts. The default is
`${XDG_STATE_HOME:-$HOME/.local/state}/exagent-approval-demo`.
Set `EXAGENT_DEMO_PORT` to use a different loopback port.

The loopback UI treats its local user as the reviewer. A deployed application
supplies its own authentication and tenant authorization. Approval and the
Oban wake-up commit in one database transaction. This walkthrough exercises a
restart while waiting for a decision. A crash during external IO can require
explicit reconciliation.
