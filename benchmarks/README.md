# Benchmarks and binary size


Startup latency benchmarks live in `benchmarks/` and run as the `bench` job of `ci.yml` on pull requests that select the full CI pipeline.

```bash
./benchmarks/startup.sh            # full run (100 iterations, builds ReleaseSafe, needs hyperfine)
./benchmarks/startup.sh --quick    # quick run (20 iterations)
```

The job builds a ReleaseSafe binary, measures the startup path plus `help`, `status --json`, `doctor --json`, and `sessions --json` with hyperfine, and enforces per-command latency budgets. A pull request that exceeds a budget fails the check. Budgets are absolute, so no baseline from `main` is needed and none is stored.

The startup benchmark uses `FIBER_BENCH=1`, an environment variable that runs through arg parsing and CLI dispatch, then exits before TTY initialization. This lives in `src/core/app/app_entry_runtime.zig`.

Current raw wall-clock contract:

* Linux CI: 2ms for every command
* Non-Linux local runs: informational raw means

The Linux CI runner is the authoritative product budget. Local macOS process
and dynamic-loader floors vary enough to exceed 2ms independently of fiber, so
local runs report raw means without assigning a substitute product budget. The
process baseline is diagnostic only and is never subtracted.

When adding features, consider their impact on startup latency. The `fiber help` path is the baseline cold-start benchmark.

## Peak resident memory

The same `bench` job measures peak RSS for the six heavy workloads from the
PGSO corpus and fails when one exceeds its budget:

| workload | macOS peak | Linux peak | budget |
| --- | ---: | ---: | ---: |
| file-index-100k | 18.36 MiB | 15.77 MiB | 40 MiB |
| ui-activity | 2.23 MiB | 13.52 MiB | 28 MiB |
| approval-transcript | 13.91 MiB | 13.50 MiB | 32 MiB |
| approval-diff | 4.31 MiB | 13.48 MiB | 28 MiB |
| approval-payload | 10.05 MiB | 13.52 MiB | 28 MiB |
| approval-combined | 16.77 MiB | 13.96 MiB | 40 MiB |

macOS peaks are arm64 ReleaseSafe medians across three runs (spread under
0.05 MiB per workload). Linux peaks are the single ubuntu-24.04 bench job
sample from this pull request's CI run. Every budget is at least 2x the
larger of the two peaks for its workload (lowest headroom is 2.07x on
ui-activity and approval-payload against Linux), so the gate that runs on
Linux is calibrated from Linux data. Linux peaks for the five smaller
workloads cluster near 13.5 MiB regardless of workload, which reads as an
allocator floor rather than workload-driven usage. The Linux sample is a
single run, so the 2x rule also absorbs runner variance; if later Linux runs
measure higher, recalibrate the budgets and this table from the new numbers.
Reproduce locally with:

```bash
python3 benchmarks/measure_memory.py                # builds benches, writes benchmarks/results/memory.json
python3 benchmarks/check_budgets.py --memory-only   # checks the memory gate without hyperfine results
```

`--memory-only` skips the latency gate, so the check passes on a machine
with only `memory.json` present. Without it, `check_budgets.py` also requires
hyperfine latency JSON and fails with no result files found.

Measurement uses `getrusage(RUSAGE_CHILDREN).ru_maxrss` from the Python
standard library, which reports bytes on macOS and kilobytes on Linux, so no
GNU time dependency is needed. Enforcement is Linux-only, matching the latency
gate: local runs report peaks as informational. The job summary lists the
per-workload table with budget and over/under delta columns, so a regression
shows the workload and its delta, not just the peak.

## Binary size observability

Every pull request that selects the full CI pipeline runs the `binary-size`
job of `ci.yml` across Linux
x86_64, Linux arm64, and macOS arm64. Each matrix job builds the pull
request merge commit and its base commit as stripped ReleaseSafe binaries on
the same native runner, then reports the exact byte and MiB delta plus ELF or
Mach-O section changes.

