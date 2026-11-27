# Optional OpenTelemetry observability

## Offline load measurements

From a source checkout with dependencies built, run the following on an idle host.
The probe prints JSON lines and accepts scenario names such as `long` or `servers`.

```sh
EXAGENT_OFFLINE=1 MIX_ENV=test ERL_FLAGS="+S 4:4" mix run test/support/load_probe.exs
```

On an Intel Core Ultra 9 275HX, Elixir 1.20 / OTP 29, four BEAM schedulers,
the warmed text run took **117 µs** against **1.09 µs** for the fixture alone.
One 4 KiB tool result and two model calls took **379 µs** against **1.95 µs**
for the two direct calls. Those runs used about 17.1k and 42.1k VM reductions.
Four Telemetry callbacks and five internal run events incrementing counters
raised the text run to 122 µs and 17.5k reductions. Handler IO adds its own cost.

| Workload | Measurement on this host |
|---|---|
| 100 / 1,000 concurrent Server chats | All chats waited inside their model at the same barrier. VM memory rose by 9.1 / 81.0 MB over the respective pre-start baselines, including callers, servers and workers. A November 26 repeat measured 13.8 / 78.5 MB. Three pairs around the buffer change measured 13.6 / 78.6 MB before and 13.7 / 78.2 MB after. |
| 100 slow streams | At a 50 ms stall on the first delta, the largest consumer mailbox had 0 waiting messages, including in the November 26 repeat. All drained 32 deltas with 1 ms sleeps. With 512 prior messages and eight tool calls, a separate progress sink saw 16 snapshots, the largest 820 kB in external-term representation. Backpressure bounds deliveries in flight, while a single snapshot can still carry full history. |
| ETS / Frame3 | 1,000 snapshot save/load pairs at concurrency 32 took 27 µs per pair. 32 full pause/decide/resume cycles at concurrency eight took 17.8 ms per cycle. The table retained 1,032 records with 1.44 MB of JSON. Store lifetime and host cleanup determine how many independent records accumulate. |
| 1,000 MCP sessions | At capacity the next initialize returned `:capacity`. The owner used 230 kB plus 43 kB of referenced binaries. After closing all sessions and collecting garbage it used 2.8 kB with zero referenced binary bytes. |

| Wave 22 Server sample | VM memory above the pre-start baseline |
|---|---:|
| 100 / 1,000 new chats waiting in their models | 12.6 / 75.2 MB total |
| 1,000 chats with 64 KiB of history and stalled demand readers | 205.7 kB per conversation |

A separate offline workload ran 1,000 Server conversations with 64 KiB
of history each. Demand readers stopped for 50 ms while the model waited at
a barrier. Three later waves produced 3,000 streamed turns with 10 ms of
simulated model latency and roughly 58,000 page reads and acknowledgements.
The earlier November 26 run measured 111.9 kB of VM memory per idle
conversation and 185.5 kB at the stall. Turn p50 and p95 were 548 and
572 ms. With ETS snapshots they were 989 and 1,180 ms.

Three interleaved pairs on the shared host measured the sequence index.
Figures are medians of the three samples for each revision.

| Demand workload | Before indexing | With sequence index |
|---|---:|---:|
| VM memory per conversation, idle / stalled | 111.8 / 185.6 kB | 111.5 / 205.8 kB |
| Turn p50 / p95 | 753 / 803 ms | 728 / 767 ms |
| Page read p95 | 13.49 ms | 12.86 ms |
| Turn p50 / p95 with ETS snapshots | 1,385 / 1,596 ms | 1,262 / 1,459 ms |
| Page read p95 with ETS snapshots | 13.09 ms | 11.68 ms |
| Median JSON bytes per ETS snapshot | 74,913 B | 74,913 B |

The largest Server and reader mailboxes at the sampled stall held zero and
one waiting messages, respectively. The Server process memory sample at the
stall rose from 34.7 to 55.4 kB per owner after GC. Turn p95 without snapshots
ranged from 705 to 868 ms before the index and 680 to 1,068 ms with the index.

A second set of three interleaved pairs used the integrated wave 18 build.
The buffer starts as a compact list and builds the ordered index when it
first retains more than 32 events. The deep-page probe reads the final eight
of 16,384 retained events from a gap between sequence numbers.

| Measurement | Eager index | Index after 32 events |
|---|---:|---:|
| VM per conversation, idle / stalled | 112.1 / 206.4 kB | 112.0 / 186.0 kB |
| VM per conversation, stalled with ETS snapshots | 277.3 kB | 256.5 kB |
| Server process memory per owner at stall, after GC | 55.4 kB | 34.7 kB |
| Turn p50 / p95 | 475 / 502 ms | 481 / 498 ms |
| Page read p95 | 8.37 ms | 8.47 ms |
| Turn p50 / p95 with ETS snapshots | 900 / 1,050 ms | 892 / 1,037 ms |
| Deep page, reductions and mean time per read | 106.7 and 18.83 µs | 105.0 and 18.92 µs |

The largest mailboxes at the stall held zero messages for Server and one
for the reader. The median ETS snapshot was 74,913 B in each build.

The `long` scenario starts with 128 × 8 KiB messages, rotates a private
64 KiB model cursor on each request and returns 4 KiB from a tool on every
step except the last. These are medians of three warmed runs per version on
the same host, alternating the baseline (`9d569f1`) and the incremental ledger.

| Model steps | Baseline µs/step | Incremental µs/step | Baseline VM reductions/step | Incremental VM reductions/step |
|---:|---:|---:|---:|---:|
| 50 | 1,633 | 586 | 384,277 | 25,088 |
| 200 | 4,386 | 569 | 1,494,460 | 24,995 |
| 800 | 16,568 | 589 | 5,931,965 | 24,584 |

An earlier 201-step measurement found a 96-word run stack, 2.00 MB of
run-referenced binaries and 7.2 kB of ledger-referenced binaries after
releasing past model cursors. The canonical history then occupied 2.25 MB.

Retention tests also sample the run while its terminal progress callback waits
and the ledger while its root remains alive. A rejected 256 KiB hook replacement
leaves under 16 KiB of referenced binaries in the run. Three terminal reports
with slices of separate 512 KiB buffers leave under 12 KiB in the ledger.
A killed child retains its reported token counts and partial price subtotal
for export, and releases its model cursor.

Times under concurrency are batch wall time divided by completed units.
Process samples follow a full GC and count distinct backing binaries per
process. Binaries can be shared between processes. VM samples are point
measurements. Each ancestor accumulates closed usage and adds its outstanding
requests when read. If the historical floating-point rounding matters, the
ledger re-sums the scalar price in the original map order. Omission markers
and special identity reports can require the full ordered fold. C7 exports
still enumerate receipts. The model and context-taking tools receive ordinary
chronological lists: appending to such a list copies its spine, and sending it
to another BEAM process copies its terms. The measured per-step reductions
were flat across these sizes; applications processing the whole history each
turn can still do quadratic work. Use `:max_steps` and `:max_history_bytes`
when sizing workloads.

### Model attempt and stream load

The wave 25 comparison used the same offline TestModel probes on
`25bd7f3` and on the updated code, with Elixir 1.20.0, OTP 29 and four
schedulers. Server ranges cover three interleaved trials per build. Stream
times are medians of nine trials per build.

| Workload | Before | After |
| --- | ---: | ---: |
| 1,000 chats with empty history, VM increase at the model barrier | 121.4–122.4 MB | 75.9–106.4 MB |
| Same barrier in a process census, VM increase | 124.7–125.5 MB | 78.5–108.3 MB |
| Median model worker in each census, before forced GC | 68.2 kB | 21.9–55.4 kB |
| 4,096 deltas by demand, answer only / two phases | 357.0 / 358.6 ms | 51.1 / 51.1 ms |
| 4,096 phased deltas, direct with events / with a progress callback | 33.2 / 89.2 ms | 35.5 / 42.1 ms |
| 5,000 deltas across two requests, elapsed | 503.2 ms | 67.4 ms |
| 5,000 deltas across two requests, sampled peak VM increase | 5.45–5.47 MB | 4.10–4.12 MB |

The median worker measured 21.9 kB after forced GC in all three censuses on
each build. Each delta was 32 B. The two-request case delivered 2,500
commentary and 2,500 answer deltas. A single request stopped after admitting
4,096. Readers paused at delta 2,048 had zero waiting messages in both
builds.

