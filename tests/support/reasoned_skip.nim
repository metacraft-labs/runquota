## A SKIP SAYS WHY, AND A FILE THAT CANNOT RUN HERE STILL REPORTS.
##
## `std/unittest`'s `skip()` takes no reason in the Nim this repository builds
## with (`template skip*` in `lib/pure/unittest.nim`, Nim 2.2.4), so a bare
## `skip()` prints `[SKIPPED] <case>` and nothing else. `scripts/run_tests.sh`
## reads every binary's output through `scripts/test_case_verdict.sh`, which
## counts each skipped case WITH the reason line printed before it and fails a
## skip that has none. These two templates are the shapes that satisfy it:
##
## * `skipBecause(reason)` inside a `test` prints `SKIPPED: <reason>` and
##   skips the case. `SKIPPED:` means the CASE did not run: a case that prints
##   it and then reports `[OK]` is a violation, because that would be a pass
##   for a clause that never executed.
##
## * `platformUnavailable(...)` at the top level of a test file whose cases
##   are written for other platforms. A file guarded whole by
##   `when defined(linux):` used to compile elsewhere to a program with no
##   case at all, which printed nothing, exited 0 and was counted as a pass
##   (reprobuild-pm `issues/2026-11-17-runquota-test-files-guarded-whole-by-
##   a-platform-condition-pass-with-zero-cases.md`). In the complementary
##   branch it runs ONE case, which skips with the capability record
##   `CAPABILITY: <capability> = unavailable on <os> (<reason>)`, the shape
##   reprobuild-pm `spec/Build-Engine-And-Scheduler.md` § "RQE-AREQ4" asks a
##   platform gap to take. The file then appears in the unittest summary and
##   in the runner's skipped count on every platform, under `nim c -r` too.
##
## The rules these satisfy are reprobuild-pm `spec/RunQuota-Repository-Layout.md`
## § "Test Outcomes".

import std/unittest
# Re-exported because `test` and `suite` are dirty templates: their bodies
# name `TestResult`, `testEnded` and the rest at the CALLER, and a file whose
# own `import std/unittest` sits inside the branch it does not compile has no
# such names in scope.
export unittest

# The platform name a capability record names. `hostOS` spells macOS
# `macosx`, which is the compiler's word for it and not anybody else's.
when defined(macosx):
  const HostOsName* = "macOS"
elif defined(windows):
  const HostOsName* = "Windows"
elif defined(linux):
  const HostOsName* = "Linux"
else:
  const HostOsName* = hostOS

template skipBecause*(reason: string) =
  ## Skips the enclosing `test` and prints why first, on the line the runner
  ## reads as this case's reason.
  ##
  ## A CASE THAT HAS ALREADY FAILED STAYS FAILED. `skip()` overwrites the
  ## case's status whatever it was, so a check that failed before the skip
  ## would otherwise be reported as `[SKIPPED]` and vanish from the failures.
  echo "  SKIPPED: ", reason
  if testStatusIMPL == TestStatus.FAILED:
    echo "  (not skipped: a check in this case had already failed)"
  else:
    skip()

template platformUnavailable*(capability, supportedOn, reason: string) =
  ## One suite with one skipped case that carries the capability record for a
  ## test file whose cases do not exist on this platform. `capability` names
  ## what the file tests (by convention the file's own name), `supportedOn`
  ## the platforms whose build has the cases, `reason` why this one does not.
  suite capability:
    test "runs on " & supportedOn & " only; capability record":
      echo "  CAPABILITY: ", capability, " = unavailable on ", HostOsName,
        " (", reason, ")"
      skip()
