## The Windows rules of the SQLite pool's file identity, on every platform.
##
## On Windows the pool reuses a connection only while the file's identity --
## volume serial and 128-bit file id, read through a handle that never blocks
## SQLite -- and its writability are unchanged. Before this, Windows had no
## identity at all, so every pooled call closed the idle connection and opened
## a new one. The system calls run only on Windows; what is decided from their
## results (``identityFromWindowsProbe``, ``sameIdentity``) is tested here.
##
## Test-double policy: the probe values are written by hand, standing in for
## what the Windows calls return, because the calls cannot run on this host.
## The behaviour on a real Windows store is the pool test
## (t_sqlite_pool_reuses_connections.nim), run on Windows.

import std/unittest

import runquota_core/file_identity

proc idBytes(low, high: uint64): array[16, uint8] =
  for i in 0 ..< 8:
    result[i] = uint8((low shr (8 * i)) and 0xff)
    result[8 + i] = uint8((high shr (8 * i)) and 0xff)

proc probe(low = 0x0001_0000_0000_1234'u64; high = 0'u64;
           write = poOpened; read = poNotTried; stable = true;
           haveId = true; serial = 0xabcd'u64): WindowsProbe =
  WindowsProbe(writeOpen: write, readOpen: read, stableIds: stable,
    haveId: haveId, volumeSerial: serial, fileId: idBytes(low, high))

suite "the Windows file identity of a pooled store":
  test "the identity handle never blocks SQLite: share read, write and delete":
    check IdentityShareMode == (FileShareRead or FileShareWrite or FileShareDelete)
    check (IdentityShareMode and FileShareDelete) != 0

  test "a writable file on a volume with stable ids is known and writable":
    let id = identityFromWindowsProbe(probe())
    check id.known
    check id.writable
    check id.device == 0xabcd'u64
    check id.inode == 0x0001_0000_0000_1234'u64
    check id.inodeHigh == 0'u64

  test "a file whose write access is denied is known and NOT writable":
    let id = identityFromWindowsProbe(probe(write = poAccessDenied,
      read = poOpened))
    check id.known
    check not id.writable
    # ... so it never matches the writable identity it was opened with.
    check not sameIdentity(id, identityFromWindowsProbe(probe()))

  test "denied write and a failed attributes open give no identity":
    check not identityFromWindowsProbe(probe(write = poAccessDenied,
      read = poOther)).known

  test "a sharing violation or a missing file gives no identity":
    check not identityFromWindowsProbe(probe(write = poOther)).known

  test "a volume without stable file ids gives no identity":
    # FAT/exFAT: a replacement can take the deleted file's index at once.
    check not identityFromWindowsProbe(probe(stable = false)).known

  test "no file id, or an all-zero one, gives no identity":
    check not identityFromWindowsProbe(probe(haveId = false)).known
    check not identityFromWindowsProbe(probe(low = 0, high = 0)).known

  test "128-bit ids: files differing only in the high 64 bits differ (ReFS)":
    let a = identityFromWindowsProbe(probe(low = 7, high = 1))
    let b = identityFromWindowsProbe(probe(low = 7, high = 2))
    check a.known and b.known
    check not sameIdentity(a, b)
    check sameIdentity(a, identityFromWindowsProbe(probe(low = 7, high = 1)))

  test "an index reused at once, with a new sequence number, differs (NTFS)":
    # NTFS: the low 48 bits are the record index, the next 16 its sequence.
    let old = identityFromWindowsProbe(probe(low = (3'u64 shl 48) or 42))
    let replacement = identityFromWindowsProbe(probe(low = (4'u64 shl 48) or 42))
    check not sameIdentity(old, replacement)

  test "another volume with the same file id differs":
    check not sameIdentity(identityFromWindowsProbe(probe(serial = 1)),
      identityFromWindowsProbe(probe(serial = 2)))

  test "an unknown identity matches nothing, itself included (today's behaviour)":
    let unknown = FileIdentity(known: false)
    check not sameIdentity(unknown, unknown)
    check not sameIdentity(unknown, identityFromWindowsProbe(probe()))