The worker sends fewer bytes to the guardian when it reuses the progress
base. In this fixture that base includes a live TestModel with its script.
A host callback receiving full snapshots can still incur prefix copying if
it sends the binaries to another process. An `:eprof` sample at 1,024
deltas recorded 1,537 iodata conversions before the change. The profiler
reported no conversion above its 500 µs display threshold afterward.

With two retryable failures and one successful leaf per Fallback request,
the load probe verified 30,000 start/stop pairs for 10,000 logical requests.
With zero, one or four counters and with a stalled receiver, request p95
was 6.18–6.24 ms before and 6.19–6.27 ms after. The separate dispatch
microbenchmark measured about 62–63 ns per additional counter callback
before and 49–55 ns afterward. The stalled receiver held 60,000 messages
in both builds. Its process used 46.4 MB before and 42.8 MB after. The
corresponding VM increases were 53.5 and 49.9 MB.

The integrated wave 26 repeat retained 30,000 pairs with p95 of
6.32–6.71 ms across the four handler variants. The stopped sink held
60,000 messages and used 42.8 MB. The comparable wave 25 load report
recorded 6.18–6.22 ms and 44.0 MB.

The wave 26 demand stream repeat took 49.7–51.3 ms for 4,096 phased
deltas and 66.3–67.5 ms for 5,000 across two requests. The latter sampled
a 4.12 MB peak VM increase. A stalled demand reader had zero messages
waiting, and the per-request limit admitted 4,096 deltas.

### Reviewed stream load

Three alternating passes per build exercised 1,000 TestModel Server
chats per arm with 32 active turns. Each model emitted 64 deltas of
32 B and simulated a 2 ms wait every eight. The wave 27 comparison
used the same Elixir 1.20.0, OTP 29 and four schedulers on both builds.
Publication times end at the Server's synchronous fanout call.

| Workload | Turn p95, before → after | Delta emission to publication p95, before → after |
| --- | ---: | ---: |
| No guard | 33.3–34.1 → 33.4–33.9 ms | 228–238 → 222–237 µs |
| Input classifier | 36.4–38.2 → 36.7–37.3 ms | 237–264 → 226–243 µs |
| Stream guard, 1,024 B | 34.4–35.8 → 31.2–37.2 ms | 9.70–9.88 → 9.54–9.73 ms |
| Stream guard, 32 B | 40.1–40.8 → 36.3–37.7 ms | 314–337 → 278–289 µs |

The median first published delta with the 1,024 B guard took about
9 ms longer than the unguarded median in each pass. The guard performs
one digest update per nonempty phase in an accepted window. That
fixture checked two windows per turn, plus a comparison against the
terminal. The 32 B arm checked 64 windows.

Across 16 direct turns, the 1,024 B arm went from 1,040 to 48 SHA-256
updates. The guard's traced BEAM heap allocations fell from 333,554 to
269,842 words. The 32 B arm still made 1,040 updates. Its allocations
fell from 388,601 to 331,827 words.

Wave 26 reported a +594–607 MB VM increase when guarded chats closed,
versus +299–350 MB for its plain arm. On the wave 27 base, the 1,024 B
guard sample measured +317–320 MB before forced GC and +151–156 MB after.
The updated build measured +312–320 MB and +144–151 MB, respectively.
The before-GC ranges overlap. These are VM snapshots at trial completion
and include the harness and resident Server owners.

### Online evaluation under load

The offline wave 18 probe used TestModel on the same host with four BEAM
schedulers. It held one evaluation open, filled the queue and measured
10,000 rejections from up to 32 producers. After release, a local OTLP
callback returned `:ok` for each result. The table shows medians of three
before/after pairs against the wave 18 durable identity baseline.

| Measurement | Before | After |
|---|---:|---:|
| Rejected offer p95, 16 / 64 / 256 slots | 151 / 5,933 / 26,527 µs | 2 / 2 / 2 µs |
| Batch wall time, 256 slots | 3.784 s | 5.15 ms |
| Drain with the local callback, 256 slots | 11.94 ms | 9.17 ms |
| ETS bytes at 256 slots, full / drained | 283 / 40 kB | 283 / 69 kB |

A separate profile at 256 occupied slots counted 262,144
`:ets.insert_new/2` calls for 1,024 rejected offers on the baseline. With
the index it counted zero insertions and 1,024 index lookups. The free
entries account for about 29 kB after drain. The owner mailbox showed zero
waiting messages at the sampled points. The drain includes callback work,
Telemetry handlers and slot release. Collector transport and ingestion
latency are outside this offline measurement.

## PostgreSQL load measurements

The checkout's PostgreSQL probe runs scripted models with synthetic data and
prints JSON lines, including the executed `EXPLAIN (ANALYZE, BUFFERS)` plans.
These samples used PostgreSQL 17.4 on loopback with 128 MiB of shared buffers,
fsync enabled and the temporary data directory on tmpfs. The host was an Intel
Core Ultra 9 275HX with Elixir 1.20, OTP 29 and four BEAM schedulers.

| Workload | Observed |
|---|---|
| 1,000 Conversations, 32 callers, pool of 16 | Three waves of keyed 4 KiB turns, each retried with the same key and taken through pause, approve and resume. The C7 adapter's p95 rose from 24.0 to 34.4 to 43.6 ms over 14 transitions per turn. At wave three, p95 for admission-store operations was 6.7 ms. Sampled peaks were 25 pool waiters, two PostgreSQL lock waiters and a 61 ms transaction. |
| Conversation storage after one, two and three waves | The same 1,000 C7 rows held 30, 49 and 68 MB of logical JSON. The largest journal grew from 427 to 1,007 bytes and the journals held 1,000, 2,000 and 3,000 live receipts. Total relation size including indexes, TOAST and superseded row versions was 197, 649 and 1,293 MB. After wave three, the median owner used 55 kB of process memory and referenced 109 kB of backing binaries. |
| 100 durable Jobs, 16 workers, pool of eight | 3,978 admissions/s and 104 completions with confirmed Server notice admission/s. Repeating submission retained one Oban row per ID. After retiring one lost start, pruning reduced 102 Oban rows to zero and 101 receipts with 425 kB of specs to 101 tombstones with zero spec bytes. The 100 C7 job records have their own lifecycle. |
| ResultStore, 32 callers, pool of 16 | 1,000 independent scopes completed about 9,140 put/fetch pairs/s. One shared scope kept 64 results and processed 1,174 puts/s with up to 15 sampled advisory lock waiters. A subsequent expiry sweep removed all 1,064 results in batches of at most 37. |
| Memory, 16 callers, pool of eight | 100 independent scopes each held about 96 KiB of JSON and completed 3,304 update/read pairs/s. On one shared scope, 92 edits committed and eight exhausted their CAS retries. |

For the first wave of 1,000 conversations at concurrency 32, pools of 8, 16
and 32 produced 55.6, 52.5 and 54.7 turns/s. Peak checkout queues were 33,
16 and zero and checkpoint p95 was 34.7, 26.8 and 25.2 ms, respectively.
The probe samples `pg_stat_activity`, `pg_locks` and DBConnection checkout
queues about every 10 ms with a separate connection. Short waits can fall
between samples. Checkpoint latency includes pool checkout, validation and
commit. Backing binaries can be shared, so per-owner counts do not sum to VM
memory. PostgreSQL vacuum can make dead space available for reuse. Track the
physical relation alongside live payload bytes when sizing storage.

| Change | Before → after on this host |
|---|---|
| Unscoped pages seek around the reserved key range | A 50-item page among 40,065 rows discarded 40,000 scoped rows before the change. Execution touched 19,917 → 23 shared blocks and took 18.94 → 0.06 ms. The first and deep scoped pages each touched 25 blocks. |
| Result eviction looks up victim IDs by primary key | With 1,065 results and one victim, the delete's target access went from scanning 1,065 rows to fetching one. The statement touched 73 → 43 shared blocks and took 0.202 → 0.105 ms. Ranking the writing scope still used a sequential scan on this fixture. |
| Memory decodes notes into owned binaries | A retained 128-byte note referenced a 98,476-byte buffer before and 128 bytes after. A read still fetches and decodes the scope's complete file tree. |

