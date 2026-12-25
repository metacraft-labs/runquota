## A declared expected peak D that disagrees with the corroborated peak P, in
## either direction, is said in one line before the command starts (since
## 2026-12-10). `declarationMismatch` holds the thresholds; the launcher
## prints `declarationMismatchLine`.
##
## * UNDER-DECLARED: P > 1.5 × D and P − D ≥ 512 MiB.
## * OVER-DECLARED: D > 3 × P and D − P ≥ 2 GiB.
## * Nothing otherwise, and nothing without a P (fewer than three
##   corroborating runs) or without a D.
##
## The figures are a real case: `git push` on a workstation, declared at
## 12 GiB, whose runs peak at about 18.98 GiB; and the opposite, 64 GiB
## declared for a command whose runs use 8 GiB.
##
## WHAT IS GUARDED, each with the mutation that turns it red:
##
## * Both directions warn. Mutation: a one-way check (either half deleted).
## * Each ratio is strict and each byte floor inclusive, at its boundary.
##   Mutations: `>=` for a ratio (the "exactly 1.5 ×" and "exactly 3 ×"
##   cases warn), dropping a byte floor (the small-command cases warn),
##   `>` for a floor (the "exactly 512 MiB" and "exactly 2 GiB" cases go
##   quiet).
## * No P, or no D: nothing. Mutation: treating P = 0 as a figure (every
##   declaration of a new key is then "over-declared").
##
## NO MOCKS: pure functions over values.

import std/[strutils, unittest]

import runquota_core/memory_cap
import runquota_exec/memory_cap_launch
import runquota_daemon/memory_caps

const
  MiB = 1024'u64 * 1024'u64
  GiB = 1024'u64 * MiB
  PushPeak = 20_379_650_703'u64 # 18.98 GiB

suite "a declaration that disagrees with the corroborated peak":
  test "under-declared: git push at 12 GiB, its runs at 18.98 GiB":
    # Enough runs for P: two at 18.98 GiB, the rest below.
    let p = corroboratedPeakBytes([17'u64 * GiB, PushPeak, 16'u64 * GiB,
      PushPeak, 18'u64 * GiB])
    check p == PushPeak
    check declarationMismatch(12'u64 * GiB, p) == dmUnderDeclared
    let line = declarationMismatchLine("git push", 12'u64 * GiB, p)
    checkpoint line
    check "under-declared" in line
    check "git push" in line
    check "19.0 GiB" in line
    check "12.0 GiB" in line
    check line.count('\n') == 0

  test "over-declared: 64 GiB for a command whose runs use 8 GiB":
    check declarationMismatch(64'u64 * GiB, 8'u64 * GiB) == dmOverDeclared
    let line = declarationMismatchLine("nix build", 64'u64 * GiB, 8'u64 * GiB)
    checkpoint line
    check "over-declared" in line
    check "64.0 GiB" in line
    check "8.0 GiB" in line

  test "a control character in the stats key never reaches the line":
    for expected in [64'u64 * GiB, 1'u64 * GiB]:
      let line = declarationMismatchLine(
        "a\nrunquota run: forged\r\x1b[2J\x7f\xc2\x9b\\x é", expected,
        8'u64 * GiB)
      check "a\\x0Arunquota run: forged\\x0D\\x1B[2J\\x7F\\x9B\\\\x é is " in line
      for c in line:
        check c >= ' ' and c != '\x7F'
    # An ordinary key is unchanged.
    check printableName("repro nix tool/x@y") == "repro nix tool/x@y"

  test "both lines name the run the corroborated peak came from":
    let failedRun = PeakOrigin(ending: reFailed, endingCode: 137'u32,
      unixMillis: 1_798_143_063_999'u64, windowPeaks: 5'u32)
    check originText(failedRun) == "the second-largest of its last 5 runs, " &
      "from a run that failed with exit status 137 at 2026-12-24T20:11:03Z"
    check originText(failedRun) in declarationMismatchLine("a",
      64'u64 * GiB, 8'u64 * GiB, failedRun)
    check originText(failedRun) in declarationMismatchLine("a",
      1'u64 * GiB, 8'u64 * GiB, failedRun)
    check declarationMismatchLine("a", 8'u64 * GiB, 8'u64 * GiB,
      failedRun) == ""
    check "a run that crashed on signal 11 at" in originText(PeakOrigin(
      ending: reCrashed, endingCode: 11'u32, unixMillis: 1000'u64,
      windowPeaks: 3'u32))
    # No time, and one past any calendar: the rest is still said.
    for millis in [0'u64, high(uint64)]:
      check originText(PeakOrigin(ending: reSucceeded, unixMillis: millis,
        windowPeaks: 8'u32)) == "the second-largest of its last 8 runs, " &
        "from a run that succeeded"
    check originText(PeakOrigin()) == "the second-largest of its last runs"

  test "under: just under the ratio, and just under the byte floor":
    # Exactly 1.5 × D: not more than it.
    check declarationMismatch(GiB, GiB + 512'u64 * MiB) == dmNone
    check declarationMismatch(GiB, GiB + 512'u64 * MiB + 1'u64) ==
      dmUnderDeclared
    # Past 1.5 × D, but 511 MiB more: below the floor.
    check declarationMismatch(1000'u64 * MiB, 1511'u64 * MiB) == dmNone
    # Exactly 512 MiB more: the floor is reached.
    check declarationMismatch(1000'u64 * MiB, 1512'u64 * MiB) ==
      dmUnderDeclared
    # A small command: ten times its declaration, far under the floor.
    check declarationMismatch(10'u64 * MiB, 100'u64 * MiB) == dmNone

  test "over: just under the ratio, and just under the byte floor":
    # Exactly 3 × P: not more than it.
    check declarationMismatch(3'u64 * GiB, GiB) == dmNone
    check declarationMismatch(3'u64 * GiB + 1'u64, GiB) == dmOverDeclared
    # Past 3 × P, but 1 byte short of 2 GiB more.
    check declarationMismatch(900'u64 * MiB + 2'u64 * GiB - 1'u64,
      900'u64 * MiB) == dmNone
    check declarationMismatch(900'u64 * MiB + 2'u64 * GiB,
      900'u64 * MiB) == dmOverDeclared
    # A 100 MiB tool declared at 1 GiB wastes nothing worth a line.
    check declarationMismatch(GiB, 100'u64 * MiB) == dmNone

  test "agreement, no P, or no D: nothing":
    check declarationMismatch(12'u64 * GiB, 12'u64 * GiB) == dmNone
    check declarationMismatch(12'u64 * GiB, 0'u64) == dmNone
    check declarationMismatchLine("git push", 12'u64 * GiB, 0'u64) == ""
    check declarationMismatch(0'u64, PushPeak) == dmNone
    check declarationMismatchLine("git push", 0'u64, PushPeak) == ""
    check declarationMismatchLine("git push", 12'u64 * GiB,
      12'u64 * GiB) == ""
    # A key whose window is too short has no P, whatever it holds.
    check declarationMismatch(GiB,
      corroboratedPeakBytes([64'u64 * GiB, 64'u64 * GiB])) == dmNone

  test "no overflow near the top of the range":
    check declarationMismatch(high(uint64), GiB) == dmOverDeclared
    check declarationMismatch(GiB, high(uint64)) == dmUnderDeclared
    check declarationMismatch(high(uint64), high(uint64)) == dmNone