Each platform check is informational. An increase of at least 52,429 bytes
(0.050000 MiB) emits a warning and retains that platform's binaries for
investigation, but does not reject the pull request. Investigate notable
unexplained growth before changing the threshold. The full macOS arm64 PGSO
release qualification remains authoritative for the 7.800 MiB production
ceiling and performance gates.


## Session log efficiency

The `storage-bench` job measures what the session log costs per turn. It
exists because [#434](https://github.com/aakshintala/Fiber/issues/434)
rewrites the whole subsystem and needs a before-number taken against
unmodified code. See [#435](https://github.com/aakshintala/Fiber/issues/435).

**The job is selected by nothing.** It is listed in `SELECTABLE_JOBS` in
`scripts/ci_scope.py` but no path class marks it, so every pull request skips
it and `workflow_dispatch` runs it. The matrix takes about 15 minutes against
today's log, and gating pull requests on a subsystem about to be deleted buys
nothing. #434 wires the selection in once the matrix drops to roughly two
minutes. `test_storage_bench_is_dispatch_only` pins both halves.

To run only the storage measurement on a branch (a plain `workflow_dispatch`
still runs the full pipeline):

```bash
gh workflow run ci.yml --ref <branch> -f jobs=storage-bench
```

```bash
cd tests/e2e
bun storage-bench.ts generate --turns 1,9,31,63,120 --out /tmp/raw
bun storage-bench.ts measure --corpus <extracted> --tool-calls 9,159,429 --out results.json

python3 benchmarks/corpus.py pack --raw /tmp/raw     # refresh the fixtures
python3 benchmarks/corpus.py extract                 # unpack for a measure run
python3 benchmarks/corpus.py verify                  # digests only
python3 benchmarks/check_storage_budgets.py --summary
```

### The corpus

`benchmarks/corpus/` holds five session fixtures, one per turn count, as
`turns-<N>.tar.xz` plus `manifest.json`. Turn count is **user turns**, not a byte
size: 202 MiB is one long turn today and would be roughly 100,000 tool calls after
#434, so byte-sized fixtures would compare two unrelated session histories across
the rewrite.

The ladder is 1, 9, 31, 63 and 120 user turns, covering the p50 through the
observed maximum of interactive sessions with one headroom turn count. Fixtures are
generated by driving real turns through the fake Codex server, so the corpus is
whatever fiber actually wrote and the generator survives a format change.
Content sizes come from 1,766 real logs across `.claude`, `.pi`, `.codex`,
`.omp` and `.fiber`: user text 93 B at p50, assistant text 550 B, tool call
arguments 228 B, tool results 1,307 B, mixed 80/20 with the p90 of each.

All five fixtures are 464 KiB in the tree and 63.5 MiB extracted, compressing
70.9x to 166.1x with stdlib `lzma` at preset 6. `manifest.json` records
`storage_format` read from each fixture's own `authority.json`, so a stale
corpus fails loudly once #434 changes the format rather than producing a
quietly wrong number. Extraction verifies the sha256 first.

### Metrics

Each cell is one turn count resumed from a pristine copy, with one turn of
`tool_calls` driven on top. Tool-call counts 9, 159 and 429 are the p50, p90 and p99
of tool calls per user turn, measured from real sessions.

| metric | what it measures |
| --- | --- |
| `fsyncs` | durable syncs, counted at the call sites via `FIBER_TRACE_DURABLE` |
| `fsyncs_by_site` | the same count attributed by `@src()` call site |
| `state_rewrite_bytes` | durable-replace payload bytes **only**; log appends are excluded and appear in `log_growth_by_kind` |
| `fsync_ns` | wall time inside the sync calls |
| `log_growth_by_kind` | bytes this turn **added** to `events.jsonl`, per `kind` |
| `turn_ms` | wall time of the fiber process for the measured turn |
| `resume_ms` | spawn to first model request: startup **plus** session load, not an isolated log read |
| `rss_bytes` | peak RSS, sampled every 50 ms via `ps`; a spike between samples can be missed |

Two artifacts of the method, so nobody chases them as bugs. `resume_ms`
includes process startup, so it is a floor on what a user waits rather than a
pure parse number. And every measured cell carries a `workspace_rebound` line
because the fixture is copied into a fresh home, which a real resume in place
would not do.

Instrumentation is env-gated and off by default: `io_mod.syncFile` is exactly
`file.sync(getIo())` after one cached boolean check when `FIBER_TRACE_DURABLE`
is unset, so the latency benchmarks above stay clean.

### Baseline

Enforcement is Linux-only, matching the latency and memory gates above, so the
budget table in `check_storage_budgets.py` is keyed off the Linux dispatch run.
A metric with no budget is reported and never enforced. A breach names the
metric, turn count, tool-call count, measured value, budget and delta.

Linux x64 (`ubuntu-24.04`, commit `31b11328`), authoritative for budgets:

| turns | tool_calls | fsyncs | `state_rewrite_bytes` | log growth | turn | resume | RSS |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 1 | 9 | 703 | 187 KB | 242 KB | 0.4 s | 25 ms | 14 MiB |
| 120 | 9 | 703 | 9.0 MB | 243 KB | 0.7 s | 323 ms | 29 MiB |
| 1 | 429 | 28,527 | 56 MB | 412 MB | 32 s | 23 ms | 2.0 GiB |
| 120 | 429 | 28,527 | 294 MB | 412 MB | 33 s | 314 ms | 2.1 GiB |

macOS arm64 runs report the same fsync, replace, and log-growth numbers but
different wall time and RSS; they are informational only.

What the shape says:

* **Fsyncs track tool calls alone.** 703, 10,641 and 28,527 for 9, 159 and 429
  tool calls, identical at every turn count. About 66 per tool step. The previously cited
  figure was ~123 per turn, hand-measured once.
* **Fsync wall time is a large share of turn time on Linux, negligible on macOS.**
  Comparing the same 15 cells, fsync_ns as a fraction of turn wall time is:

  | tool_calls | Linux fsync share | macOS fsync share |
  | ---: | ---: | ---: |
  | 9 | 29–53% | 0.9–2.9% |
  | 159 | 35–39% | 0.7–0.8% |
  | 429 | 25–26% | 0.3–0.4% |

  The fsync reduction [#433](https://github.com/aakshintala/Fiber/issues/433)
  targets is aimed at a real cost on the platform that enforces budgets; a
  macOS-only measurement would have concluded the opposite.
* **Log growth per turn does not grow with session size.** 242 KB at 1 turn and
  243 KB at 120 turns for the same nine tool calls. Across turns the log grows
  linearly, 0.235 MiB per turn, flat to three digits from 1 to 120 turns.
* **Durable replaces do grow with session size.** The same nine-tool-call turn
  forces 187 KB on a one-turn session and 9.0 MB on a 120-turn one, 48x, because
  the accumulated state is rewritten. Summed over a session that is O(turns²) of
  bytes written, and it lands in `checkpoint.json` through a durable replace,
  not in the log as chunked frames. `state_replacement_chunk` appears 6 times
  across 371 real sessions.
* **A single long turn is the expensive case.** 429 tool calls writes 412 MB of log
  and peaks at about 2.0–2.1 GiB RSS on Linux (about 1.8–1.9 GiB on macOS), because
  the growing current-turn execution state is re-serialized on every step. Turn wall
  time is much higher on macOS than Linux for that workload (~170 s vs ~32 s); only
  the byte counts and fsync counts are platform-stable.
* **Resume grows with session size.** 25 ms to 314 ms on Linux across the ladder
  (macOS arm64 spans about 25–896 ms for the same cells; resume includes process
  startup, not an isolated log read).
