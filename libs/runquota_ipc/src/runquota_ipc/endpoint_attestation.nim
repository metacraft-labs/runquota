## The endpoint attestation moved to `runquota_core/endpoint_attestation`,
## so that `runquota_process` can use it without a path to `runquota_ipc`
## (see `libs/README.md`, "Library dependencies"). This module re-exports it
## unchanged, so every existing `import runquota_ipc/endpoint_attestation`
## keeps compiling and names the same symbols.

import runquota_core/endpoint_attestation
export endpoint_attestation
