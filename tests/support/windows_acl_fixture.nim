## Windows ACL fixtures for the host-state-directory trust tests, built and
## read with the operating system's OWN tools rather than with the code
## under test.
##
## THE POINT IS INDEPENDENCE. The POSIX arm of these tests builds its
## fixtures with `chmod` and reads them back with `lstat`, neither of which
## is RunQuota code. The Windows equivalents are `icacls` (which writes a
## DACL the way an operator does), `whoami` (which says who this process
## is) and .NET's ACL API through PowerShell (which says who owns a path).
## A fixture built through `runquota_ipc` and then judged by `runquota_ipc`
## would prove only that the library agrees with itself.
##
## Every helper FAILS LOUDLY -- `doAssert` with the tool's own output --
## rather than returning a fixture that silently is not what it claims:
## a directory that was meant to be world-writable and is not would turn
## a refusal test into an acceptance.

import std/strutils

const operatorPathExt* = ".COM;.EXE;.BAT;.CMD"
  ## ``cmd.exe``'s own default ``PATHEXT``: the extensions it tries for a
  ## bare command name such as ``icacls``.

proc operatorCmdEnvironment*(parent: openArray[(string, string)];
    systemRoot: string): seq[(string, string)] =
  ## The environment ``runCmdLine`` gives ``cmd.exe``: the parent's
  ## variables, except ``PATH`` and ``PATHEXT``: ``PATH`` is the Windows
  ## system directories (``<systemRoot>\System32``, ``<systemRoot>`` and
  ## ``<systemRoot>\System32\Wbem``), where the tools a printed command
  ## names live (``icacls``; ``mkdir`` and ``mklink`` are built into
  ## ``cmd.exe``), and ``PATHEXT`` is `operatorPathExt`. A refusal that
  ## starts printing a tool from elsewhere must add its directory here.
  ## Pure, so its text is tested on every platform.
  ##
  ## WHY NOT THE PARENT'S PATH. The operator command a refusal prints names
  ## ``icacls`` bare, and ``cmd.exe`` finds it through ``PATH``. What the
  ## parent's ``PATH`` holds depends on how the test was started: under
  ## ``pwsh`` and ``repro test`` it was searchable, but started from MSYS
  ## bash inside ``repro exec`` the same lookup failed (``'icacls' is not
  ## recognized ...``) although the system directory had been put first.
  ## The lookup the test exercises is the operator's, not whatever the
  ## launching shell left, so the search list is built here, never
  ## inherited or appended to. The other variables are kept: the printed
  ## command may expand ``%USERDOMAIN%\%USERNAME%``.
  ##
  ## Windows reads variable names case-insensitively, so every spelling of
  ## ``PATH`` / ``PATHEXT`` in ``parent`` (``Path``, ``PATH``, ...) is
  ## dropped, and each is written once.
  doAssert systemRoot.len > 0 and '"' notin systemRoot and ';' notin systemRoot,
    "not a Windows system root: " & systemRoot
  # Join without doubling a separator, and never strip one: a drive root
  # (`D:\`) must stay `D:\`, because a bare `D:` names D's current directory.
  let sub = (if systemRoot[^1] in {'\\', '/'}: systemRoot
             else: systemRoot & "\\")
  for (key, value) in parent:
    if cmpIgnoreCase(key, "PATH") != 0 and cmpIgnoreCase(key, "PATHEXT") != 0:
      result.add((key, value))
  result.add(("PATH", sub & "System32;" & systemRoot & ";" & sub &
    "System32\\Wbem"))
  result.add(("PATHEXT", operatorPathExt))