### Optional segmented Store

In a paired rerun with PostgreSQL 17.4, 1,000 conversations and 42,000 C7
transitions produced these measurements. The relation size includes indexes,
TOAST and fragment rows. WAL is the change in insertion LSN over the three
turn waves. Both stores ended with 67.7 MB of live C7 JSON.

| Layout | Physical relation by wave | WAL across waves | Checkpoint p95 by wave |
|---|---|---|---|
| Inline | 246, 697, 1,341 MB | 1,501 MB | 26.7, 35.4, 43.6 ms |
| Segmented | 148, 282, 418 MB | 587 MB | 30.2, 38.0, 46.5 ms |

The segmented layout reduced final relation size by 69% and WAL by 61%.
Its p95 was higher in this pair. Other runs on the shared host measured
third-wave p95 between 41 and 59 ms with segments and 44 to 84 ms inline.
The benchmark uses synthetic text and includes pool checkout. Reads and
validation still assemble the full record.

The November 26 rerun used the same concurrency and 42,000 transitions.
WAL per transition includes admission writes from the whole probe. Final
relation size varies with space reuse across the waves.

| Layout | Final relation | WAL total and per transition | Checkpoint p95 by wave | Final admission p95 |
|---|---:|---:|---:|---:|
| Inline | 1,344 MB | 1,516 MB and 36.09 kB | 24.2, 30.9, 38.9 ms | 4.95 ms |
| Segmented | 303 MB | 598 MB and 14.23 kB | 26.4, 33.3, 42.0 ms | 5.59 ms |

An isolated PostgreSQL 17.4 probe used three interleaved before/after pairs.
Each case ran 64 independent C7 journals with eight concurrent callers,
64 KiB of synthetic history, one local tool and two Test model requests.
The guarded case enabled tool input, tool output and output checks. Logical
write bytes include the new fragments, root data, references at 8 B each,
digest and run header. WAL includes every write in the timed case.

| Segmented journal | Before | After |
|---|---:|---:|
| Plain `finish`, median logical bytes | 4,684 B | 4,692 B |
| Guarded `finish`, median logical bytes | 9,575 B | 5,297 B |
| Plain WAL per committed CAS | 28.69 kB | 28.24 kB |
| Guarded WAL per committed CAS | 29.51 kB | 28.58 kB |
| Guarded mean logical bytes per committed CAS | 18.95 kB | 18.15 kB |
| Guarded CAS p50 / p95 | 14.20 / 20.74 ms | 12.61 / 18.76 ms |

A separate pass attributed the guarded `finish` writes by fragment. The
median full journal was 222,667 B. Both builds wrote 34 B of accepted
rows and 401 B of certificate values, with 202 B of certificates reused.
Other JSON in newly written fragments fell from 8,196 B to about 3,911 B.
The manifest, references and digest used 837 and 845 B, respectively.
The run header used 105 B. Starting a new fragment at the first object
of an encoded history keeps the unchanged first message reusable when
`finish` adds accepted rows to the snapshot. The writer persists the JSON
already encoded by the transition validator. Journal reads still assemble
and validate the complete document.

In the wave 22 cancellation probe, each layout ran 64 pauses at concurrency
eight with 200 accepted messages per run.

| Layout | Median logical bytes per cancellation CAS | CAS p95 |
|---|---:|---:|
| Inline | 491,498 B | 45.49 ms |
| Segmented | 8,245 B | 41.18 ms |

At a model barrier with 1,000 waiting C7 writers, the original wave 22
probe held 0.51–2.86 GB across writers. In a three-pass rerun, the median
fell from 962 to 88.75 MB after reclaiming temporary reservation and
intent-validation allocations. A forced GC at the barrier measured 34.57 MB.

A separate inline comparison on PostgreSQL 18.6 measured 1,340 MB with PGLZ
and 543 MB with LZ4. The whole-probe WAL was 1,508 MB and 701 MB respectively.
LZ4 requires PostgreSQL built with LZ4 support and supplies a storage option
for hosts that keep the inline layout.

### Reproduce the workload

From the source checkout, pick a free high port and point `pg_bin` at your
PostgreSQL binaries. The probe creates a fresh schema per invocation. Run the
same probe against each revision for a before/after comparison.

```sh
(
  set -eu
  pg_bin=/path/to/postgres/bin
  pg_dir=$(mktemp -d)
  pg_port=55434
  cleanup_pg() {
    "$pg_bin/pg_ctl" -D "$pg_dir/data" -m fast -w stop >/dev/null 2>&1 || :
    rm -rf -- "$pg_dir"
  }
  trap cleanup_pg EXIT
  "$pg_bin/initdb" -D "$pg_dir/data" --auth=trust -U postgres
  "$pg_bin/pg_ctl" -D "$pg_dir/data" -l "$pg_dir/postgres.log" \
    -o "-p $pg_port -k '' -c listen_addresses=127.0.0.1" -w start
  "$pg_bin/createdb" -h 127.0.0.1 -p "$pg_port" -U postgres exagent_test

  export EXAGENT_OFFLINE=1 MIX_ENV=test EXAGENT_PG_PORT=$pg_port ERL_FLAGS="+S 4:4"
  mix run test/support/postgres_load_probe.exs --size 100 --concurrency 16 --pool 8
  mix run test/support/postgres_load_probe.exs --size 1000 --concurrency 32 --pool 16 conversations
  mix run test/support/postgres_load_probe.exs --size 1000 --concurrency 32 --pool 16 --segments conversations
  mix run test/support/postgres_load_probe.exs --size 1000 --concurrency 32 --pool 16 results
)
```

Use `--headers` to change the default 40,000 scoped fixtures and `--turns`
to change the default three conversation waves. With no scenario names the
probe runs all five. Jobs and ResultStore age disposable rows to exercise
cleanup. Jobs tombstones keep the retired ID fenced across clock rollback.

### Continuation lease renewals

The wave 25 probe held 500 C7 runs at a Test model on PostgreSQL 17.4 with
fsync enabled, four BEAM schedulers, a 32-connection pool and a 20 s lease.
It released 500 writers together for each burst. Latency includes pool
checkout and excludes the wait imposed by the probe's barrier.

| Layout and heartbeat | p95 before | p95 after | WAL before | WAL after |
|---|---:|---:|---:|---:|
| Inline, first | 82.5 ms | 91.2 ms | 370.6 kB | 366.0 kB |
| Inline, warm | 64.6 ms | 52.3 ms | 120.2 kB | 120.0 kB |
| Segmented, first | 85.9 ms | 90.9 ms | 507.1 kB | 503.3 kB |
| Segmented, warm | 52.7 ms | 41.2 ms | 190.0 kB | 177.6 kB |

Each burst wrote one 196 B JSON lease row per writer. WAL covers the
whole burst. The earlier sequential fixture used short IDs and wrote
132 B per row and 229–240 B of WAL per heartbeat. In the paired comparison,
the first-heartbeat p95 rose. The warm path went from seven statements
to four, excluding the transaction boundaries. Pool checkout still
accounted for most of the measured latency in the warm bursts. The journal
and its fragments retained their bytes. A separate pass injected a rollback
into one warm renewal. Its retry confirmed 253–257 ms after rejection.

The arrival probe grouped first renewals in 250 ms intervals by time since
each writer entered the claim. The largest group fell from 498 to 59 in
inline and from 500 to 65 in segmented storage. With a 20 s lease, the
first renewals arrived about 7.5–10 s after entering the claim. Subsequent
renewals use the midpoint of each newly granted window.

Two integrated wave 26 passes measured first-burst p95 of 78–81 ms
inline and 85–113 ms segmented. Warm p95 was 41–46 ms inline and
37–38 ms segmented. Warm WAL was 123–125 and 181–207 kB per burst,
respectively. Each heartbeat still wrote a 196 B lease row, and a
rejected renewal confirmed on retry in 253–255 ms.

Subject retention brings a warm PostgreSQL renewal of a scoped agent to
five SQL statements, excluding transaction boundaries. The renewal takes
a shared lock on the retention marker before locking the journal root.
Erasure takes an exclusive lock on the same marker. Holding the locks in
the renewal transaction orders the lease write against the erasure fence.

