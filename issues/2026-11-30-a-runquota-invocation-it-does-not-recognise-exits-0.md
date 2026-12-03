# A `runquota` invocation it does not recognise prints the usage on stdout and exits 0, so a usage error reads as success

| Field | Value |
| --- | --- |
| Status | Open |
| Observed in | `runquota` @ `3df219cf` (`agents` tip, code read); measured with the installed `runquota 0.1.3` (`/nix/store/7j8zbghjdg3jrfnnbk79cnxjy2670iix-runquota-0.1.3/bin/runquota`), Linux x86_64, 2026-11-30 |
| Area | `runThinApp` in `libs/runquota_cli_support/src/runquota_cli_support.nim`; `docs/book-isonim/content/usage_guide/cli.md` |
| Expectation | `docs/book-isonim/content/usage_guide/cli.md`, "The `runquota` CLI": `runquota --help` exits 0 with the usage on stdout; any other unrecognised invocation is a usage error, usage on stderr, exit 2 |
| Kind | divergence |
| Severity | low |
| Source | specification review of `docs/book-isonim`, 2026-11-30 |

## Observed

Every invocation the dispatcher does not match falls through to the same two
lines at the end of `runThinApp`:

```nim
      else:
        discard
    except CatchableError as error:
      echo error.msg
      return 1
  echo renderUsage(programName)
  0
```

So a missing `--json` on `sessions`, `leases`, `topology` or `observations`, a
mistyped verb, a missing `SESSION_ID`, an unknown `session` subverb, and no
arguments at all each print the usage on stdout and exit 0:

```
$ B=/nix/store/7j8zbghjdg3jrfnnbk79cnxjy2670iix-runquota-0.1.3/bin/runquota   # zsh
$ for a in "--help" "" "no-such-verb" "topology" "sessions" "leases" "observations" \
           "explain" "session no-such-subverb" "--version extra"; do
    out=$(mktemp); err=$(mktemp); $B ${=a} >$out 2>$err; c=$?
    printf 'runquota %-24s exit=%d stdout_has_usage=%s stderr_bytes=%d\n' "$a" $c \
      $(grep -q '^usage:' $out && echo yes || echo no) $(wc -c <$err); done
runquota --help                   exit=0 stdout_has_usage=yes stderr_bytes=0
runquota                          exit=0 stdout_has_usage=yes stderr_bytes=0
runquota no-such-verb             exit=0 stdout_has_usage=yes stderr_bytes=0
runquota topology                 exit=0 stdout_has_usage=yes stderr_bytes=0
runquota sessions                 exit=0 stdout_has_usage=yes stderr_bytes=0
runquota leases                   exit=0 stdout_has_usage=yes stderr_bytes=0
runquota observations             exit=0 stdout_has_usage=yes stderr_bytes=0
runquota explain                  exit=0 stdout_has_usage=yes stderr_bytes=0
runquota session no-such-subverb  exit=0 stdout_has_usage=yes stderr_bytes=0
runquota --version extra          exit=0 stdout_has_usage=yes stderr_bytes=0
```

A CI step that runs `runquota topology` without `--json` records a passing
step that obtained no topology, and a script reading stdout gets the usage
text where it expected data.

## Expected

`docs/book-isonim/content/usage_guide/cli.md`, "The `runquota` CLI":

> `runquota --help` prints this usage on stdout and exits **0**. Any other
> invocation the CLI does not recognise, no arguments at all included, is a usage
> error: the usage goes to stderr and the exit is **2**, as for a bad argument to
> any verb below. `--version` and `--help` are accepted only as the sole
> argument.

This is what the verbs already do with a bad argument on the same page:
`runquota session set` exits "**2** on bad arguments", `runquota config`
"Unrecognised arguments exit **2**".

## Evidence

- Code read at `agents` `3df219cf`: `runThinApp` and `wantsVersion` in
  `libs/runquota_cli_support/src/runquota_cli_support.nim`. The fall-through
  (`echo renderUsage(programName)` then `0`) and `wantsVersion` are identical
  at `release/runquota-0.1.3` (`260b5f4`), `stable` (`77cc756`) and `agents`
  (`3df219cf`), so the 0.1.3 binary is a faithful substitute for the head.
