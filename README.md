# RunQuota

> Local resource lease coordinator for concurrent process trees. Manages CPU, memory, and I/O quotas to prevent host oversubscription during parallel builds, tests, and heavy daemon workloads.

📖 **Documentation: <https://metacraft-labs.github.io/runquota/>** — complete user guide, daemon configuration, CLI reference, and observation store guide.

## Installation

### Package managers

RunQuota is published across official Metacraft package repositories:

- **Debian / Ubuntu** (x86_64 only): add the signed repository, then install.
  ```bash
  curl -fsSLo metacraft-labs-archive-keyring.asc https://deb.metacraft-labs.com/keys/metacraft-labs-archive-keyring.asc
  gpg --show-keys --with-fingerprint metacraft-labs-archive-keyring.asc
  # It must print: 22F8 0A4A 65B0 8E36 AEA8  9F57 E127 BF3A C4CE 1719
  sudo install -m 0644 metacraft-labs-archive-keyring.asc /usr/share/keyrings/
  sudo tee /etc/apt/sources.list.d/metacraft-labs.sources <<'EOF'
  Types: deb
  URIs: https://deb.metacraft-labs.com
  Suites: stable
  Components: main
  Signed-By: /usr/share/keyrings/metacraft-labs-archive-keyring.asc
  EOF
  sudo apt-get update
  sudo apt-get install -y runquota
  ```
- **Fedora / RHEL** (x86_64 only): add the signed repository, then install.
  ```bash
  sudo tee /etc/yum.repos.d/metacraft-labs.repo <<'EOF'
  [metacraft-labs]
  name=Metacraft Labs
  baseurl=https://rpm.metacraft-labs.com
  enabled=1
  gpgcheck=1
  repo_gpgcheck=1
  gpgkey=https://rpm.metacraft-labs.com/rpmkey.pub
  EOF
  sudo dnf install runquota
  ```
  On the first install `dnf` asks to import the repository key. Accept it only if
  its fingerprint is `22F8 0A4A 65B0 8E36 AEA8 9F57 E127 BF3A C4CE 1719`.
- **macOS (Homebrew)** (Apple silicon):
  ```bash
  brew tap metacraft-labs/metacraft
  brew install runquota
  ```
- **Windows**: There is no Windows package at the moment.
- **Nix** (x86_64 Linux, Apple silicon macOS):
  ```bash
  nix profile install github:metacraft-labs/nixpkgs/nixpkgs-unstable-metacraft#runquota
  ```

Direct binary archives and release checksums are available on [GitHub Releases](https://github.com/metacraft-labs/runquota/releases).

## Quick Start

### Starting the daemon

RunQuota operates via a background coordinator daemon (`runquotad`) managing the machine's resource pools:

```bash
runquotad
```

It reads the host's budget file, `/etc/runquota/runquotad.toml`; no file there
means the built-in defaults. A file named with `--host-config PATH` must exist.

### Acquiring a lease

Wrap resource-intensive commands to run under managed quotas:

```bash
runquota run --width 4 -- ninja -C build
```

Query current machine usage and active leases:

```bash
runquota status
```

`runquota --help` lists every verb, and `runquota VERB --help` prints one
verb's flags, exit statuses and output. An unknown verb exits 2.

## Documentation

- **[The RunQuota Book](https://metacraft-labs.github.io/runquota/)** (source in `docs/book-isonim/`):
  - [Getting Started & Core Concepts](https://metacraft-labs.github.io/runquota/getting_started/concepts)
  - [Provisioning a Host](https://metacraft-labs.github.io/runquota/getting_started/provisioning)
  - [Daemon Operation](https://metacraft-labs.github.io/runquota/usage_guide/daemon)
  - [CLI Reference](https://metacraft-labs.github.io/runquota/usage_guide/cli)
  - [Observation Store & Analytics](https://metacraft-labs.github.io/runquota/usage_guide/observations)
  - [Troubleshooting](https://metacraft-labs.github.io/runquota/reference/troubleshooting)
- **Implementer & Contributor Notes**:
  - [`docs/database.md`](docs/database.md) — observation store design and schema.
  - [`docs/releasing.md`](docs/releasing.md) — packaging and release procedures.
- **Developer Instructions**: See [`AGENTS.md`](AGENTS.md).

## License

MIT