The wave 28 QA repeat used 500 writers, PostgreSQL 17.4 on disk with fsync
enabled, a 32-connection pool, four BEAM schedulers and a 20 s lease.
The claim seeded the projection before the burst. In the second burst,
each layout ran 500 `FOR SHARE` reads. The inline p95 was 103.2 ms and the
segmented p95 was 126.7 ms. The marker lock generated 28.0 kB and 27.4 kB
of WAL respectively. The journal and its fragments retained their bytes.

### Continuation transition load

The wave 26 offline probe used local Test models and four BEAM schedulers.
On ETS, an interrupted 32-item manifest filled the first eight slots in
0.41 s, down from 0.79 s. With 32 concurrent branches, filling all slots took
9.7 s, down from 40.1 s. The updated build completed all 32 items in 36 s
and 50 s at the two concurrency settings. The writer used about 8.4 MB
when all 32 model callbacks were held, on either build.

On inline PostgreSQL 17.4 with fsync, a pool of 16 and 32 callers resumed
1,000 approved turns. The p95 went from 418 to 380 ms. The run issued two
journal reads and seven updates per turn, and wrote about 45.7 MB of WAL
across the batch. In a separate instrumented batch of 256 turns, the p95
of the finish transaction went from 28.9 to 21.9 ms. These timings describe
the measured fixture. Each model and tool effect has its own intent and
outcome commits.

The integrated wave 26 run measured resume p95 of 318 ms and active
cancellation p95 of 15.1 ms with the same 1,000-conversation fixture.
The wave 27 pair used that fixture and a held-worker census.

| C7 Server at the model barrier | Before | After |
| --- | ---: | ---: |
| VM growth before / after a census-wide GC | 167.6 / 58.5 MB | 130.8 / 58.2 MB |
| Median run worker, before / after the census GC | 55.5 / 22.0 kB | 22.0 / 22.0 kB |
| Median scope, before / after the census GC | 18.6 / 5.8 kB | 13.7 / 5.8 kB |

The staged census of 96 held workers grew from 4,435 to 17,730
median allocated BEAM words when the writer replied to the open-claim
call. The worker only needed the confirmed attempt ID. The updated
writer projects that ID before replying. The 1,000-conversation probe
first collects the Server owners and model workers, then samples and
collects all conversation processes. Its C7 VM totals include the
writers and scope processes. The earlier
[Server census](#model-attempt-and-stream-load) exercised ordinary chats.

In the wave 27 pair, resume p95 was 343 ms before and 337 ms after.
Active cancellation p95 was 17.7 ms before and 15.2 ms after. Resume
used two journal reads and seven updates per turn, with about 45.7 MB
of WAL across the batch.

## LiveDashboard and Telemetry.Metrics reporters

Add `{:telemetry_metrics, "~> 1.1"}` to the application dependencies when
compiling ExAgent to enable `ExAgent.Telemetry.metrics/0`. A Phoenix router
can pass the module directly to LiveDashboard:

```elixir
live_dashboard "/dashboard", metrics: ExAgent.Telemetry
```

A reporter can append `ExAgent.Telemetry.metrics()` to its own definitions.
The duration summaries use milliseconds. Tool durations distinguish measured
worker time from batch duration. Request counts include corrective retries.
Token sums use request or attempt stops and keep usage quality and coverage as tags.
Missing token dimensions have no measurement. Run and request error counters
group known diagnostics by type. These include `"store_migration_required"`,
`"rate_limiter_migration_required"` and `"continuation_handoff_catalog_changed"`.
Nested causes retain their enclosing type. A tool call refused before
dispatch because it requires deferral reports `"tool_requires_deferral"`.
Custom types share `"other"`.
The Fallback retry event reports the scheduled wait in `delay_ms`.
Guardrail trips count by stage and structured previews count by output mode.
Compaction sums `estimated_tokens_saved` by status. Rate limiter waits,
refusals and cooldowns count and summarize `wait_ms` by the configured quota
key, which can name a configured provider or provider/model pair.
`[:exagent, :rate_limiter, :settlement_retry]` counts shared settlement
retries and summarizes their backoff in `delay_ms` by quota key.
The `[:exagent, :usage_limits, :budget, :settlement, :unconfirmed]` event records a
failed settlement retry with `count: 1` and empty metadata. Read pending
reservations in the authorized budget account to reconcile balances.
No other definition tags model names, and none tags content, agent names
or run IDs.

### Model attempts and logical requests

| Series | Source | Counts and measurements |
| --- | --- | --- |
| `exagent.model.request.*` | The run's admitted logical request | One start per request. Its totals can cover several Fallback attempts or a cassette replay. |
| `exagent.model.attempt.*` | Entry to and exit from the selected model callback | One start and stop per dispatch, including each Fallback leaf and retry. Each stop has a duration, outcome and qualified token counts when known. |
| `gen_ai.client.inference.*` | Native ExAgent or the optional ReqLLM bridge | One duration sample per observed inference operation. Known input and output tokens have separate histograms. |

Choose the request series for request volume and totals. Choose the attempt
series for dispatch volume, latency and reported usage by callback. The
series observe overlapping work, so query each at its own boundary. Use the
ReqLLM timing series for streaming diagnostics.

`[:exagent, :model, :attempt, :start]` shares the dispatch boundary with
`exagent.attempt.dispatched=true` on model spans. It works with tracing
disabled. Preflight skips, quota refusals and cassette replays produce zero
attempts. The logical request's `fixture: :replay` identifies replay. A
recording still invokes the adapter and carries `fixture: :record`. The
scripted TestModel uses `source: :test`. For other models, `source: :adapter`
records callback entry. A callback can still fail before opening a connection.

Pair each start and stop by `telemetry_span_context` and join to the model
span's `exagent.attempt.id`. Group them by the logical `model_request_id`.
The event's `operation`, `model` and `provider` match the GenAI inference
attributes. `conversation_compacted` is true when the runtime can prove
the projection was compacted. An unproven case has a nil event value and
no span attribute. The labels are bounded to 256 bytes and invalid
values map to `"other"`. Logical request events use the same rule for their
`model` metadata. The built-in series use fixed tags for stream mode,
source, outcome and usage coverage or quality. A host that groups by model
can project its configured labels through an allowlist in its reporter.

Elapsed time begins at dispatch and includes stream consumption and cleanup.
Both series use `:complete` for full counts, `:partial` for known subtotals
and `:unknown` without measured counts. `usage_quality` is nil when usage
is unknown. Read `cost_cents` for a full estimate or `cost_subtotal_cents`
for a known portion. An attempt carries estimates supplied by its adapter.
The logical request can use a host estimator. The dispatching process
emits the attempt events.
A worker killed before cleanup can leave a dispatch without a stop.

Size handlers by physical dispatches. Three dispatched leaves per logical
request deliver six attempt events. Two fixed counters use constant storage
as traffic grows. Read them from the reporting process at its own cadence.

```elixir
defmodule MyApp.AttemptCounts do
  @start [:exagent, :model, :attempt, :start]
  @stop [:exagent, :model, :attempt, :stop]

  def attach(id) do
    counts = :atomics.new(2, signed: false)
    :ok = :telemetry.attach_many(id, [@start, @stop], &__MODULE__.count/4, counts)
    counts
  end

  def count(@start, _, _, counts), do: :atomics.add(counts, 1, 1)
  def count(@stop, _, _, counts), do: :atomics.add(counts, 2, 1)

  def read(counts), do: %{starts: :atomics.get(counts, 1), stops: :atomics.get(counts, 2)}
end

id = make_ref()
counts = MyApp.AttemptCounts.attach(id)

try do
  {:ok, _} = ExAgent.run(ExAgent.new(model: "test"), "Count this dispatch")
  %{starts: 1, stops: 1} = MyApp.AttemptCounts.read(counts)
after
  :ok = :telemetry.detach(id)
end
```

## OpenTelemetry spans

ExAgent instruments operations with native Erlang/Elixir OpenTelemetry.
The application owns its SDK, sampler, resource, processors, exporter and
credentials. A tracing service is optional for the core, Server and Session.

ExAgent is the span producer for its executions. Its optional ReqLLM bridge
adds request metadata to existing model spans and preserves tracing for
standalone ReqLLM calls. Use one bridge to avoid duplicated generations.

For `[:exagent, :run, :start]` and `[:exagent, :job, :start]`, convert
`measurements.system_time` to UTC with `DateTime.from_unix!(value, :native)`.
Stop durations use the monotonic clock in native units. The `:exagent` job
events are for volatile `ExAgent.Jobs`. Their duration runs from admission
until the store processes completion. It includes task
startup, synchronous start handlers and time a terminal message spends in
the store's mailbox.

Measure durable worker attempts with `[:oban, :job, :stop]` and
`[:oban, :job, :exception]`. Convert `measurements.duration` with
`System.convert_time_unit(value, :native, :millisecond)`. An attempt can
snooze or deliver a notice for an already finished job. Read the confirmed
job outcome and notice state with `ExAgent.Jobs.Durable.status/2`.

A Telemetry collector can key its active attempts by
`metadata.telemetry_span_context`. Insert it on run start and remove it on
run stop or exception. Concurrent calls get distinct strings, including calls
with the same agent name and caller-supplied `run_id`. Resume also creates a
new context. Keep this per-attempt value out of metric labels.

For per-tool latency, include only `:tool_call_finished` events or
`[:exagent, :tool, :stop]` measurements with `duration_measured: true` in the
event payload or telemetry metadata. When a worker exits before reporting its
duration, the elapsed time covers the whole batch and can include slower calls.

Candidate `Tool.CodeMode` steps add `program_call_ref`, `program_step`
(one-based) and `effect` to tool-stop telemetry. The corresponding tool
spans are children of the program's tool span and carry
`exagent.tool.program_call_ref`, `exagent.tool.program_step` and
`exagent.tool.effect` (`"read"` or `"write"`).

Telemetry metadata never carries prompts, messages, tool arguments or results.
Run events carry the lineage `run_id`, `root_run_id`, `parent_run_id` and
`attempt_id`, and tool stops carry `run_id` and the opaque `call_ref`.
Events, Runtime pending items and the OTel attribute `exagent.call_ref`
use that same invocation reference. Each model request
of the run gets its own references. Telemetry's `tool_name` is
the declared name or `"unknown_tool"`. The `reason` of
`[:exagent, :run, :exception]` and `[:exagent, :model, :request, :exception]` is
a bounded diagnostic such as `%{type: "output_validation_failed"}` or
`%{type: "request_error", provider: "openai", status: 429}`: a reason's own
strings, which can hold model output, stay in the run error. For per-request
latency and tokens, attach to `[:exagent, :model, :request, :stop]`: one stop
(or `:exception`) follows each admitted request, including output retries, and
its token measurements (`:input_tokens`, `:output_tokens`, `:cache_read_tokens`,
`:cache_write_tokens`, `:reasoning_tokens`) are present only for the dimensions
the provider reported. Treat a missing measurement as unknown, never as zero.
A provider's incomplete terminal (`finish_reason` `:length`, `:content_filter`
and so on) is a stop with its tokens; the run still fails with
`{:incomplete_response, finish}`. `ExAgent.Telemetry` lists every event.

