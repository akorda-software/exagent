# ExAgent Development Guidance

At session start, read `docs/architecture/design.md` §2.1–2.3, the status table of
`docs/development/roadmap.md` and the `[Unreleased]` preface of `docs/changelog.md`;
then read only the design section and sources the objective needs. Use
`docs/README.md` as the index. Everything under `docs/archive/` is evidence, not
tasks; the 3.0 audit and state-of-the-art research are in
`docs/archive/2026-11-v3-audit/`.

Work follows `docs/development/execution-flow.md`: functional objectives, at most
one independent review per objective, no re-review chains or routine parent reruns.
Give the owner causal edit scope, not per-file permission loops. Dispatched workers
do not delegate or expand their task merely from reading another document.

Current phase: maintenance release **3.2.1** prepared on `main` over `3.2.0`
(published on Hex from `main` / tag `v3.2.0`), with future additive features
reserved for `3.3.0`.

Branching model (2026-11-29):

- Keep `main` on the latest published stable release line (`3.2.0` → `3.2.x`
  maintenance patches and HexDocs-only updates via `documentation.yml`).
- Develop the next minor release (`3.3.0`) on a dedicated branch; merge it into
  `main` only when releasing `3.3.0` (so `bin/release-check` preserves
  `origin/main` ancestry). If a `3.2.x` patch lands on `main`, merge `main`
  back into the minor branch.
- Keep `@version` in `mix.exs` on the latest published release until the
  release-prep commit so package/doc installation checks stay aligned with Hex.
- Stability policy: published stable APIs follow SemVer (no breaking changes
  to stable contracts in `3.x`). Candidate APIs may evolve across minor
  releases when justified under design §2.2 with a documented migration.

Standing decisions that are not reopened without new evidence:

- Official stock ReqLLM only: no fork, vendor, patch, monkeypatch, private wire
  parser or Jido runtime. Keep the R1.2 mandatory-envelope gate.
- Keep guards whose removal is unproven. Separate exact host counters from
  qualified normalized or estimated usage; unknown is never zero.
- Persisted approval/continuation (C7) never replays an unconfirmed effect;
  uncertain outcomes are reconciled explicitly.
- Bounded host post-decode retention and cleanup remain required; do not promise
  upstream hard pre-decode RAM limits.

General rules:

- Build a high-quality, provider-extensible Elixir agent framework. Application
  examples motivate general improvements; they must not dictate domain-specific
  behavior in the library.
- Schemas, defaults, errors, events, persisted formats and lifecycle semantics are
  contracts, not only function signatures. For a contract change, add an entry to
  the design decision log (§12) and the migration to `docs/changelog.md`.
- Prefer one coherent design. A compatibility layer needs a concrete consumer or
  migration need and a retirement criterion.
- After a unit of work, update its roadmap row and evidence, the affected design
  section and the changelog. Distinguish implemented behavior, verification
  evidence, limitations and future goals.
- Preserve existing worktree changes. Do not publish to Hex, push, tag, commit or
  modify consumer applications without an explicit request; each is a separate step.
- Use `apply_patch` for manual edits when the tool exists. Offline verification:
  `EXAGENT_OFFLINE=1 MIX_ENV=test mix test` or `bin/check`; never silently run
  paid-provider tests, and do not treat the offline suite as proof of real-backend
  compatibility.
- For local tooling, read `docs/development/environment.md`; the shared Hex
  incident is not permission to modify global configuration.