- Measured with the installed 0.1.3 binary, output above. Not yet run against
  a build of `agents` itself.

## Suggested direction

At the end of `runThinApp`, write the usage to stderr and return 2; before the
dispatch, accept `--help` as the sole argument, print the usage on
stdout and return 0. Verbs that already parse their own arguments keep their
own exit 2.

## Related

- Same page, "Inspecting the daemon": the `--json` note on `sessions`,
  `leases`, `topology` and `observations`.
- `docs/book-isonim/content/reference/troubleshooting.md`, "`runquota
  <something>` printed the usage text and exited 2".

## Confirmation

Not yet confirmed by the test below; the behaviour itself is measured under
Observed.

The adversarial test is `tests/integration/t_cli_usage_error_exits_two.nim`,
carried here as a patch against `agents` `3df219cf` (apply with `git apply`).
Nim's `unittest` has no expected-failure marker, so the test cannot land on
`agents` before the fix; it was meant for a branch of its own, but that push
needs the managed pre-push hook, which could not run on the filing host. The
test runs the built `runquota` with each invocation listed under Observed and
asserts exit 2, `usage:` on stderr and not on stdout; and `runquota --help`
exit 0 with `usage:` on stdout. Platform independent: the dispatcher opens no
endpoint for any of these. The measurement under Observed makes every
assertion of the second case false today; the fix flips it to passing and
lands the test on `agents` with it. Run it with `just build` then
`bash scripts/run_tests.sh` (or compile the one file with `nim c --threads:on`
and run it).

```diff
diff --git a/tests/integration/t_cli_usage_error_exits_two.nim b/tests/integration/t_cli_usage_error_exits_two.nim
new file mode 100644
index 0000000..a101269
--- /dev/null
+++ b/tests/integration/t_cli_usage_error_exits_two.nim
@@ -0,0 +1,54 @@
+## An invocation `runquota` does not recognise is a usage error: the usage goes
+## to stderr and the exit is 2, as for a bad argument to any verb. Only an
+## explicit `runquota --help` prints the usage on stdout and exits 0
+## (`docs/book-isonim/content/usage_guide/cli.md`, "The `runquota` CLI").
+##
+## A zero exit for a mistyped command reads as success to anything that checks
+## only the status: a CI step that ran `runquota topology` without `--json`
+## would record a passing step that obtained nothing.
+##
+## Expected to fail until the CLI's fallback is fixed; recorded in
+## `issues/2026-11-30-a-runquota-invocation-it-does-not-recognise-exits-0.md`.
+## The fix flips this test to passing.
+##
+## NO DAEMON. Every case below is decided by the argument dispatcher before
+## any endpoint is opened.
+import std/[strutils, unittest]
+
+import daemon_binary
+from runquota_core/child_process import runCapturedProcess
+
+type CliResult = object
+  stdout: string
+  stderr: string
+  code: int
+
+proc runCli(argv: seq[string]): CliResult =
+  let captured = runCapturedProcess(cliPath(), argv, options = {})
+  doAssert captured.failure.len == 0, captured.failure
+  result = CliResult(stdout: captured.output, stderr: captured.error,
+    code: captured.exitCode)
+  checkpoint "runquota " & argv.join(" ") & " -> " & $result.code &
+    "\nstdout:\n" & result.stdout & "\nstderr:\n" & result.stderr
+
+suite "runquota usage errors":
+  test "--help prints the usage on stdout and exits 0":
+    let r = runCli(@["--help"])
+    check r.code == 0
+    check "usage:" in r.stdout
+
+  test "an invocation the CLI does not recognise exits 2, usage on stderr":
+    for argv in [
+        newSeq[string](),            # no arguments at all
+        @["no-such-verb"],
+        @["topology"],               # --json is mandatory
+        @["sessions"],
+        @["leases"],
+        @["observations"],
+        @["explain"],                # SESSION_ID missing
+        @["session", "no-such-subverb"],
+        @["--version", "extra"]]:    # --version only as the sole argument
+      let r = runCli(argv)
+      check r.code == 2
+      check "usage:" in r.stderr
+      check "usage:" notin r.stdout
```
