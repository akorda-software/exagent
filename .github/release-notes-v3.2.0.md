# ExAgent 3.2.0

ExAgent 3.2.0 is a strictly additive minor release over 3.1.0: all stable 3.0
and 3.1 APIs and `ExAgent.Store` format level `1` remain compatible, with no
database migration required for existing features.
[Upgrade from 3.1 to 3.2](https://github.com/akorda-software/exagent/blob/v3.2.0/docs/guides/migration.md#upgrade-from-31-to-32)
· [Changelog](https://github.com/akorda-software/exagent/blob/v3.2.0/docs/changelog.md)

## Keyed actors, checkpoints, calendars and topologies (candidate)

- **Keyed OTP actors (`ExAgent.Coordination.Actors`, `ExAgent.Coordination.Actor`):**
  opt-in local supervision by application key with bounded FIFO ingress,
  declarative directives (`:job`, `:send`, `:publish`, `:spawn_process`,
  `:start_source`, `:stop_source`, `:stop`), uniform `:started` / `:recovered`
  lifecycle signals, optional runtime budgets (`:max_directives_per_signal`,
  `:max_resources`, `:max_state_bytes`), safe source replacement via
  `validate/1`, bounded `terminate/2`, and live inventory (`list/2`, `count/1`).
  [Keyed actors and teams](https://github.com/akorda-software/exagent/blob/v3.2.0/docs/guides/actors.md)
- **Fenced checkpoints (`ExAgent.Coordination.Actors.CheckpointStore`):**
  ETS and PostgreSQL CAS checkpoints with per-incarnation writer fencing and
  ETF or host-mapped JSON codecs at Store format level `1`. PostgreSQL hosts
  apply unified migration version `2` (`ExAgent.Migration.up(version: 2)` /
  `down(version: 1)`), with automatic collision-free table resolution when
  `:table` or `:memory_table` already occupies `"exagent_actor_checkpoints"`.
- **DST-aware cron (`ExAgent.Coordination.Actors.Calendar`):** optional cron
  and IANA time zone adapter (`{:crontab, "~> 1.2"}` + IANA TZDB) with explicit
  `:fold` handling for repeated and skipped wall times.
- **Declarative teams (`ExAgent.Coordination.Actors.Topology`):** validate
  actor graphs, plan bounded startup/removal waves, reconcile eager nodes with
  optional revision CAS, ensure lazy nodes and enforce parent-loss policies.
- **Testing & scaffolding (`ExAgent.Coordination.Testing`, `mix exagent.gen.actor`):**
  process-free handler folding (`run_handler/3`), `assert_signal/3`, an actor
  generator with passing tests, and nine verified actor recipes.
  [Actor recipes](https://github.com/akorda-software/exagent/blob/v3.2.0/docs/guides/recipes/coordination-actors.md)

## Domain signals, Bus, Journal and CloudEvents 1.0 webhooks (candidate)

- **Signals & pure router (`ExAgent.Coordination.Signal`, `Router`):**
  dot-separated domain envelopes with zero dynamic atom creation, causal
  chaining, content redaction, CloudEvents 1.0 codec (reading 1.0/1.0.x), and
  deterministic `*`/`**` wildcard routing with isolated `:where` guards.
- **Local Bus & bounded Journal (`ExAgent.Coordination.Bus`, `Journal`):**
  host-supervised pattern subscriptions to PIDs and keyed actors, startup
  `before_publish:` policy hook, `Bus.await/3`, and bounded volatile ETS
  history with `{epoch, seq}` cursors and transactional PostgreSQL/Oban outbox
  recipes.
- **Webhooks (`ExAgent.Coordination.Webhook`):** single-attempt binary or
  structured CloudEvents HTTP POST delivery with optional HMAC-SHA256 signing
  and explicit `:unconfirmed` reconciliation by signal ID.
  [Signals, Bus, Journal and webhooks](https://github.com/akorda-software/exagent/blob/v3.2.0/docs/guides/signals.md)

## Stable Jobs FIFO queue, standalone tools, reasoning recipes & ReqLLM 1.32

- **Opt-in FIFO queue on stable `ExAgent.Jobs`:** configure `max_queued: n`
  (default `0`, preserving immediate `:busy`) and `:store_label` at startup,
  with single-deadline queue + execution bounds, `:queued` snapshots,
  `"queued"` submission results and queue Telemetry series.
  [Queue bursts](https://github.com/akorda-software/exagent/blob/v3.2.0/docs/guides/runtime-and-events.md#queue-bursts-with-max_queued)
- **Model-free tool composition & durable `ToolStep` (candidate):** run local
  function tools directly with `ExAgent.Tool.execute/3`, `execute_many/2` and
  `chain/3` (with reverse-order compensation on failure and `standalone: true`
  telemetry), or wrap function tools as C7 durable `Composition`/`Flow` leaves
  via `ExAgent.Coordination.ToolStep`.
  [Compose tools without a model](https://github.com/akorda-software/exagent/blob/v3.2.0/docs/guides/tools-and-output.md#compose-tools-without-a-model)
- **Claude 5.x forced tool choice & stock ReqLLM `~> 1.32.0`:** candidate
  `ModelProfile.forced_tool_choice` and automatic tool choice for `:tool`
  structured output on Claude Sonnet 5.5, Opus 5.5, Fable 5.1/5.2 and Mythos
  5.1/5.2 (`priv/anthropic-unforced-tools.txt`) as well as enabled reasoning on
  Anthropic Messages or OpenRouter; buffered OpenAI Chat errors now populate
  `RequestError.retry_after_ms` from valid `Retry-After` headers. Update with
  `mix deps.update exagent req_llm`.
- **Reasoning recipes & progressive documentation:** added verified reasoning
  recipes (`docs/guides/recipes/reasoning.md`), the 12th package skill
  (`exagent-actors`), and progressive reading maps and step-by-step tutorials
  across the human documentation guides.

## Verification

- **Compatibility & offline suites:** compared directly against published
  `3.0.0` and `3.1.0` Hex packages (0 public removals, byte-identical schema v1
  DDL, verified 3.1 → 3.2 PostgreSQL 18.7 snapshot/C7 resume and reconciliation
  on schema v1 and v2). Four full offline runs across Elixir 1.20.0 / OTP 29
  and Elixir 1.18.4 / OTP 28 passed **4,968/4,968** cases with zero flakes;
  `bin/check --partitions 9` passed all stages (4 clean Dialyzer projects,
  53/53 executable documentation examples, 0 ExDoc/link errors across 245 HTML
  / 244 Markdown / 243 EPUB pages, deterministic Hex TAR and isolation checks).
  Coordination stress (`--repeat-until-failure 50`, 2 concurrent partitions)
  passed 51/51 repetitions both offline and on PostgreSQL 18.7.
- **Live Anthropic qualification (2026-12-07, ReqLLM 1.32.0):**
  - `anthropic:claude-haiku-5-5`: `g3` (12/12), `coord32` (7/7), `coordload32`
    (6/6 with private PostgreSQL 18.7 and 10-minute soak: `[-1, 0]` process
    delta, `+5.96 MB` max memory drift, `0` new ETS tables), `erase30`,
    `media` (`anthropic_files`), `citations` (2/2), `integration` (12/12), and
    `evalk33` all passed. `stress32` passed 60/61 oracles (8/9 cases); a
    controlled 7-trial long-context diagnostic on a realistic 598,653-token
    corpus passed 3/3 exact (Haiku 5.5 2/2, Sonnet 5.5 1/1).
  - `anthropic:claude-sonnet-5-5`: 9/9 live checks passed (text sync/stream,
    tools + signed reasoning replay, Ecto `:native` + `output_strict: true`
    in 1 turn sync/stream, closed JSON Schema `:tool` in 1 turn sync/stream,
    and tools + strict Ecto).
  - Other providers rely on stock ReqLLM 1.32.0 and offline/loopback suites
    without fresh live re-qualification on 3.2.0.
  [Support and release status](https://github.com/akorda-software/exagent/blob/v3.2.0/docs/status.md#320-verification)

Install `{:exagent, "~> 3.2.0"}` from Hex. Companion packages
`exagent_dashboard 0.1.0` (`~> 3.1`), `kino_exagent 0.2.0` (`~> 3.1`), and
`exagent_ash 0.1.0` (`~> 3.0`) remain candidates pending independent publication.
[Try the companion packages](https://github.com/akorda-software/exagent/blob/v3.2.0/docs/guides/getting-started.md#try-local-release-candidates-together)
