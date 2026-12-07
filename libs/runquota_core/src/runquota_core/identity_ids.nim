## The identity chain's content addresses.
##
## The observation store records a hardware identity, a repository, a task
## and a project each as a row of its own, referenced by id from every
## event (``docs/database.md``, "The identity chain"). Each id is a CONTENT
## ADDRESS, so any reporter computes it with no round trip, caches it and
## sends only the id:
##
##   ``sha256:`` + the 64 lowercase hex digits of the SHA-256 of a version
##   tag on the first line, then one field per line written as
##   ``name=<byte length>:<value>``.
##
## The length prefix is what keeps a value from forging a field boundary:
## a value holding ``\n`` and ``x=1:`` still encodes differently from two
## fields. ``hardware_id`` is the observation store's ``profileHash``,
## unchanged; this module computes the other three and canonicalizes the
## remote a repository's id is computed from.
##
## THE ENCODINGS MUST NOT CHANGE. Ids are persisted, merged and shipped to
## the fleet store. A changed field set or rule is a new version tag, which
## yields new ids: a visible transition, never a silent collision.
## ``tests/unit/t_identity_ids.nim`` pins them.
##
## Lives in ``runquota_core`` because both the client library (which
## computes ids) and the store and daemon (which recompute and check them)
## need exactly the same code, and the store does not import the protocol.

import std/[algorithm, options, strutils]

import ./sha256

const
  IdentityIdPrefix* = "sha256:"
  IdentityIdLen* = IdentityIdPrefix.len + 64
    ## 71: every id this module computes has exactly this length.

  RepositoryTag* = "runquota-repository/1"
  TaskTag* = "runquota-task/1"
  ProjectTag* = "runquota-project/1"

  MaxIdentityIdBytes* = 128
    ## The longest id the wire carries: room for a content address (71
    ## bytes) and for a later, longer version tag, but not for an
    ## unbounded string a peer could make a daemon hold.
  MaxCanonicalRemoteBytes* = 512
  MaxTaskKindBytes* = 32
  MaxTaskNameBytes* = 512
  MaxProjectNameBytes* = 256

  LocalRemotePrefix* = "local:"

  CaseInsensitivePathHosts = ["github.com"]
    ## Rule version 1: the hosts whose repository paths are compared
    ## without case. Adding a host changes ids, so it is a new tag.

proc identityEncoding*(tag: string;
                       fields: openArray[(string, string)]): string =
  ## The exact bytes an id digests.
  result = tag
  for (name, value) in fields:
    result.add('\n')
    result.add(name)
    result.add('=')
    result.add($value.len)
    result.add(':')
    result.add(value)

proc contentAddress*(tag: string;
                     fields: openArray[(string, string)]): string =
  IdentityIdPrefix & sha256Hex(identityEncoding(tag, fields))

proc isLowerHex(text: string): bool =
  for ch in text:
    if ch notin {'0'..'9', 'a'..'f'}:
      return false
  true

proc isIdentityId*(text: string): bool =
  ## ``sha256:`` and 64 lowercase hex digits: the shape of every id this
  ## module computes. A redaction token or an ``hmac:`` id is not one.
  text.len == IdentityIdLen and text.startsWith(IdentityIdPrefix) and
    isLowerHex(text[IdentityIdPrefix.len .. ^1])

proc repositoryId*(canonicalRemote: string): string =
  contentAddress(RepositoryTag, [("canonical_remote", canonicalRemote)])

proc taskId*(repositoryId, kind, name: string): string =
  contentAddress(TaskTag,
    [("repository_id", repositoryId), ("kind", kind), ("name", name)])

proc projectId*(name: string): string =
  contentAddress(ProjectTag, [("name", name)])

proc hasControl(text: string): bool =
  for ch in text:
    if ord(ch) < 0x20 or ord(ch) == 0x7f:
      return true
  false

proc validTaskContent*(kind, name: string): bool =
  ## A task's declared content is within its bounds. ``kind`` is a short
  ## word (``test``, ``action``, ...), so control bytes are refused in it;
  ## ``name`` is the client's stable name for the task, never a path, which
  ## the daemon cannot check and the client owes.
  kind.len in 1 .. MaxTaskKindBytes and not hasControl(kind) and
    name.len in 1 .. MaxTaskNameBytes

proc validProjectName*(name: string): bool =
  ## Empty is "no project declared", never a project.
  name.len in 1 .. MaxProjectNameBytes

# ---------------------------------------------------------------------------
# Canonical remote, rule version 1
# ---------------------------------------------------------------------------

proc schemeEnd(remote: string): int =
  ## The index just past ``<scheme>://``, or -1 when there is none. A
  ## scheme is a letter followed by letters, digits, ``+``, ``.`` or ``-``
  ## (RFC 3986 § 3.1).
  let marker = remote.find("://")
  if marker <= 0:
    return -1
  if remote[0] notin Letters:
    return -1
  for ch in remote[0 ..< marker]:
    if ch notin Letters + Digits + {'+', '.', '-'}:
      return -1
  marker + 3

proc trimPath(path: string): string =
  ## Trailing ``/`` and ``.git`` suffixes, every one of them, in any order,
  ## and leading ``/``. Removing them until none is left (rather than one
  ## ``.git``) is what makes the result a fixed point: canonicalizing it
  ## again changes nothing, which is the daemon's check.
  result = path
  while true:
    if result.endsWith('/'):
      result.setLen(result.len - 1)
    elif result.endsWith(".git"):
      result.setLen(result.len - 4)
    else:
      break
  while result.startsWith('/'):
    result = result[1 .. ^1]

