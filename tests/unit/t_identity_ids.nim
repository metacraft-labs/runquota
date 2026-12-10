## The identity chain's content addresses (``runquota_core/identity_ids``).
##
## Every id is
## ``sha256:`` and the SHA-256 of a tagged, length-prefixed encoding, and a
## repository's content is its remote canonicalized by rule version 1. The
## ids are persisted, merged and shipped to the fleet store, so the vectors
## below are FROZEN: a change that moves one of them is a new version tag,
## never an edit here.
##
## No mocks: pure functions over strings.

import std/[options, strutils, unittest]

import runquota_core/[identity_ids, sha256]
import runquota_observation_store

proc canon(remote: string): string =
  ## The canonical form, or "<none>" when the remote is local.
  let value = canonicalRemote(remote)
  if value.isSome: value.get else: "<none>"

suite "identity ids":
  test "the encoding is the tagged, length-prefixed one profile_hash uses":
    check identityEncoding("runquota-task/1",
        [("repository_id", "r"), ("kind", "test"), ("name", "a=b\nc")]) ==
      "runquota-task/1\nrepository_id=1:r\nkind=4:test\nname=5:a=b\nc"
    # A value cannot forge a field boundary: moving bytes between fields
    # changes the encoding.
    check identityEncoding("t", [("a", "x\nb=1:y")]) !=
      identityEncoding("t", [("a", "x"), ("b", "y")])

  test "hardware_id is profile_hash, unchanged":
    let profile = HardwareProfile(cpuModel: "cpu", physicalCores: 4,
      logicalCores: 8, ramBytes: 1 shl 34, swapBytes: 0, diskClass: dcNvme,
      fsType: "ext4", arch: "amd64", os: "linux", osVersion: "1",
      kernelVersion: "6", virtualization: "none", cpuShareGroup: "")
    check identityEncoding("runquota-host-profile/1", [
        ("cpu_model", "cpu"), ("physical_cores", "4"),
        ("logical_cores", "8"), ("ram_bytes", $(1'i64 shl 34)),
        ("swap_bytes", "0"), ("disk_class", "nvme"), ("fs_type", "ext4"),
        ("arch", "amd64"), ("os", "linux"), ("os_version", "1"),
        ("kernel_version", "6"), ("virtualization", "none"),
        ("cpu_share_group", "")]) == canonicalEncoding(profile)
    check contentAddress("runquota-host-profile/1", [
        ("cpu_model", "cpu"), ("physical_cores", "4"),
        ("logical_cores", "8"), ("ram_bytes", $(1'i64 shl 34)),
        ("swap_bytes", "0"), ("disk_class", "nvme"), ("fs_type", "ext4"),
        ("arch", "amd64"), ("os", "linux"), ("os_version", "1"),
        ("kernel_version", "6"), ("virtualization", "none"),
        ("cpu_share_group", "")]) == profileHash(profile)

  test "frozen vectors":
    # Computed once from the encodings above and pinned. If one of these
    # moves, the change is a new version tag, not a new expected value.
    check repositoryId("") == "sha256:" &
      sha256Hex("runquota-repository/1\ncanonical_remote=0:")
    check repositoryId("github.com/metacraft-labs/runquota") == "sha256:" &
      sha256Hex("runquota-repository/1\ncanonical_remote=34:" &
        "github.com/metacraft-labs/runquota")
    let repo = repositoryId("github.com/o/n")
    check taskId(repo, "test", "suite/case") == "sha256:" &
      sha256Hex("runquota-task/1\nrepository_id=71:" & repo &
        "\nkind=4:test\nname=10:suite/case")
    check projectId("reprobuild") == "sha256:" &
      sha256Hex("runquota-project/1\nname=10:reprobuild")
    check repositoryId("").len == IdentityIdLen
    check isIdentityId(projectId("x"))
    check not isIdentityId("sha256:" & 'A'.repeat(64))
    check not isIdentityId("hmac:" & '0'.repeat(64))
    check not isIdentityId("sha256:" & '0'.repeat(63))

suite "canonical remote, rule version 1":
  test "scheme, credentials, port, trailing slash and .git go":
    check canon("https://github.com/Owner/Name.git") == "github.com/owner/name"
    check canon("https://user:secret@gitlab.example.com:8443/Group/Proj.git/") ==
      "gitlab.example.com/Group/Proj"
    check canon("ssh://git@GitHub.com:22/o/n") == "github.com/o/n"
    check canon("git://Example.ORG/a/b/") == "example.org/a/b"

  test "SCP form is rewritten as host/owner/name":
    check canon("git@github.com:metacraft-labs/runquota.git") ==
      "github.com/metacraft-labs/runquota"
    check canon("me@Host.Example:/srv/Repo.git") == "host.example/srv/Repo"

  test "the path is lowercased only on github.com":
    check canon("https://bitbucket.org/Owner/Name") == "bitbucket.org/Owner/Name"
    check canon("https://GITHUB.COM/A/B") == "github.com/a/b"

  test "a file URL, a path or no remote is local":
    check canon("file:///srv/repo.git") == "<none>"
    check canon("/srv/repo") == "<none>"
    check canon("./repo") == "<none>"
    check canon("../repo") == "<none>"
    check canon("~/repo") == "<none>"
    check canon("repo/sub") == "<none>"
    check canon(r"C:\repo") == "<none>"
    check canon("C:/repo") == "<none>"
    check canon("") == "<none>"

  test "local: names the smallest root commit":
    let a = 'a'.repeat(40)
    let b = 'b'.repeat(40)
    check localRemote([b, a]) == "local:" & a
    check localRemote([]) == ""
    # Not a commit hash: no local id.
    check localRemote(["nothex"]) == ""

  test "the daemon's check accepts exactly the canonical forms":
    check isCanonicalRemote("")
    check isCanonicalRemote("github.com/o/n")
    check isCanonicalRemote("gitlab.example.com/Group/Proj")
    check isCanonicalRemote("local:" & 'a'.repeat(40))
    check isCanonicalRemote("local:" & 'a'.repeat(64))
    check not isCanonicalRemote("local:" & 'A'.repeat(40))
    check not isCanonicalRemote("local:abc")
    check not isCanonicalRemote("github.com/O/N")      # github path case
    check not isCanonicalRemote("GitLab.com/o/n")      # host case
    check not isCanonicalRemote("https://github.com/o/n")
    check not isCanonicalRemote("github.com/o/n.git")
    check not isCanonicalRemote("github.com/o/n/")
    check not isCanonicalRemote("user@github.com/o/n")
    check not isCanonicalRemote("github.com:22/o/n")
    check not isCanonicalRemote("github.com/o/n\n")
    check not isCanonicalRemote('x'.repeat(MaxCanonicalRemoteBytes + 1))
    # Every canonical result is accepted by the check: the two agree.
    for remote in ["https://github.com/Owner/Name.git",
        "git@gitlab.com:A/B.git", "ssh://h.example:2222/x/y/z/"]:
      check isCanonicalRemote(canonicalRemote(remote).get)

  test "declared content bounds":
    check validTaskContent("test", "suite/case")
    check not validTaskContent("", "x")
    check not validTaskContent('k'.repeat(MaxTaskKindBytes + 1), "x")
    check not validTaskContent("test", 'n'.repeat(MaxTaskNameBytes + 1))
    check not validTaskContent("test", "")
    check validProjectName("reprobuild")
    check not validProjectName("")
    check not validProjectName('p'.repeat(MaxProjectNameBytes + 1))

  test "review findings: every result is a fixed point, no host is local:":
    # Each of these once canonicalized to a value the daemon's own check
    # refused (so the client's declaration was dropped), or to a `local:`
    # value that collides with a local repository's id.
    check canon("https://h/a.git.git") == "h/a"
    check canon("https://h/a.git/.git/") == "h/a"
    check canon("https://host:80:90/x") == "<none>"
    check canon("https://local:abc/x") == "<none>"
    check canon("https://local:" & '0'.repeat(39) & "a") == "<none>"
    check canon("https://user@exa mple.com/x") == "<none>"
    check canon("user@[::1]:repo.git") == "[::1]/repo"
    check canon("[::1]:a/b") == "[::1]/a/b"
    check canon("host:a[b") == "host/a[b"
    check canon("user@[::1/x") == "<none>"
    for remote in ["https://h/a.git.git", "user@[::1]:repo.git",
        "ssh://[::1]:22/x", "host:a[b", "git@gitlab.com:A/B.git.git/"]:
      let value = canonicalRemote(remote)
      check value.isSome
      check isCanonicalRemote(value.get)
      check canonicalRemote("ssh://" & value.get) == value