when defined(windows):
  import std/[os, osproc, strtabs]

  proc systemTool(name: string): string =
    ## A Windows system tool by ABSOLUTE path, never by PATH lookup. A dev
    ## shell can put Git for Windows' `/usr/bin` ahead of `System32`, and
    ## its coreutils `whoami` rejects `/user` as an extra operand -- a
    ## fixture that asked PATH would be judged by whichever tool won.
    let root = getEnv("SystemRoot", r"C:\Windows")
    for candidate in [root / "System32" / name,
        root / "System32" / "WindowsPowerShell" / "v1.0" / name]:
      if fileExists(candidate):
        return candidate
    doAssert false, "no " & name & " under " & root
    ""

  proc runTool(command: string; args: openArray[string]): (int, string) =
    ## Runs a system tool with its arguments passed as given, stderr folded
    ## into the output, and returns (exit code, output).
    ##
    ## `execCmdEx`, NOT `startProcess` + `outputStream.readAll`: on Windows
    ## the latter returned the first byte of `whoami /fo csv` -- a lone `"`
    ## -- and nothing else, which a fixture would read as an empty answer.
    var all = @[systemTool(command)]
    for arg in args:
      all.add(arg)
    let (output, code) = execCmdEx(quoteShellCommand(all),
      options = {poStdErrToStdOut})
    (code, output)

  proc runCmdLine*(commandLine: string): (int, string) =
    ## Runs ``commandLine`` through ``cmd.exe`` EXACTLY as an operator who
    ## pasted it would. ``/s`` strips only the outer quotes this adds, so
    ## the quotes inside the line reach ``cmd`` untouched -- which is what
    ## lets a test run the very string a refusal printed.
    let cmd = systemTool("cmd.exe")
    # The printed operator command names Windows' icacls bare: search for
    # it the way the operator's cmd does (`operatorCmdEnvironment`), never
    # with the launching shell's PATH. The command is passed verbatim and
    # the parent's own environment is left unchanged.
    var parent: seq[(string, string)]
    for key, value in envPairs():
      parent.add((key, value))
    let childEnv = newStringTable(modeCaseInsensitive)
    for (key, value) in operatorCmdEnvironment(parent,
        cmd.parentDir.parentDir):
      childEnv[key] = value
    let (output, code) = execCmdEx("\"" & cmd &
      "\" /d /s /c \"" & commandLine & "\"", options = {poStdErrToStdOut},
      env = childEnv)
    (code, output)

  proc icacls*(path: string; args: openArray[string]) =
    ## ``icacls <path> <args...>``, which must succeed.
    var all = @[path]
    for arg in args:
      all.add(arg)
    let (code, output) = runTool("icacls.exe", all)
    doAssert code == 0, "icacls " & all.join(" ") & " failed (" & $code &
      "): " & output

  proc currentUserSid*(): string =
    ## This process's user SID, as ``whoami /user`` reports it.
    let (code, output) = runTool("whoami.exe", ["/user", "/fo", "csv", "/nh"])
    doAssert code == 0, "whoami /user failed: " & output
    # "DOMAIN\name","S-1-5-21-..."
    let fields = output.strip().split(',')
    doAssert fields.len == 2, "unexpected whoami output: " & output
    result = fields[1].strip(chars = {'"', ' ', '\r', '\n'})
    doAssert result.startsWith("S-1-"), "unexpected whoami SID: " & output

  proc powershell(script: string): string =
    ## Windows PowerShell running one script, which must succeed. .NET's own
    ## ``System.IO.Directory`` ACL calls are used rather than the
    ## ``Get-Acl`` / ``Set-Acl`` cmdlets: those live in a module that a
    ## ``PSModulePath`` inherited from PowerShell 7 can make unloadable, and
    ## a fixture that depends on the caller's shell is not a fixture.
    let (code, output) = runTool("powershell.exe",
      ["-NoProfile", "-NonInteractive", "-Command", script])
    doAssert code == 0, "powershell " & script & " failed: " & output
    output.strip()

  proc psQuote(path: string): string =
    "'" & path.replace("'", "''") & "'"

  proc ownerSidOf*(path: string): string =
    ## The owner of ``path`` as a SID, as .NET's ACL API reads it.
    result = powershell("[System.IO.Directory]::GetAccessControl(" &
      psQuote(path) &
      ").GetOwner([System.Security.Principal.SecurityIdentifier]).Value")
    doAssert result.startsWith("S-1-"), "unexpected owner for " & path &
      ": " & result

  proc setNullDacl*(path: string) =
    ## Replaces ``path``'s DACL with a NULL one -- ``D:NO_ACCESS_CONTROL``,
    ## which Windows reads as "Everyone: full control". Change only the DACL:
    ## the one-argument overload also marks the audit ACL for persistence,
    ## which requires SeSecurityPrivilege even though this fixture sets none.
    discard powershell(
      "$s = New-Object System.Security.AccessControl.DirectorySecurity; " &
      "$s.SetSecurityDescriptorSddlForm('D:NO_ACCESS_CONTROL', " &
      "[System.Security.AccessControl.AccessControlSections]::Access); " &
      "[System.IO.Directory]::SetAccessControl(" & psQuote(path) & ", $s)")

  proc setDaclSddl*(path, sddl: string) =
    ## Replaces ``path``'s DACL with ``sddl`` (``D:...``), the way Windows
    ## Installer's ``MsiLockPermissionsEx`` does for a package's folder.
    ## Only the DACL, for the reason ``setNullDacl`` gives.
    discard powershell(
      "$s = New-Object System.Security.AccessControl.DirectorySecurity; " &
      "$s.SetSecurityDescriptorSddlForm(" & psQuote(sddl) & ", " &
      "[System.Security.AccessControl.AccessControlSections]::Access); " &
      "[System.IO.Directory]::SetAccessControl(" & psQuote(path) & ", $s)")

  proc restrictToOwnerAndSystem*(path: string) =
    ## The DACL "this daemon owns and nobody else can write": inheritance
    ## removed, full control for this user, SYSTEM and Administrators, and
    ## nothing for anyone else.
    icacls(path, ["/inheritance:r", "/grant:r",
      "*" & currentUserSid() & ":(OI)(CI)F", "*S-1-5-18:(OI)(CI)F",
      "*S-1-5-32-544:(OI)(CI)F"])

  proc grantUsersCreate*(path: string) =
    ## EXACTLY what ``C:\ProgramData`` hands every directory created under
    ## it: ``BUILTIN\Users:(CI)(WD,AD,WEA,WA)`` -- any local user may add
    ## files and subdirectories. This is the ACE the observed host carried.
    icacls(path, ["/grant", "*S-1-5-32-545:(CI)(WD,AD,WEA,WA)"])