## 1. Application setup

Add these dependencies when your application needs native OTLP tracing:

```elixir
{:opentelemetry_api, "~> 1.5.0"},
{:opentelemetry, "~> 1.7.0"},
{:opentelemetry_exporter, "~> 1.11.0"}
```

The SDK/exporter belong to the application. API availability alone is a no-op
tracer without a running SDK. Configure the route before starting the SDK.

This direct HTTP configuration illustrates exporter options. Direct native HTTP
has an exporter lifecycle limitation: timeouts/shutdown can retain HTTP profiles,
atoms or active sockets. For bounded ownership use the
[isolated VM](recipes/otlp-isolated-transport.md) or
[Collector](recipes/otlp-collector-transport.md) route.

```elixir
import Config

config :opentelemetry,
  processors: [
    {ExAgent.Observability.BoundedProcessor,
     %{
       name: :exagent_export,
       exporter: {:opentelemetry_exporter, %{}},
       max_queue_size: 2048,
       max_export_batch_size: 256,
       scheduled_delay_ms: 1000,
       exporting_timeout_ms: 2000,
       shutdown_timeout_ms: 1000
     }}
  ]

config :opentelemetry_exporter,
  otlp_protocol: :http_protobuf,
  otlp_traces_endpoint: System.fetch_env!("OTEL_EXPORTER_OTLP_TRACES_ENDPOINT")
```

These capacities are configuration examples, not latency or throughput guarantees.
Use the full signal-specific traces URL. `otlp_endpoint` appends `/v1/traces`;
`otlp_traces_endpoint` preserves its complete path.

Supply authentication through `OTEL_EXPORTER_OTLP_TRACES_HEADERS`, using
comma-separated `header=value` pairs, or trusted `otlp_traces_headers` configuration.
Set `OTEL_SERVICE_NAME` and resource attributes for your application.

Keep credentials out of `processors:` bootstrap arguments: OTP supervisor
reports can retain and print those arguments. The example's exporter map is
empty so its implementation resolves credentials from its own configuration.
Custom exporters should resolve secrets inside initialization too.

An existing OTel application integrates this route with its current provider;
ExAgent does not replace that provider or install a processor automatically.
The processor sees every recording span routed through the provider.
For a named provider, supply an explicit `tracer:` to
`ExAgent.Observability.OpenTelemetry.new/1` and a matching processor `resource:`.
Avoid configuring both `span_processor:` and `processors:`. SDK 1.7 can
short-circuit later processors when one drops: put dropping processors last
and check your intended fan-out.

## 2. Enable instrumentation

```elixir
alias ExAgent.Observability.OpenTelemetry

tracing = OpenTelemetry.new()
agent = ExAgent.new(model: model, observability: tracing)
{:ok, result} = ExAgent.run(agent, "A request")
```

`model` is your configured application model. Supply `observability:` on a run
or Server/Session when that scope needs instrumentation. Spans cover runs,
model requests, tools, delegation, compaction and checkpoints. Server owns a run
span through its checkpoint; it does not create a conversation-lifetime span
or one span per token. Model spans end before after-request hooks and tool IO.

The default tracer resolves the live provider for each span. If you pass a
`tracer:` handle explicitly, replace it when recreating its provider.

### Reasoning prefix resets

`[:exagent, :model, :reasoning_prefix, :reset]` measures `dropped_blocks`.
Metadata includes the model, provider and the reason atoms below. In a run,
`run_id` and `model_request_id` identify the logical request. A request can
report both a loss caused by a capability and a loss at a Fallback leaf.

| Reason | What changed |
|---|---|
| `:system_changed` | Top-level Claude instructions. Earlier Responses instructions are checked as input history. |
| `:tools_changed` | Ordered tool declarations, including the tool schemas. |
| `:output_format_changed` | Native output format. |
| `:history_changed` | Earlier model-facing messages. |
| `:reasoning_chain_changed` | The reasoning no longer forms the original consecutive chain. |
| `:unverified_history` | ExAgent lacks the saved fingerprint for that reasoning. |
| `:unreplayable_reasoning` | The required opaque signature or ciphertext is missing. |
| `:projection_removed` | A capability removed reasoning from the model projection. |
| `:foreign_history` | The selected ReqLLM model projects the turn as portable history. |
| `:provider_prefix_mismatch` | Responses reported a prefix drop in its terminal metadata. |

Fingerprints, item IDs and signed content stay out of the event. Preflight
and cassette replay do not emit adapter reset events.

### Fallback requests and provider attempts

An admitted Fallback request has an internal `exagent.model_request` span
under its run. Each leaf that enters observation, including a retry, has
its own client `chat {model}` span. The request ID is shared by the parent
and its leaves. Count dispatched attempts by filtering for the boolean
`exagent.attempt.dispatched=true`. It becomes true on entry to the model
callback. It remains false if a redactor consumes the remaining deadline.
A dispatched span identifies its provider and model, and carries its own
response metadata, reported usage and quality when available.
Preflight skips, quota refusals and fixture replays produce no attempt span.
With content enabled, each attempt uses the same redactor and limits for
its input and output. A direct model call uses one client span for the live
call. Replay uses an internal `exagent.model_request` span for both direct
and Fallback models.

