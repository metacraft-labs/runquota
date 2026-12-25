## THE PACKAGE'S CLAIMS ABOUT THE PRODUCT, CHECKED AGAINST THE PRODUCT.
##
## `packaging/runquota_dist.nim` is compiled by `repro build` under a Nim
## invocation that has none of `libs/` on its path — it imports only
## reprobuild's packaging layer. That isolation is what makes it usable
## from this repository at all, and it is also what lets it drift: every
## fact it states about RunQuota is a STRING, and a string that stopped
## being true would still produce a perfectly valid package.
##
## Three of those strings are load-bearing, and each has a failure mode
## that only a machine ever sees:
##
##   * THE SERVICE NAME. `runquota_dist.nim`'s `RunQuotaDaemonServiceName`
##     becomes the MSI's `ServiceInstall.Name`; `runquotad.nim`'s
##     `windowsServiceName` is what the image hands
##     `StartServiceCtrlDispatcherW`. They are compared by the SCM at
##     `sc start` time and nowhere else, and a mismatch is a service that
##     registers and cannot run.
##
##   * THE STATE DIRECTORIES. The package documents where host state
##     lives; the daemon's `hostWideStateDir` decides. Reprobuild's
##     packaging hit what the two disagreeing looks like — an MSI that
##     registered a service with `--root=/var/lib/...` on a machine with
##     no such path. RunQuota's answer is that the SERVICE PASSES NO
##     PATH AT ALL, which is only correct while the constants here agree
##     with the daemon's; the moment they do not, the package's own
##     documentation is wrong about where an operator will find the
##     store.
##
##   * `execArgs` BEING EMPTY. That emptiness is the mechanism by which
##     no POSIX path can cross into `BINARY_PATH_NAME`. An argument added
##     here later — for a capacity flag, say — reintroduces exactly the
##     defect the emptiness removes, so it has to be a deliberate act
##     that edits this file too.
##
## READ AS TEXT, NOT IMPORTED. `runquota_dist.nim` imports
## `repro_dsl_stdlib/packaging`, which is not on this suite's path and
## must not be: RunQuota's test suite cannot require a reprobuild
## checkout. So the assertions below are over the source bytes, which is
## the same shape reprobuild's own `t_packaging_service_exec_args` uses
## and for the same reason.
##
## `doAssert` AND NOT `check`, throughout. Stock Nim's `unittest.check`
## inside a HELPER PROC prints its failure and lets the test report
## `[OK]`; this campaign has already been misled by that once.

import std/[options, os, strutils, tables, unittest]

import runquota_daemon/host_config

const testSourceDir = currentSourcePath().parentDir()

proc repoRoot(): string =
  ## `tests/unit/<this file>` -> the repository root. Derived from the
  ## source path rather than from `getCurrentDir()` so this cannot
  ## silently read a DIFFERENT tree.
  result = testSourceDir.parentDir().parentDir()
  doAssert fileExists(result / "runquota.nimble"),
    "repo root " & result & " has no runquota.nimble"

proc readSource(relPath: string): string =
  let path = repoRoot() / relPath
  doAssert fileExists(path), "expected source file is missing: " & path
  result = readFile(path)
  doAssert result.len > 0, "source file is empty: " & path

proc quotedValueAfter(text, needle, what: string): string =
  ## The contents of the first double-quoted string that follows
  ## ``needle``.
  ##
  ## THE ABSENCE OF ``needle`` IS A FAILURE, not an empty answer. A
  ## renamed constant would otherwise make every assertion below compare
  ## "" with "" and pass — which is precisely the vacuous-green shape
  ## these tests exist to refuse.
  let at = text.find(needle)
  doAssert at >= 0, "could not find " & what & " (searched for: " & needle & ")"
  let openQuote = text.find('"', at + needle.len)
  doAssert openQuote >= 0, "no opening quote after " & what
  let closeQuote = text.find('"', openQuote + 1)
  doAssert closeQuote > openQuote, "no closing quote after " & what
  result = text[openQuote + 1 ..< closeQuote]
  doAssert result.len > 0, what & " is an empty string"

