# runquota_zstd

zstd for RunQuota: one frame decompressed into a file under a size limit
enforced while decompressing (the fleet hub's ingest), and one frame made
from a string (the fleet shipper). zstd's own C sources are vendored under
`src/runquota_zstd/vendor/zstd/` at a pinned release (see `VENDORED.md`
there) and compiled into whatever links this module, so no platform needs a
`libzstd` at build time or at run time.