Use `exagent.usage.*` and the estimated cost on the internal span for the
logical request totals. Use `gen_ai.usage.*` on the client spans for provider
usage. The related spans report overlapping evidence. A missing provider
counter is omitted, and a subtotal retains its partial availability. The
run still counts one admitted request. The hierarchy follows each C7 run
attempt, including a resumed run with a link to its pause.

### ReqLLM and one owner for request spans

After SDK configuration, attach the integrated bridge once at application startup:

```elixir
:ok = ExAgent.Observability.ReqLLM.attach()
```

It uses ReqLLM's public adapter and mapping. During an ExAgent request it
adds bounded request/response IDs (`gen_ai.response.id` comes only from this
bridge), model, server address/port, max tokens,
stream flag and first-chunk time to the existing model span. It does not create
another generation or overwrite ExAgent status, accounting, cost or content.
For Fallback that span belongs to the active leaf. The logical parent carries
the execution ledger totals.
Standalone ReqLLM calls keep their own spans and child callbacks. The
integrated bridge applies the current cache-write key and provider labels.

`exagent.req_llm.request_id` identifies the upstream interaction.
`gen_ai.response.time_to_first_chunk` is in seconds. Invalid or unknown values
are omitted. Raw ReqLLM payload capture stays disabled for this adapter even
when enabled globally; ExAgent content uses its own redactor.

Replace a separate `ReqLLM.OpenTelemetry.attach/1,2` with the integrated attach.
A foreign bridge is rejected without detaching it. Observed ReqLLM model calls
fail with `{:observability_conflict, :req_llm_bridge}` before provider IO when
an incompatible bridge is active. Third-party instrumentation and concurrent
handler reconfiguration require application coordination.

### Optional metrics

Add `opentelemetry_api_experimental ~> 0.6.0` and
`opentelemetry_experimental ~> 0.6.0`. Configure that SDK's `:readers` and start it
before enabling measurements. Enable native ExAgent histograms as part of
the tracing configuration.

```elixir
tracing =
  ExAgent.Observability.OpenTelemetry.new(
    metrics: [models: ["my-fixed-model"], agents: ["my-workflow"], tools: ["lookup"]]
  )
```

Each allowlist accepts up to 32 unique names and defaults to empty.
Unlisted models map to `"other"`. Unlisted agent and tool names are omitted.

```elixir
:ok = ExAgent.Observability.ReqLLM.attach(metrics: [models: ["my-fixed-model"]])
```

The bridge takes a separate allowlist of 1–32 model names. Both settings
default to off. The native meter is `:exagent`. It emits
`gen_ai.invoke_agent.duration` for agents and workflows and
`gen_ai.execute_tool.duration` for tool executions. It measures dispatched
inference in `gen_ai.client.inference.duration` and uses
`gen_ai.client.inference.operation.input_tokens` and
`gen_ai.client.inference.operation.output_tokens` for available totals.
Duration uses seconds and counts include failed dispatches. Tokens use
`{token}` and preserve accounting quality. Partial or unknown dimensions
stay absent from operation token histograms. Use attempt Telemetry for
known partial subtotals. IDs, endpoints, response model names and content
stay out of metric labels.

The `:exagent_req_llm` meter measures ReqLLM requests outside the native
metrics path. The bridge adds
`gen_ai.client.inference.time_to_first_chunk` for streamed requests with
a chunk. ReqLLM 1.31 estimates average time per output token, recorded as
`exagent.req_llm.stream.estimated_seconds_per_output_token`. The tagged
per-chunk histogram requires individual chunk intervals.

### Embedding and rerank requests

`Embeddings` emits `[:exagent, :embeddings, :request, :start | :stop]`
for each admitted dispatch. Stop includes duration, outcome, usage and cost
coverage, and available token or rerank search unit measurements. Join the
event's `telemetry_span_context` to the span's `exagent.request_id`.