suite "packaging contract":
  test "the package and the binary agree on the Windows service name":
    let distText = readSource("packaging/runquota_dist.nim")
    let appText = readSource("apps/runquotad/runquotad.nim")
    let fromDist = quotedValueAfter(distText,
      "RunQuotaDaemonServiceName* =", "the package's service name")
    let fromApp = quotedValueAfter(appText,
      "windowsServiceName* =", "the binary's SCM service name")
    doAssert fromDist == fromApp,
      "the MSI would register '" & fromDist &
      "' while the image answers to '" & fromApp &
      "'; the SCM compares these at start time and nothing else does"
    # An ASCII name is a hard requirement of the dispatcher host
    # (`allocWide` refuses anything else at run time, which is far too
    # late), and an SCM service name may not contain a forward slash or
    # a backslash.
    for ch in fromDist:
      doAssert ord(ch) < 128, "service name must be ASCII: " & fromDist
      doAssert ch != '/' and ch != '\\',
        "an SCM service name may not contain a path separator: " & fromDist

  test "the package's state directories are the daemon's own":
    let distText = readSource("packaging/runquota_dist.nim")
    let identityText = readSource(
      "libs/runquota_observation_store/src/runquota_observation_store/identity.nim")
    # `hostWideStateDir`'s three arms, in the order the `when` writes
    # them. Each is located by the guard that precedes it, so a
    # reordering of the `when` cannot make this read the wrong arm.
    let windowsArm = quotedValueAfter(
      identityText[identityText.find("hostWideStateDir* =") .. ^1],
      "when defined(windows):", "the daemon's Windows state directory")
    let darwinArm = quotedValueAfter(
      identityText[identityText.find("hostWideStateDir* =") .. ^1],
      "elif defined(macosx):", "the daemon's macOS state directory")
    let linuxArm = quotedValueAfter(
      identityText[identityText.find("hostWideStateDir* =") .. ^1],
      "else:", "the daemon's Linux state directory")

    doAssert quotedValueAfter(distText, "WindowsStateDir* =",
      "the package's Windows state directory") == windowsArm,
      "the package and the daemon disagree about C:\\ProgramData\\runquota"
    # The Windows host file's folder: the package makes it at
    # `<Program Files>\<package>\<WindowsConfigSubdir>`, and the daemon reads
    # `hostConfigPath` there, the Program Files part from the known-folder
    # call alone.
    let configText = readSource(
      "libs/runquota_daemon/src/runquota_daemon/host_config.nim")
    let packageName = quotedValueAfter(distText, "RunQuotaPackageName* =",
      "the package name")
    let tail = "\\" & packageName & "\\" & quotedValueAfter(distText,
      "WindowsConfigSubdir* =", "the host file's folder") & "\\" &
      quotedValueAfter(distText, "HostConfigFileName* =", "the host file name")
    doAssert ("programFilesFolder() & r\"" & tail & "\"") in configText,
      "the package and the daemon disagree about the Windows host file"
    # The folder comes from the known-folder call alone: the body may call
    # nothing that reads the environment, under any of its names.
    let first = configText.find("proc programFilesFolder")
    let last = configText.find("proc windowsHostConfigPath")
    doAssert first >= 0 and last > first, "programFilesFolder is not found"
    var body = ""
    for line in configText[first ..< last].splitLines:
      if not line.strip.startsWith("#"):
        body.add(line.toLowerAscii & "\n")
    doAssert "shgetknownfolderpath(" in body and "folderidprogramfiles" in body,
      "the Windows host file's folder must come from SHGetKnownFolderPath"
    for word in ["env", "expandenvironmentstrings", "programw6432",
        "programfiles%", "$programfiles"]:
      doAssert word notin body,
        "the Windows host file's folder must not come from the environment (" &
        word & ")"
    doAssert quotedValueAfter(distText, "DarwinStateDir* =",
      "the package's macOS state directory") == darwinArm,
      "the package and the daemon disagree about the macOS state directory"
    doAssert quotedValueAfter(distText, "PosixStateDir* =",
      "the package's Linux state directory") == linuxArm,
      "the package and the daemon disagree about the Linux state directory"
    # The arms must not be the same string as each other, or the check
    # above would pass for a `hostWideStateDir` that had collapsed to
    # one per-target answer — which is the defect, not the contract.
    doAssert windowsArm != linuxArm and windowsArm != darwinArm,
      "the daemon's state directory is not actually per-target"

  test "the service carries no arguments":
    let distText = readSource("packaging/runquota_dist.nim")
    let at = distText.find("execArgs:")
    doAssert at >= 0, "the ServiceDef no longer sets execArgs at all"
    let line = distText[at ..< distText.find('\n', at)]
    doAssert line.strip().replace(" ", "") == "execArgs:@[],",
      "ServiceDef.execArgs must stay empty — every renderer passes it " &
      "through verbatim, so one list has to be right for systemd, " &
      "launchd and the SCM at once. Found: " & line.strip()

  test "the service is system-scoped":
    let distText = readSource("packaging/runquota_dist.nim")
    doAssert distText.contains("scope: ssSystem"),
      "runquotad must be ssSystem: it is ONE PER HOST by construction, " &
      "and an ssUser service is dropped entirely by msiServiceRows, " &
      "which would yield a Windows package with no service at all"
    doAssert not distText.contains("scope: ssUser"),
      "no RunQuota service may be ssUser"

  test "the three version sources agree":
    # `runquota.nimble` is what nimble reads, `runquota_core`'s
    # `RunQuotaVersion` is what `--version` prints, and
    # `RunQuotaPackageVersion` is what every package format carries.
    # `scripts/bump_version.sh` rewrites all three in one act; this is
    # what makes a bump that missed one a failure rather than a release
    # whose binaries report the previous version.
    let fromNimble = quotedValueAfter(readSource("runquota.nimble"),
      "version =", "the nimble version")
    let fromCore = quotedValueAfter(
      readSource("libs/runquota_core/src/runquota_core.nim"),
      "RunQuotaVersion* =", "the compiled-in version")
    let fromPackaging = quotedValueAfter(
      readSource("packaging/runquota_dist.nim"),
      "RunQuotaPackageVersion* =", "the packaged version")
    doAssert fromNimble == fromCore,
      "runquota.nimble says " & fromNimble & " and runquota_core says " & fromCore
    doAssert fromNimble == fromPackaging,
      "runquota.nimble says " & fromNimble & " and the packaging recipe says " &
      fromPackaging

  test "the upgrade code is a well-formed GUID":
    # A malformed one is rejected by `light` at build time; a CHANGED one
    # is accepted by everything and silently turns the next release into
    # a side-by-side install rather than an upgrade. Only the shape can
    # be checked here; the runbook carries the "never change it" rule.
    let code = quotedValueAfter(readSource("packaging/runquota_dist.nim"),
      "RunQuotaUpgradeCode* =", "the MSI upgrade code")
    doAssert code.len == 38, "an MSI UpgradeCode is {8-4-4-4-12}: " & code
    doAssert code[0] == '{' and code[^1] == '}', "not brace-wrapped: " & code
    for i, ch in code[1 ..< code.high]:
      if i in [8, 13, 18, 23]:
        doAssert ch == '-', "expected a dash at offset " & $i & " of " & code
      else:
        doAssert ch in {'0' .. '9', 'A' .. 'F'},
          "an UpgradeCode is upper-case hex: " & code

  test "the seeded host file is the daemon's own template, byte for byte":
    # Every package seeds `runquotad.toml` from `packaging/etc/`, and the
    # daemon's `runquota config set` starts from `HostConfigTemplate` when
    # there is no file. Two templates would be two answers to "what does a
    # fresh host say"; and one the daemon's reader refused would make a
    # fresh install refuse to start.
    let packaged = readSource("packaging/etc/runquotad.toml")
    doAssert packaged == HostConfigTemplate,
      "packaging/etc/runquotad.toml differs from HostConfigTemplate in " &
      "runquota_daemon/host_config; regenerate it from the constant"
    let parsed = parseHostConfig(packaged, "packaging/etc/runquotad.toml")
    doAssert parsed.memoryBytes.isNone and parsed.cpuMilli.isNone and
      parsed.pools.len == 0,
      "the seeded file must set no budget: installing it changes nothing"

  test "the package provisions the host directory on Windows only":
    let distText = readSource("packaging/runquota_dist.nim")
    let recipe = readSource("packaging/repro.nim")
    doAssert "result.hostDirectories = runQuotaHostDirectories(targetOs)" in
      distText, "newRunQuotaDistribution no longer sets hostDirectories"
    doAssert quotedValueAfter(distText, "HostConfigTemplatePath* =",
      "the seeded file's build path") == "etc/runquotad.toml"
    doAssert quotedValueAfter(distText, "HostConfigFileName* =",
      "the seeded file's name") == extractFilename(hostConfigPath),
      "the MSI would seed a file the daemon does not read"
    # The POSIX conffile lands at /etc/runquota/<name>, which is where
    # `hostConfigPath` points off Windows.
    doAssert "component(crConfigFile, HostConfigTemplatePath," in distText and
      "subdir = \"runquota\"" in distText and
      "result.add(runQuotaConfigurationComponents(targetOs))" in recipe and
      "dist.components.add(runQuotaConfigurationComponents(targetOs))" in
        readSource("packaging/release_metadata.nim"),
      "the POSIX packages no longer ship /etc/runquota/runquotad.toml"
    # No installer writes a settings file into a host folder: the Windows
    # template is an example beside the program.
    doAssert "seedFiles: @[HostSeedFile" notin distText,
      "a host folder seeds a settings file again"
    doAssert "component(crConfigFile, HostConfigTemplatePath,\n      installName = HostConfigExampleName)" in
      distText, "the Windows example host file is no longer installed"
    doAssert "runquota-config" notin distText,
      "a host-file folder below ProgramData again"
    doAssert quotedValueAfter(distText, "HostConfigExampleName* =",
      "the example's name") == "runquotad.toml.example"
    let guid = quotedValueAfter(distText, "WindowsStateDirComponentGuid* =",
      "the host directory's component GUID")
    doAssert guid.len == 38 and guid[0] == '{' and guid[^1] == '}',
      "not a {GUID}: " & guid
    doAssert guid != quotedValueAfter(distText, "RunQuotaUpgradeCode* =",
      "the MSI upgrade code"), "a component GUID must not be the UpgradeCode"