proc validHost(host: string): bool =
  ## A host name (letters, digits, ``.``, ``-``, ``_``) or a bracketed IP
  ## literal (``[`` hex digits, ``:`` and ``.`` ``]``). Anything else --
  ## a second ``:``, a stray ``@``, a ``local:`` -- is not a host, and the
  ## remote is then treated as having none (RFC 3986 § 3.2.2).
  if host.len == 0:
    return false
  if host[0] == '[':
    if host.len < 3 or host[^1] != ']':
      return false
    for ch in host[1 ..< ^1]:
      if ch notin HexDigits + {':', '.'}:
        return false
    return true
  for ch in host:
    if ch notin Letters + Digits + {'.', '-', '_'}:
      return false
  true

proc assemble(host, path: string): Option[string] =
  let host = host.toLowerAscii
  if not validHost(host):
    return none(string)
  var path = trimPath(path)
  if host in CaseInsensitivePathHosts:
    path = path.toLowerAscii
  some(if path.len == 0: host else: host & "/" & path)

proc hostOfAuthority(authority: string): string =
  ## The host of ``[user[:password]@]host[:port]``: credentials and port
  ## removed. A bracketed IPv6 literal keeps its brackets.
  var rest = authority
  let at = rest.rfind('@')
  if at >= 0:
    rest = rest[at + 1 .. ^1]
  if rest.startsWith('['):
    let close = rest.find(']')
    return (if close < 0: rest else: rest[0 .. close])
  let colon = rest.rfind(':')
  if colon >= 0 and rest[colon + 1 .. ^1].allCharsInSet(Digits):
    rest = rest[0 ..< colon]
  rest

proc canonicalRemote*(remote: string): Option[string] =
  ## The canonical form of a remote URL, rule version 1, or ``none`` when
  ## the remote is local -- a ``file://`` URL, a path, or nothing at all --
  ## and the repository is named by ``localRemote`` instead.
  ##
  ## The scheme, credentials, port, a trailing ``/`` and a trailing ``.git``
  ## are removed, an SCP-style ``user@host:owner/name`` becomes
  ## ``host/owner/name``, and the host is lowercased. The path is
  ## lowercased only on the hosts version 1 lists (``github.com``). The
  ## shapes follow git's own reading of a remote
  ## (https://git-scm.com/docs/git-clone#_git_urls): ``://`` makes a URL,
  ## else a ``:`` before the first ``/`` makes the SCP form, else it is a
  ## path.
  if remote.len == 0 or hasControl(remote):
    return none(string)
  let afterScheme = schemeEnd(remote)
  if afterScheme >= 0:
    if remote[0 ..< afterScheme - 3].toLowerAscii == "file":
      return none(string)
    let rest = remote[afterScheme .. ^1]
    let slash = rest.find('/')
    let authority = if slash < 0: rest else: rest[0 ..< slash]
    let path = if slash < 0: "" else: rest[slash + 1 .. ^1]
    return assemble(hostOfAuthority(authority), path)
  # Not a URL. A path starts with `/`, `.` or `~`, or is a Windows drive
  # path (`C:\x`, `C:/x`), or has no `:` before its first `/`.
  if remote[0] in {'/', '.', '~', '\\'}:
    return none(string)
  let slash = remote.find('/')
  # A bracketed host (`[::1]:path`, `user@[::1]:path`) holds colons of its
  # own; the separating `:` is the one right after its `]`.
  let bracket = remote.find('[')
  let firstColon = remote.find(':')
  var colon = -1
  if bracket >= 0 and (slash < 0 or bracket < slash) and
      (firstColon < 0 or bracket < firstColon):
    let close = remote.find(']', bracket)
    if close < 0 or close + 1 >= remote.len or remote[close + 1] != ':':
      return none(string)
    colon = close + 1
  else:
    colon = remote.find(':')
  if colon < 0 or (slash >= 0 and slash < colon):
    return none(string)
  if colon == 1 and remote[0] in Letters:
    return none(string)
  let authority = remote[0 ..< colon]
  let at = authority.rfind('@')
  let host = if at >= 0: authority[at + 1 .. ^1] else: authority
  assemble(host, remote[colon + 1 .. ^1])

proc isCommitHash(text: string): bool =
  text.len in [40, 64] and isLowerHex(text)

proc localRemote*(rootCommits: openArray[string]): string =
  ## ``local:`` and the repository's root commit, the smallest by hash when
  ## there are several, for a repository whose remote is local. Empty when
  ## no root is a commit hash -- a shallow clone, whose earliest commit is a
  ## graft, has none -- and the caller then declares the empty repository.
  var roots: seq[string] = @[]
  for commit in rootCommits:
    if isCommitHash(commit):
      roots.add(commit)
  if roots.len == 0:
    return ""
  roots.sort()
  LocalRemotePrefix & roots[0]

proc isCanonicalRemote*(value: string): bool =
  ## What the daemon checks of a declared ``canonical_remote``: the empty
  ## repository, a ``local:`` commit hash, or a remote that canonicalizing
  ## again leaves unchanged. It cannot check which remote the client chose
  ## or that a ``local:`` hash is really the root; a client that chooses
  ## differently splits a repository's history across two ids, in the
  ## visible direction.
  if value.len == 0:
    return true
  if value.len > MaxCanonicalRemoteBytes:
    return false
  if value.startsWith(LocalRemotePrefix):
    return isCommitHash(value[LocalRemotePrefix.len .. ^1])
  # A canonical value has no scheme; give it one so it parses as a URL, and
  # compare. Credentials, a port, case or a `.git` would not survive.
  let again = canonicalRemote("ssh://" & value)
  again.isSome and again.get == value