Embedding client spans use `embeddings {gen_ai.request.model}`. Native
metrics use `gen_ai.client.embeddings.duration` and
`gen_ai.client.embeddings.operation.input_tokens`. A missing input count
leaves the token histogram untouched. The bridge uses the same series for
stock-only calls. Rerank has a client span named
`exagent.rerank {gen_ai.request.model}`. The spans carry bounded metadata
without the text, vectors, documents or scores. [GenAI v0.1.0 embeddings](https://github.com/open-telemetry/semantic-conventions-genai/blob/v0.1.0/docs/gen-ai/client-embeddings.md)

The application owns views, aggregation, reader/exporter and their lifecycle.
Choose a metric-capable destination separately from Langfuse/Opik trace ingestion.
An absent or stopped metric SDK drops measurements. No instrument cache survives
SDK restart. The native input/output histograms can record evidenced zeros.
The stock metric callback lacks availability evidence for normalized zeros.

### Media requests

`Media` emits `[:exagent, :media, :request, :start]` after admission.
`:stop` reports the returned outcome and duration in native time units.
Join the event's `telemetry_span_context` to `exagent.request_id` on the
`exagent.media.{operation} {gen_ai.request.model}` client span. Tools
inherit tracing from the run. A cancelled owner closes its native span
through the span watcher.

Stop events measure available tokens and media units and carry
`usage_units` with each unit's availability and quality. Span attributes
under `exagent.usage` carry the same media unit evidence. An unavailable
quantity has no numeric measurement. The estimate and its coverage
appear separately in `cost_status`, `cost_quality` and `cost_cents` on
Telemetry and under `exagent.cost` on the span. These signals exclude
prompts, transcripts, media bytes, result URLs, credentials and provider
error bodies.

### Tracking maintenance

ReqLLM keeps in-flight tracking entries. A worker dying without a terminal event
can leave one behind. Optionally supervise this child after bridge configuration:

```elixir
{ExAgent.Observability.ReqLLM.Maintenance,
 ttl_ms: 120_000, interval_ms: 30_000}
```

The TTL must exceed every permitted live request, including standalone calls,
streams and retries. Bound indefinite requests before choosing a finite TTL.
Cleanup is age-based, so a shorter TTL can remove active tracking and lose
terminal diagnostics. The worker neither changes deadlines nor starts an SDK.

The worker validates options before startup and raises `ArgumentError` for
invalid configuration. It registers under its module by default. Pass a local
atom as `:name` to use a different registration. Supply distinct child IDs
with `Supervisor.child_spec/2` for workers under the same supervisor.

Read the default worker's counters with `ExAgent.Observability.ReqLLM.Maintenance.stats/0`.
Applications with an existing maintenance job can call
`ExAgent.Observability.ReqLLM.prune_stale_spans(ttl_ms)` instead.
Pruning removes tracking entries; ExAgent's watcher closes its own span separately.
`detach/0` removes this bridge's handler/entries. Periodic scanning does not impose
a hard bound on upstream table size or request admission.

### Application-owned process boundaries

Capture before dispatch and attach in the receiving process:

```elixir
context = OpenTelemetry.capture_context()

Task.async(fn ->
  OpenTelemetry.with_context(context, fn ->
    ExAgent.run(agent, "Another request")
  end)
end)
```

ExAgent propagates context across its tools, child runs and runtime requests.
Server queues capture at admission; lazy streams capture at enumeration unless
an explicit `trace_context:` is supplied. Handles contain bounded span context
and instrumentation settings, not arbitrary baggage. They are live runtime values,
not snapshot data. Attachment restores the previous trace and owned Logger keys.

MCP can pass W3C Trace Context to a peer and join the client and server spans
across the transport. The MCP endpoint can accept remote parents for selected
authenticated actors. [MCP tracing setup](mcp.md#trace-mcp-requests)

### Durable attempts

A confirmed pause closes the attempt span with `exagent.status=paused` and no
OTel error. Resume creates another attempt under the same `run_id` and `record_id`.
Use `attempt_id` to distinguish them. Lifetime request/tool totals are cumulative
snapshots: do not add snapshots across resume or add parent totals to children.

The host Telemetry event `[:exagent, :run, :stop]` follows both a confirmed
approval pause (`metadata.status == :paused`) and successful completion
(`:succeeded`). Its duration covers that attempt. To count successful runs
or aggregate their final usage and steps, filter stops on `:succeeded`.
For example, if the pause reports three input tokens and the resumed run
finishes with six, the run consumed six in total. A failure to persist the
pause emits `[:exagent, :run, :exception]`.

Validated continuation references expose only version, IDs, revision and optional
attempt ID. Actors, decision tokens, stored records and payloads are not exported.

### Link paused and resumed attempts

Enable the option on the host that pauses the run and on the worker that resumes it.

```elixir
tracing = ExAgent.Observability.OpenTelemetry.new(link_continuations: true)
agent = ExAgent.new(model: model, observability: tracing)
```

Pass the configuration as `observability: tracing` on the agent or the run.
For a Server use its instrumentation configuration or the options on the
individual chat and resume calls. For Composition and Flow use the workflow's
top-level `observability:` option.

The pause transition stores the recording attempt's trace ID and span ID as
fixed-width, lowercase hexadecimal strings. The journal retains one pair until
the next claim, cancellation or expiry. The resumed attempt creates one OTel
Link pointing to that span. Its parent comes from the current caller or the
supplied `trace_context:`. Descendant spans follow the resumed attempt.
[OpenTelemetry trace links](https://opentelemetry.io/docs/specs/otel/trace/api/#link)

The option defaults to `false`. Older checkpoints, pauses without a recording span
and pauses at the checkpoint limit can resume using the logical `run_id` for
correlation. A link may point to a span the exporter dropped. MCP propagation
and Eval correlation use the active tracing context of their operations.

## 3. Privacy before export

Prompts, responses and tool arguments/results are off by default. ExAgent exports
bounded IDs, status and usage rather than live model/dependency configuration,
arbitrary exception messages, stacks or provider bodies.

Opt-in capture requires an explicit redactor. It receives one field at a time,
already in the GenAI message schema, and returns the same kind of data:

```elixir
withhold = fn
  %{"type" => "text"} = part -> %{part | "content" => "[content withheld]"}
  %{"type" => "tool_call"} = part -> Map.put(part, "arguments", "[content withheld]")
  %{"type" => "tool_call_response"} = part -> %{part | "response" => "[content withheld]"}
end

tracing = OpenTelemetry.new(
  content: true,
  redact: fn
    :system_instructions, parts ->
      {:ok, Enum.map(parts, withhold)}

    field, messages when field in [:input_messages, :output_messages] ->
      {:ok, Enum.map(messages, &Map.update!(&1, "parts", fn parts -> Enum.map(parts, withhold) end))}

    _tool_field, _value ->
      {:ok, "[content withheld]"}
  end,
  max_content_bytes: 4096,
  max_content_input_bytes: 65_536
)
```

| Field | Attribute | Data |
| --- | --- | --- |
| `:system_instructions` | `exagent.content.system_instructions` | a list of parts |
| `:input_messages` | `exagent.content.input_messages` | run prompt on `invoke_agent` or sent projection on `chat` |
| `:output_messages` | `exagent.content.output_messages` | response on `chat` or final output on `invoke_agent` |
| `:tool_arguments` | `exagent.content.tool_arguments` | the call's JSON arguments |
| `:tool_result` | `exagent.content.tool_result` | the visible JSON result of a successful call |

GenAI v0.1.0 requires structured values for its content attributes. The
current Erlang span API limits attributes to scalars and homogeneous arrays.
The opt-in redacted JSON uses ExAgent's namespace. Withheld tool returns
keep their effect status and `exagent.tool.content_withheld=true`.

A message is `%{"role" => role, "parts" => parts}` and a part is
`%{"type" => "text", "content" => text}`,
`%{"type" => "tool_call", "id" => id, "name" => name, "arguments" => args}` or
`%{"type" => "tool_call_response", "id" => id, "response" => value}`. Hidden
reasoning is never included. The redactor returns `{:ok, data}` or `:drop`, and
the data is exported as a JSON string. Oversized input is dropped before calling
it. Output outside the schema, JSON over `max_content_bytes` (up to three fields
fit per span) or a callback failure drops the whole field before creating SDK
attributes and emits `content_dropped`. No unredacted prefix is exported. Keep
synchronous redactors fast; they are trusted callbacks, not sandboxed workers.

Only bounded plain data is admitted. Structs, including Ecto output, and opaque
values are dropped before redaction. Enabling content does not automatically
serialize custom types. Backend masking happens after transport and is not this
privacy boundary. Exporters and their logs have independent privacy contracts.

### MCP credentials and Finch telemetry

Finch subscribers receive the request struct on `[:finch, :request, phase]`
and the corresponding queue, send and recv events. The struct includes
static authorization and custom request headers. The recv stop event
includes response headers and trailers. The request stop result contains an
opaque reference to the exchange's accumulator. Select the fields you
export, such as status and duration. Use MCP's `:headers_provider` with
Mint directly for credentials so Finch never receives them.
[Rotate credentials](mcp.md#rotate-http-credentials)

### ReqLLM logs and native telemetry

Verified with ReqLLM 1.31.0, a streaming HTTP failure can write the response
body and headers to the application's Logger. ExAgent's trace redactor applies
only to its own spans. To exclude these messages at one destination, add a
filter for the streaming failure module to that destination's existing OTP
Logger handler during application startup. Other handlers retain their own
settings.
[OTP Logger handler filters](https://www.erlang.org/doc/apps/kernel/logger.html#add_handler_filter/3)

```elixir
drop_req_llm_failure = fn
  %{meta: %{mfa: {ReqLLM.Streaming.Failure, _, _}}}, _ -> :stop
  _, _ -> :ignore
end

# Replace :external_logs with your registered handler ID.
:ok = :logger.add_handler_filter(:external_logs, :drop_req_llm_failure,
  {drop_req_llm_failure, nil})
```

For all handlers in the VM, the host can call
`Logger.put_module_level(ReqLLM.Streaming.Failure, :error)` to suppress the
HTTP failure warnings. Use `:none` to suppress that module's error logs as
well, including transport diagnostics. Enabling `config :req_llm, debug: true`
or `REQ_LLM_DEBUG=1` can log accumulated stream content. Keep debug off in
production. [Elixir Logger module levels](https://logger.hexdocs.pm/1.18/Logger.html#put_module_level/2)

ExAgent requests `telemetry: [payloads: :none]` from ReqLLM. This omits
`request_payload` and `response_payload`. The native
`[:req_llm, :request, :exception]` event still contains the upstream error in
`metadata.error`, including the body and headers in the verified HTTP failures.
For custom handlers, select fields such as `http_status` and `finish_reason`
before export. The integrated bridge uses bounded diagnostics on spans owned
by ExAgent. Each native subscriber controls what it exports.

## 4. Usage and cost

The `exagent.gen_ai.v3` profile selects conventions from the tagged GenAI
release. Spans report the commit in `exagent.gen_ai.revision`.
[GenAI v0.1.0](https://github.com/open-telemetry/semantic-conventions-genai/releases/tag/v0.1.0)

| Span | Operation |
|---|---|
| `invoke_agent {agent}` | Run or leaf run. |
| `invoke_workflow {name}` | Flow or Composition, using its definition ID for `gen_ai.agent.name`. |
| `chat {model}` | Model client call. Known compacted projections carry `gen_ai.conversation.compacted=true`. |
| `execute_tool {tool}` | Function or output tool. Correlate with `exagent.call_ref`. |
| `plan {agent}` | Validation and update of the explicit `write_todos` checklist. |
| `search_memory`, `create_memory`, `upsert_memory`, `update_memory`, `delete_memory` | Memory tool and preload operations. A known file count is `gen_ai.memory.record.count`. |

The plan tool receives a checklist from an ordinary inference request. Its
span covers that local update. Memory spans carry operation metadata. For a
preload, the count is the number of files read before applying the prompt
budget. Memory scopes and paths stay private. Delegation, compactor work and
checkpoints have internal diagnostic spans under `exagent.*`. Restored
projections without compaction evidence omit the indicator.

Model spans carry `gen_ai.usage.input_tokens`, `output_tokens`,
`cache_read.input_tokens`, `cache_write.input_tokens` and
`reasoning.output_tokens` only for the dimensions the provider reported.
Set `OpenTelemetry.new(service_tier: true)` to opt in to the draft
`gen_ai.response.service_tier` attribute on a model span when the returned
tier is known. The pinned GenAI profile keeps the attribute off by default.

- `gen_ai.usage.*` describes client requests. For Fallback,
  `exagent.usage.*` on the internal request span is the aggregate across its
  attempts. On a run span it is the inclusive subtree aggregate.
- Input/cache/reasoning dimensions follow declared semantics. The ReqLLM tool
  profiles declare them: Chat, OpenRouter and Responses input includes cached
  tokens; Anthropic input excludes them, and its `gen_ai.usage.input_tokens`
  adds the reported cache read and write counts (absent if either is unknown).
  Unknown input semantics (`:text_v1`, custom models) omit the GenAI total and
  retain the reported value separately.
- ReqLLM numbers retain normalized quality and unknown provider presence. Stock
  ReqLLM fills omitted counters with zero, so ExAgent counts a dimension only
  with evidence: ReqLLM's `usage_reported` flag (input and output everywhere,
  cache on Anthropic) or a positive cache count. Reasoning needs the provider's
  detail (Responses `output_tokens_details.reasoning_tokens`); Anthropic reports
  none. A zero without evidence is unavailable; output does not add a reasoning
  subset.
- Estimated cents reuse execution accounting without another pricing call.
  Availability and known-subtotal fields distinguish complete from partial cost.
  A price computed while a billed dimension is unknown is partial: for example,
  an OpenAI response without cache evidence has `exagent.cost.known_subtotal_cents`
  but no `exagent.cost.cents`. A provider-reported charge (OpenRouter) stays complete.
- Abort or worker loss cannot reconstruct missing usage. Synthesized Server
  failures mark the retained accounting partial/unknown instead of claiming a total.

Sampled or lossy spans are not a durable billing ledger. Host request/tool counts
measure admissions rather than completed effects; invoice data belongs to the
application/provider integration.

## 5. Bounded export and diagnostics

`BoundedProcessor` has finite queued-plus-in-flight slots, a bounded batch and one
export worker. The run does not wait for its network IO. Saturation drops rather
than accumulating indefinitely. Slot count is not a byte bound on arbitrary
application attributes or exporter allocations. Ordering is not guaranteed FIFO.

An exporter failure/timeout drops the batch without implicit retry.
`max_exporter_restarts: n` limits replacements per processor instance;
`:infinity` is the default. Zero permits the initial worker only. Exhaustion
keeps the processor alive as `:unavailable`, discards queued spans and drops
admission. Application restart resets the budget; it does not repair HTTP cleanup.

`BoundedProcessor.stats(:exagent_export)` exposes local scalar counters.
`accepted` counts enqueue admission and `exported` counts successful callbacks.
Neither guarantees durable destination ingestion. Stock HTTP can ignore
`partial_success`; query the destination and consume loss diagnostics separately.

`force_flush/1` requests asynchronous export; it is not a delivery acknowledgement.
`BoundedProcessor.shutdown/2` accepts `:infinity` or a caller wait in
`0..4_294_967_295` milliseconds. An invalid wait leaves the running
processor and its buffered spans available.
`shutdown/1` returns final stats after discarding pending/in-flight work and bounded
cleanup; it does not drain. Flush and wait for an application-defined barrier when
needed, then remove the route through the application's SDK/supervision lifecycle.
Counters reset on restart. Slow custom processors, samplers or callbacks can
still block their own callers.

Size `max_queue_size` for the spans that can finish while the exporter is
stalled, plus spans already queued or in flight. Count one span per run, one
internal span per Fallback request and one client span per dispatched
leaf, including retries. Add tool, checkpoint and other spans routed to
the same processor. Exercise a representative burst with the host's
sampler enabled and inspect `retained` and `dropped_queue_full`.

| Offline burst, 200 runs with one Fallback request each | Completed spans |
|---|---:|
| One physical attempt per run | 600 |
| Three physical attempts per run | 1,000 |

With three attempts and all traces sampled, the probe dropped zero spans.
Per run it measured 29.1 kB of extra VM memory at the model barrier versus
tracing disabled, 14.8 kB of ETS with the completed spans buffered and
7.21 kB exported in external term format. A parent-based sampler with a
50% root ratio retained 480–510 spans across three repeats of the burst.

## 6. Send traces to Langfuse or Opik

Use OTLP HTTP/protobuf and your deployment's full traces endpoint. Keep
credentials in exporter configuration and out of spans or bootstrap arguments.

| Destination | Cloud traces endpoint | Authentication headers |
|---|---|---|
| Langfuse EU | `https://cloud.langfuse.com/api/public/otel/v1/traces` | `Authorization=Basic <base64(public_key:secret_key)>`, `x-langfuse-ingestion-version=4` |
| Opik | `https://www.comet.com/opik/api/v1/private/otel/v1/traces` | `Authorization=<api-key>`, `projectName=<project>`, `Comet-Workspace=<workspace>` |

Use your region or self-hosted URL when applicable. The header names and endpoint
requirements come from [Langfuse OTLP](https://langfuse.com/integrations/native/opentelemetry)
and [Opik OTLP](https://www.comet.com/docs/opik/integrations/opentelemetry).
These are traces endpoints; configure a separate destination for metrics.

### Opik attribute presentation

Opik places unrecognized attributes in input and does not display resource
attributes as ordinary span metadata. To preserve diagnostics in metadata while
leaving content disabled, apply an application-owned projection of the public
OTLP map. This example preserves scalar types, identities, status and timestamps:

```elixir
defmodule MyApp.OpikProjection do
  @model_keys ~w(gen_ai.operation.name gen_ai.provider.name gen_ai.request.model
                 gen_ai.usage.input_tokens gen_ai.usage.output_tokens)

  def project(%{resource_spans: resources} = request) do
    resources = for resource <- resources do
      scopes = for scope <- resource.scope_spans do
        spans = for span <- scope.spans do
          native = span.attributes
          diagnostic = Enum.map(native, &prefix(&1, "opik.metadata."))
          resource_metadata = Enum.map(resource.resource.attributes,
            &prefix(&1, "opik.metadata.resource."))

          model = Enum.any?(native, &(&1.key == "exagent.operation" and
            &1.value == %{value: {:string_value, "model"}}))
          semantic = if model, do: Enum.filter(native, &(&1.key in @model_keys)), else: []
          attributes = diagnostic ++ resource_metadata ++ semantic
          true = length(attributes) <= 64
          %{span | attributes: attributes}
        end
        %{scope | spans: spans}
      end
      %{resource | scope_spans: scopes}
    end
    %{request | resource_spans: resources}
  end

  defp prefix(attribute, prefix), do: %{attribute | key: prefix <> attribute.key}
end
```

Compile this module in your application. Set `request_profile: MyApp.OpikProjection`
in the trusted configuration of the isolated **gRPC** exporter and route its output
through the [Collector HTTP bridge](recipes/otlp-collector-transport.md)
to Opik's endpoint. The direct stock HTTP exporter has no `request_profile` option.
This projection is for the converter interface described in the
[isolated transport guide](recipes/otlp-isolated-transport.md).
The 64-attribute bound rejects excessive expansion instead of silently losing data.
The model fields populate inference usage; other operations remain general spans.
No fake arguments or results are added to force a backend type.

With content off, Langfuse and the projected Opik route can show Input `null` or
Output `undefined`; an empty preview is not a missing trace.
Inspect the hierarchy and attributes for run/request IDs, terminal status,
accounting quality and partial progress. A recovered execution retains the
earlier failed attempt in the trace; success does not erase its error history.
Further destination-specific labels require trusted application mappings according
to the backend's attribute contract, without exporting private content.

## 7. Verify your application's route

First exercise tracing with TestModel and an in-memory exporter. Then check the
actual destination's hierarchy, errors, generation usage and permitted content.
Verify cancellation, pause/resume and checkpoint retry when your application uses
them. A successful HTTP response alone cannot establish how a backend retained
or displayed every span.

The local example exports traces in memory using TestModel. From the
ExAgent checkout, run

```bash
EXAGENT_OFFLINE=1 MIX_ENV=test mix run examples/observability.exs
```

From a consumer with the Hex dependency and the optional
`:opentelemetry_api` and `:opentelemetry` dependencies, run

```bash
EXAGENT_OFFLINE=1 MIX_ENV=test mix run deps/exagent/examples/observability.exs
```

Its optional `--bench` measures synthetic framework instrumentation overhead,
not model latency or a production SLO. Prompts, evaluations, datasets and
historical backend data remain application/service concerns.
