# A pipe name with a NUL is still accepted by the daemon, and can leak a raw NUL into a refusal

| Field | Value |
| --- | --- |
| Status | Open |
| Observed in | runquota `agents` @ `8769c145`, by review and an exhaustive probe against Nim 2.2.4's `std/widestrs`, on Linux, 2026-12-09 |
| Area | Windows named-pipe endpoints (`libs/runquota_ipc`) |
| Expectation | `8769c145` refuses a pipe name whose UTF-16 form holds a NUL, because the Win32 W functions read a name only up to its NUL; two endpoints that share a prefix before the NUL would otherwise meet on one pipe. The same reason applies to the side that listens, and a refusal message should never carry the raw NUL it is about |
| Kind | defect (gap left by `8769c145`) |
| Severity | low: reachable only from code or from a daemon's `--socket` argument, never from `RUNQUOTA_SOCKET` |
| Source | review of `8769c145` |

## Observed

1. **The daemon listens on a truncated name.** `createServerPipe`
   (`runquota_ipc.nim` ~2048, first instance ~2610) does not apply the NUL
   check. A daemon started with `--socket` naming `\\.\pipe\abc` followed by
   the overlong NUL `C0 80` and `def` (argv can carry these bytes) listens on
   `\\.\pipe\abc`, while every client refuses that same endpoint. Clients and
   daemon therefore disagree about one name, and a second daemon given another
   suffix after the same prefix would collide on the pipe.
2. **A length refusal can carry a raw 0x00 byte.** The length branches of
   `classEndpointProblem` (~711) and `requireFitsPipeName` (~2178) embed the
   raw `path`. A name whose `0x00` byte is swallowed as a continuation byte (any
   2-byte lead `C1`-`F7` followed by `00`; `C1 00` decodes as `@`) is correctly
   not refused for a NUL. If it is also longer than 256 units, the length
   refusal contains the `0x00`. The NUL refusal already escapes the name
   through `printablePipeName`; the length refusal does not. This predates
   `8769c145`.

Cosmetic, same area:

- On POSIX hosts, where the pipe-name checks also run, `osErrorName`
  (`runquota_client.nim` ~900) reports code 123 as `errno 123` (ENOMEDIUM on
  Linux) rather than `ERROR_INVALID_NAME`. Code 206 already behaves the same
  way. The detail text is correct.
- `printablePipeName` escapes valid non-ASCII as well, so a refusal for a
  Cyrillic name shows only `\xNN` sequences.

## Expected fix

- Apply the NUL check where the daemon creates its pipe, and refuse to start
  on such a name, with a test that passes such a `--socket` value.
- Pass the path through `printablePipeName` in both length refusals, with a
  test for `C1 00` padded past 256 units.
