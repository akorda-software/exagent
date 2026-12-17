# ExAgent 3.2.2

ExAgent 3.2.2 is a maintenance release for 3.2.x that updates the runtime stack
to stock **ReqLLM `1.33.0`**, **LLMDB `2026.12.2`** (CDB catalog, removing the
transitive `toml` dependency and its compiler warnings), **Zoi `0.20.0`** and
**Mint `1.12.1`** (covering six TLS and HTTP security advisories), and refreshes
companion and test dependency floors. All stable 3.2 APIs, `ExAgent.Store`
format level `1`, and existing PostgreSQL schemas and continuation records
remain compatible — no database migration is required.

## Highlights

- **Stock ReqLLM `~> 1.33.0`, LLMDB `2026.12.2` and Zoi `0.20.0`:** Adopts the
  CDB-backed LLMDB catalog, completely removing the unmaintained `toml 0.7.0`
  transitive dependency and its 19 Elixir 1.20 / 15 Elixir 1.18 compiler
  warnings from every consumer profile. Consumers now also receive ReqLLM
  `1.33.0` fixes — including truthful `usage_reported` cache-count provenance
  across built-in providers, Anthropic SSE stream error surfacing and thinking
  block replay ordering, tools preserved during structured text generation, and
  the refreshed December 2026 model catalog.
- **Security floors for Mint (`>= 1.12.1`) and test Postgrex (`>= 0.23.1`):**
  Raises the runtime Mint floor to `~> 1.12 and >= 1.12.1` to pull in the six
  HTTP/1, HTTP/2 and TLS `partial_chain` security fixes from Mint `1.12.0`
  (`CVE-2026-144982` CRITICAL, `CVE-2026-140329` HIGH, `CVE-2026-134902`,
  `CVE-2026-142018`, `CVE-2026-143856`, `CVE-2026-144881`) plus the macOS trust
  store and per-connection memory fix in `1.12.1`. Updates the test-only
  Postgrex floor to `~> 0.23.1` (`CVE-2026-151446`, `CVE-2026-139965`).
- **`mix exagent.doctor` CDB catalog compatibility:** Updates
  `ExAgent.Mix.Doctor` to read the local catalog timestamp through the public
  `LLMDB.loaded_catalog_revision/0` API instead of the removed internal
  `LLMDB.Packaged` module.
- **Companion packages in the source checkout:** `exagent_dashboard` raises its
  LiveView floor to `>= 1.0.22` / `>= 1.1.36` / `>= 1.2.17` (resolving `1.2.18`)
  for `CVE-2026-134907`, `CVE-2026-147458` and `CVE-2026-144882`, and updates
  Phoenix to `1.8.19`. `exagent_ash` raises its Ash floor to `~> 3.42 and >= 3.42.1`
  for five upstream authorization advisories (`CVE-2026-141257`,
  `CVE-2026-137151`, `CVE-2026-149518`, `CVE-2026-149755`, `CVE-2026-137158`).

## Upgrading

Run:

```sh
mix deps.update exagent req_llm mint llm_db zoi
mix deps.unlock --unused
mix deps.get
```

- **Required floors:** Stock ReqLLM `~> 1.33.0`, Mint `~> 1.12 and >= 1.12.1`,
  HPAX `>= 1.1.1` (1.x), Decimal `>= 3.1.2` (3.1.x) or `>= 3.2.1` (3.x), and
  optional Plug `>= 1.20.6` (1.x).
- **Removed transitive:** `mix deps.unlock --unused` drops `toml` from your
  lockfile if nothing else in your application depends on it.
- **Mint 1.12 TLS behavior:** A custom trust store containing only a
  non-self-signed end-entity certificate now fails with `unknown_ca`, matching
  OTP `:ssl`; include the issuing CA or use a self-signed certificate in local
  TLS test fixtures.

See the
[3.2.1 → 3.2.2 upgrade guide](https://github.com/akorda-software/exagent/blob/v3.2.2/docs/guides/migration.md#upgrade-from-321-to-322)
and [changelog](https://github.com/akorda-software/exagent/blob/v3.2.2/docs/changelog.md)
for full details.
