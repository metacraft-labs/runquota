# RunQuota Benchmarks

Run `just bench-quick` for the abbreviated repository benchmark suite or
`just bench` for the full suite. The repository suite measures real repository operations:
source enumeration, focused Nim checks, and static helper compiles.

Outputs:

- `bench-results/benchmark_results.json`
- `bench-results/report.html`

## The measurement overhead gate

`just bench-overhead-gate [CASE] [options]` asks whether RunQuota's
measurements (the observation store, the ambient sampler, the launching
client's tree sampling, and the measurements registered for later) slow a
build by more than 1%, in wall time or in CPU time. It runs the case with
every measurement off and with every implemented measurement on
(`--measure=NAME` for one alone), switched by `runquotad --measurement` and
`RUNQUOTA_MEASUREMENT` against a private daemon per arm, and repeats until the
95% interval of the difference is within ±0.5%. Both arms spell out every
switch, so neither depends on the compiled-in defaults. A measurement that
misses the budget is off by default and is turned back on by default only
after a run of this gate passes with it on; `capture` and `tree-sampling` are
off by default for that reason. The rule:

- rounds are paired and interleaved (off-on, on-off, ...); the unit is
  `ln(on / off)` per round, so a slow round is slow in both arms;
- the interval is Student's t on the mean of those log-ratios;
- **fail** as soon as a lower bound exceeds 1%; once both intervals are within
  ±0.5%, **pass** if both upper bounds are within 1%, **fail** otherwise;
- **inconclusive** if `--max-rounds` (200) or `--max-minutes` (90) runs out
  first. That is not a pass.

CPU time is the build process and everything it waited for (`wait4` rusage)
plus the arm's daemon's CPU, its own and its reaped `sqlite3` children's,
from the start of the run until the daemon has gone quiet after it, so work
the daemon finishes after the build has exited is counted too.

Cases:

| Case | Workload | Status |
|---|---|---|
| `reprobuild-64` (default) | `benchmarks/fixtures/reprobuild-64-actions`: 64 independent CPU-bound actions, Reprobuild in-process, against the arm's daemon | implemented; needs a `reprobuild` engine built against this checkout (`REPRO_ENGINE`, see `scripts/run-overhead-gate.sh`) |
| `run-64` | the same 64 actions, each started by its own `runquota run --width 1` and queued by the arm's daemon | implemented; the case for `--switch=cgroups` (below) |
| `fleet-ship` | `run-64`'s workload, with capture on in both arms and shipping to the fleet store in the ON arm only (below) | implemented, Linux and macOS; `scripts/run-overhead-gate.sh fleet-ship` |
| `cargo-jobserver` | a wide cargo test under `runquota jobserver`: 16 independent crates that use the standard library alone, built and tested from an empty target directory every round, cargo's jobs taken from the bridge's tokens (`--cpu-milli` / 1000 slots) | implemented, Linux and macOS; every round must show that cargo took its tokens from that jobserver and from nowhere else (below); `scripts/run-overhead-gate.sh cargo-jobserver` |
| `synthetic` | the gate's own instrument check: fixed CPU burns, with `--inject-percent` and a periodic `--disturbance-percent` | used by `tests/integration/t_overhead_gate_detects_overhead.nim` |

**cargo under the jobserver (`cargo-jobserver`).** The gate's own binary
is cargo's `RUSTC_WRAPPER` in both arms: it runs the real rustc and logs
when each real compile starts and ends. A round is a measurement only when
the bridge granted W >= 2 slots and served W - 1 tokens, every token came
back, every expected compile ran, and the compiles overlapped (at least 2
at once, so cargo took a token) without exceeding W (so it took job slots
from nowhere else). Otherwise the run ends with exit 5. Before the first
round, the same build with the jobserver removed from cargo's environment
and `-j 16` must show more than W compiles at once, or the case is refused
(exit 4): a witness that cannot see over-subscription would make the upper
bound vacuous. The wrapper does not sleep, so it adds no wall time that
would dilute the overhead. The test phase runs each test binary on one
thread (`RUST_TEST_THREADS=1`).

**The memory a tree needs (`memory-need`, Linux).** The launcher reads it
from the tree's own cgroup, and a measurement run otherwise places no tree,
so both arms would read nothing. With `memory-need` under test each arm gets
a cgroup root of its own and the cap mode `advisory`. Before the first round
each arm runs a probe that holds 64 MiB for a second, and on `run-64` one
unmeasured round too (on `reprobuild-64` only an unmeasured build), and the gate reads the daemons' rows back with the CLI:
the ON arm must have recorded a need and the OFF arm none, else the case is
unavailable (exit 4). `--measure=memory-need` needs `--baseline=capture`, and
`reprobuild-64` also `--cli=PATH`. Where the user has no delegated cgroup
subtree with the memory controller, or the gate itself runs in a limited
cgroup, the name alone is refused and `--measure=all` leaves it out, with an
entry in the report's `capabilities`. So does `all` on `reprobuild-64`:
Reprobuild's engine does not send the need yet. The default actions last about 0.3 s and see only the first
readings; `--action-turns=1500000` also covers the one a second.

**Shipping to the fleet store (`fleet-ship`).** The ship journal's appends
run in the daemon writer's transaction and the export runs in the daemon;
the `fleet-ship` measurement switch covers both. The case judges that
switch alone, on top of `capture` in both arms (the journal is kept only
where the store is): the ON arm's daemon runs with `fleet-ship=on` and a
host file whose `[fleet]` table names a loopback hub nothing listens on
(`http://127.0.0.1:9`) and your uid in `share-owners`, so the workload's
rows are journaled; the OFF arm's runs with `fleet-ship=off` and no
`[fleet]` table. While the ON arm's workload runs, a thread of the gate does
what the shipper costs the daemon, every `--fleet-ship-cadence` seconds
(30, the shipper's timer) of ON run time: `ExportSince`, `AckExport`, and
deleting the artifacts. The shipper's own compression and HTTP run at idle
priority in a process of its own and are not part of the comparison. The
cadence counts ON run time, not wall time, so an export never lands while
the OFF arm is being measured, where nobody would count it; an export in
flight when the ON workload exits is waited for and counted in that round.
Before the rounds each arm runs one probe action, the ON arm exports it, and
the gate refuses the run (exit 4) unless the ON daemon's fleet state (what
`runquota fleet status --json` prints) shows the journal on and that export
acknowledged and in an artifact, and the OFF daemon's shows no shipping.
`case_details.shipper` counts the wake-ups, exports, artifacts, rows and
bytes of the rounds; with the default cadence a run of a few dozen rounds
carries only a few exports, so the journal's appends are what most rounds
measure. A cost over the budget is a defect in shipping to record and fix,
not a reason to turn shipping off.

**Enforcement switches.** `--switch=qos` (macOS) judges the priority policy
the same way, the arms differing only by the client's `RUNQUOTA_QOS` (`off` /
`on`); `run-64` only. `--switch=cgroups` judges cgroup placement
instead of a measurement: the two arms run with the same measurement
switches and differ only by the launching client's `RUNQUOTA_CGROUP_ROOT`
(`off`, or a root the gate creates below your delegated cgroup subtree and
removes at the end). Only `run-64` can judge it: Reprobuild's actions are not
placed, so `reprobuild-64` refuses the switch. Before the rounds the gate
also times the migration alone (300 children each writing themselves into a
leaf's `cgroup.procs`) and reports it as `case_details.migration_probe`.

**Stopping a run.** The gate may be stopped at any point: `systemctl --user
stop` on its unit (SIGTERM), `kill`, or Ctrl-C (SIGINT). It ends the run in
flight (SIGTERM to its process group, SIGKILL to what is left five seconds
later), stops its daemons, removes its cgroup roots (`runquota-gate-<pid>*`
below your delegated subtree, ending anything still running in them) and its
scratch directory, prints `STOPPED: ...`, and ends by that signal. A gate killed
outright (SIGKILL) cannot clean up; the next gate run on the host removes the
empty roots of gates that no longer run, and says so on stderr.

`reprobuild-64` takes plain `--switch=memory-cap` on macOS and Linux, where
Reprobuild applies the cap to its own actions: the OFF arm's engine runs with
`RUNQUOTA_MEMORY_CAP=none`, the ON arm's with `4G`. That is not `run-64`'s
`1G`, because the cap applies to every action of the build, Reprobuild's own
included, and the interface extraction of the fixture's `repro.nim` peaks at
about 1 GiB. Every round the gate reads the cap the engine's build header says
its actions ran under (`their memory cap: ...`) and refuses the run unless the
OFF arm's is off and the ON arm's is `kill at 4G (RUNQUOTA_MEMORY_CAP=4G),
enforced`. Neither arm inherits
a memory cap or a parent lease from the gate's own environment. On Linux
each arm's engine gets a cgroup root of its own below your delegated
subtree (`RUNQUOTA_CGROUP_ROOT`), where a capped action's memory-only leaf
is placed, removed at the end; without one the engine says the cap is not
enforced and the gate refuses the run. Only the whole mechanism: the
stages and `memory-cap:default` are the launchers' and are refused here.
On Windows the case still refuses the switch; use `run-64` there.

`--switch=memory-cap` judges the Linux per-task memory cap, with placement
on in BOTH arms (each under a gate-owned root of its own) so only the cap
differs: the whole mechanism against none of it. `--switch=memory-cap:STAGE`
judges one stage against the stage before it, so each comparison adds
exactly one. `memory-cap:leaf` is refused: the gate's roots lie outside the
gate's own unit, where every tree gets a leaf of its own at every stage and
with the cap mode off, so its arms would do the same:

| Switch | OFF arm | ON arm |
|---|---|---|
| `memory-cap` | `RUNQUOTA_MEMORY_CAP=none` (cap mode off) | `RUNQUOTA_MEMORY_CAP=1G`, every stage |
| `memory-cap:controller-root` | `RUNQUOTA_MEMORY_CAP=none` | `1G`, `RUNQUOTA_MEMORY_CAP_STAGE=controller-root` (`+memory` on the root only) |
| `memory-cap:controller` | `RUNQUOTA_MEMORY_CAP=none` | `1G`, `RUNQUOTA_MEMORY_CAP_STAGE=controller` (`+memory` on the root and the group) |
| `memory-cap:limits` | `1G`, `leaf` (no limits; here the same as `controller`) | `1G`, `limits` (`memory.max`, `memory.swap.max`, `memory.oom.group`) |
| `memory-cap:classify` | `1G`, `limits` | `1G`, `classify` (the reads at the end of each tree) |
| `memory-cap:default` (Linux) | `RUNQUOTA_MEMORY_CAP=none` | variable unset: the default, narrowed per launch, through the cached systemd-unit check, at the grant's cap |

The bottom arm sets `RUNQUOTA_MEMORY_CAP=none`: the cap mode off for the
run, whatever the host file says. The cap is on by default on Linux and
macOS, so an unset variable would cap the bottom arm too, and every gate
client of the other switches runs with `none` as well, so the cap's cost is
never mixed into theirs. `RUNQUOTA_MEMORY_CAP=off` would not do: it lifts
the cap but, where the mode is on, still measures the tree in a leaf of its
own. A `reprobuild-64` run needs an engine built against a RunQuota that
accepts `none`; an older one refuses the build.

`memory-cap:default` measures what a host gets without choosing a mode:
the ON arm leaves `RUNQUOTA_MEMORY_CAP` unset, so each launch takes the
default, and on Linux with placement on and a given command id it reads
the verdict cached on the systemd units above its root (one extended
attribute; `systemctl show` when the verdict is older than ten minutes)
before it caps in kill mode at the cap the daemon granted. Both arms'
actions run with `--stats-key gate.run64-default`, because a derived
command id narrows the default to advisory, which never checks the units.
The gate refuses a host whose `/etc/runquota/runquotad.toml` names a
`memoryCap` mode (exit 4), and refuses an ON arm that caps in advisory
mode, which happens where the units above the root make a kill unsafe.
Its ON rounds run as production does: under the cap learned from the
warm-up (the factor times the actions' peak, a few MiB here), with
admission charging the learned figure, while the OFF arm learns nothing. A
tree killed at that cap fails its round and the run is reported unmeasured
(exit 5). The probe and the warm-up pay the first `systemctl show`; rounds
pay one extended-attribute read per launch, except when the cached
verdict ages past ten minutes during the run, or on a host where neither
the unit's cgroup nor the user's runtime directory can hold it.

Before the rounds each arm runs one probe through `runquota run` that
prints what its own cgroup carries, and the gate refuses the run (exit 4)
unless each arm is at the level its configuration names: an ON arm whose
launches apply no cap would compare two identical arms. The `classify`
stage's reads are invisible from inside the tree, so for
`memory-cap:classify` the check can only confirm that both arms are at
`limits`. `case_details.memory_cap` carries the arms, what each probe saw,
the spawn path each arm's launchers use (`clone3` at every stage), and each
root's `nr_dying_descendants` before the first round and after the latest
run. `run-64` only.

A launcher with `LD_PRELOAD` set keeps the ordinary fork, because a raw
`clone3` skips the C library's fork handlers that preload shims rely on.
The gate's clients inherit its environment, so when `LD_PRELOAD` is set
there (an agent harness's command-trace shim, for one) the gate prints a
warning and reports `fork`: a verdict from that run is a verdict on the fork
path. The spawn path is derived from the environment; a kernel that refuses
`clone3` also falls back to the fork, which the report cannot see.

Exit status: 0 pass, 1 fail, 2 usage, 3 inconclusive, 4 case unavailable,
5 a run could not be measured. The JSON report goes to
`bench-results/runquota-overhead-gate-<case>.json` with every round, the
switch text of each arm, the measurements that are not implemented (and so
not measured), the daemons' own report of what they measured, and host load
and CPU pressure at start and end. `RUNQUOTA_GATE_CPUS` pins the run to a
`taskset` CPU list.

## The estimate writer's cost per finish

`benchmarks/lib/runquota_finish_learning_bench.nim` measures the daemon CPU
that committing learned estimates costs, per finish, on Linux. Two arms
send the same finishes of one command, each with a memory-cap block, to a
private `runquotad`: `store` has an estimate store, as in production;
`no-store` runs with `--estimate-db ""`, so it learns the same rows in
memory and commits nothing. The difference between the arms is the
writer's cost. Rounds alternate the arm order (ABBA), and the tool prints
each round, the mean and the spread per arm, and the difference of the
means. The figure is the daemon's `utime + stime` from `/proc`, in clock
ticks, so the resolution per finish is one tick over `--finishes`.

```
just build   # or RUNQUOTA_BUILD_MODE=release just build
nim c -d:release --out:build/bench_flb \
  benchmarks/lib/runquota_finish_learning_bench.nim
./build/bench_flb [--finishes=2000] [--pace-ms=60] [--repeat=4] [--no-block]
```

The default pacing (60 ms between finishes) models one command repeating
within the writer's refresh interval, as the overhead gate's rounds do. A
build whose actions all have distinct command keys commits each once and
is not what this measures.
