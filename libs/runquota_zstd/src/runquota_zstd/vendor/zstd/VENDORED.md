# Vendored zstd

- **Project:** Zstandard, <https://github.com/facebook/zstd>
- **Release:** v1.5.7, from
  <https://github.com/facebook/zstd/releases/download/v1.5.7/zstd-1.5.7.tar.gz>
- **sha256 of that archive:**
  `eb33e51f49a15e023950cd7825ca74a4a2b43db8354825ac24fc1b7ee09e6fa3`, which
  matches the `zstd-1.5.7.tar.gz.sha256` published with the release. (Both
  come from the same release page, so this shows the copy is intact, not
  who made it.)
- **License:** zstd is dual-licensed, BSD or GPLv2; RunQuota uses it under
  the BSD license, kept here as `LICENSE`.

## What is kept

From the archive's `lib/`: `zstd.h`, `zstd_errors.h`, and every `.c` and `.h`
file of `common/`, `compress/` and `decompress/`, unmodified. Left out:
`dictBuilder/`, `legacy/`, `deprecated/`, `dll/`, the build files, and
`decompress/huf_decompress_amd64.S`; the module builds with
`ZSTD_DISABLE_ASM`, so every platform's C compiler builds the same C code.

## Updating

Replace the files above with those of a newer release, update the release,
URL and sha256 here, and run the hub's tests (`hub-tests/t_hub_zstd.nim`)
and the shipper's.
