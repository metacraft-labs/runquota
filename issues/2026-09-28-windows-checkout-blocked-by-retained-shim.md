# Persistent Windows runner cannot clean a retained monitor DLL

- Status: open
- Observed in: RunQuota CI at `e9e487a` and `939c38a`

## Observed

The Windows compile gate fails in actions/checkout before building anything:
EPERM unlinking reprobuild/build/lib/librepro_monitor_shim.dll in the reused
workspace on a self-hosted Windows CI host. A file from an earlier job remains loaded.

## Expected and repair

The repository's native compile gate must start from a clean checkout.
For 0.1.0 validation, use a fresh GitHub-hosted windows-2025 VM. Owner: the maintainers.
Both self-hosted Windows x64 VM pools are declaratively paused: one for
metacraft-labs in the infrastructure configuration, and the other pending its
lifecycle canary. An eph-win-x64 alias would therefore queue indefinitely. Return this
gate to the self-hosted pool when its lifecycle canary passes and the pool is
enabled. Keep checkout cleanup enabled. This removes dependence on the
persistent runner's previous jobs; the underlying orphan process needs a
separate runner investigation and is not claimed fixed by this routing change.

Evidence: [job at 939c38a](https://github.com/metacraft-labs/runquota/actions/runs/36425395712/job/108937990253).
Fleet contract: the ephemeral runner fleet's label model, under which a
Windows job routed to a paused pool's labels waits for a runner rather than
falling back to another pool.
Refreshed origin/dev and agents; searched open and archived issues for retained
monitor DLLs before recording.
