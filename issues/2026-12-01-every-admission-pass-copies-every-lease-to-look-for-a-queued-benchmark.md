# Every admission pass copies every lease row, per queued request, to look for a queued benchmark

| Field | Value |
| --- | --- |
| Status | Open |
| Observed in | `runquota` @ `d436958` (`agents` tip, code read); profiled with an installed release `runquotad` 0.1.3 on a 32-CPU Linux 6.18 host, 2026-12-01 |
| Area | `earliestQueuedBenchmarkId`, `benchmarkGateAllows` and `waitingDiagnostic` in `libs/runquota_daemon/src/runquota_daemon.nim`, called from `tryPromoteQueued` / `grantNextDecisions` |
| Expectation | the daemon's per-launch CPU counts against the measurement overhead budget its gate judges (`benchmarks/lib/runquota_overhead_gate.nim`); an admission pass should not cost time in proportion to queued × live leases, with a full copy of each lease row |
| Kind | performance defect |
| Severity | medium |
| Source | found while locating the observation store's capture cost, 2026-12-01 |

## Observed

A private `runquotad` with every measurement off (`--measurement all=off`,
`--cpu-milli 4000`) serving 64 concurrent `runquota run --width 1 --adapter
none -- sh -c '<150 000-turn loop>'` launches (the overhead gate's `run-64`
work) spends about 0.67 s of CPU per round of 64 launches (65-69 ticks at
100 Hz over four rounds), about 10 ms per lease. Rebuilt in release from
`agents` @ `d436958`, where `earliestQueuedBenchmarkId` is unchanged, the
same work costs about 0.62 s per round (50-68 ticks over 24 rounds). `perf record -g` on the
capture-on daemon over 16 rounds attributes about 80% of its CPU to
`tryPromoteQueued` → `grantNextDecisions`, and 34% to
`earliestQueuedBenchmarkId` alone, almost all of that in `eqcopy` /
`nimAsgnStrV2` / `rawAlloc`.

`earliestQueuedBenchmarkId` iterates `daemon.leases.pairs`, which yields each
`LeaseRow` BY VALUE, so every call copies every lease with its strings. It is
called from `benchmarkGateAllows` for each queued request a pass considers,
and again from `waitingDiagnostic`, so a pass over Q queued requests with L
leases copies about 2 × Q × L rows, all to find out whether a benchmark lease
is queued, which in an ordinary build it never is.

## Why it matters

- It is most of the daemon's cost per launch in a wide build, with nothing
  measured.
- Both arms of the overhead gate pay it, so it does not fail a measurement,
  but it is daemon CPU whose variance lands in every gate run's interval.

## Suggested direction

Keep a count of queued benchmark leases (as `activeBenchmarkCount` does for
active ones) and return 0 without a walk when it is zero; where a walk is
needed, iterate without copying the rows. A test that counts the work, not
the time: for example, a pass over N queued ordinary requests performs no
lease-row copy.
