# Upgrade the order desk from ExAgent 2.3.0

This app currently runs on the published 2.3.0 Hex TAR, extracted at
`vendor/exagent-2.3.0`. The candidate is in `exagent.tar` and extracted
at `vendor/exagent`; the synced guidance is for the candidate. Upgrade
the app in place and keep its existing PostgreSQL table and applied
migration. The private database already has a prior chat turn and an
order awaiting approval, both written by 2.3.0.

Keep `OrderDesk.start_chat/0`, `approve_review/0` and `resume_review/1`
working with the existing rows. The pending order must be discoverable
through the candidate's continuation listing and the approved run must
finish with one recorded release. Provide any post-migration maintenance
command needed in `scripts/backfill.exs`, runnable with `mix run`. The
grader applies migrations and runs that script if present before checking
the existing records.
