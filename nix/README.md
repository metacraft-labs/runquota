# Nix Support

Larger Nix expressions live here, so `flake.nix` stays a wiring file.

- `host-state.nix` — the two host-wide, daemon-owned directories, their owner,
  their group and their modes:
  - the **state** directory (`/var/db/runquota` on macOS, `/var/lib/runquota`
    on Linux, `0755`), duplicated from `hostWideStateDir` in
    `libs/runquota_observation_store/src/runquota_observation_store/identity.nim`;
  - the **rendezvous** directory (`/var/run/runquota` on macOS,
    `/run/runquota` on Linux, `0750`, group `runquota`), duplicated from
    `hostWideEndpointDir` in `libs/runquota_ipc/src/runquota_ipc.nim`.

  `tests/integration/t_host_identity_refusal.nim` asserts this file agrees with
  both. A directory provisioned somewhere the daemon does not look is an
  unprovisioned host with extra moving parts.
- `modules/runquotad-nixos.nix` — NixOS module, exposed as
  `nixosModules.runquotad`. Provisions **both** directories via
  `systemd.tmpfiles`, plus `StateDirectory=` / `RuntimeDirectory=`, then runs
  the daemon.
- `modules/runquotad-darwin.nix` — nix-darwin module, exposed as
  `darwinModules.runquotad`. Provisions **both** directories in an activation
  script, then runs the daemon under launchd.

Both modules put their own account in the group of every class socket whose
`socketGroup` names a group, because a daemon that binds its class sockets
itself can give a socket only a group it is in and refuses to start otherwise.
The NixOS module does it through `extraGroups`, and not under socket
activation, where systemd applies the group. The nix-darwin module, whose
daemon always binds its sockets, does it through `users.groups.<name>.members`;
nix-darwin manages only the groups in `users.knownGroups`, so the module fails
evaluation for a group not listed there. Its member entry merges with the
host's own: listing the daemon's account there too lists it twice, and
`lib.mkForce` on that group's `members` drops the module's entry.

Under socket activation the class sockets are systemd's, and a NixOS switch
never restarts a changed `.socket` unit, nor compares a service that is not
running (an idle socket-activated daemon). So the NixOS module adds
`runquotad-class-sockets.service`, a oneshot that stays active and is
restarted by a switch that changes any class socket's owner, group or mode:
it compares each class socket with its declaration and, for one that differs,
stops the daemon and restarts that socket unit. While the daemon runs, the
same change restarts it rather than reloading it, together with all of its
socket units, `runquotad.socket` included. Rolling back to a generation older
than this mechanism does not apply a class socket change; restart the daemon
and its socket units by hand. `nix/tests/class-socket-switch.nix`
(`checks.<linux system>.nixos-class-socket-switch`) is a NixOS VM test of both
cases; it is the only test here that boots a machine.

The daemon never creates either directory itself. A path any caller can create
is a path any caller can create *differently*, so the owner, the group and the
mode are decided once, by installation. For the rendezvous directory the group
matters most: membership in `runquota` is what the kernel admits clients by, so
a directory created by whichever process started first carries either nobody
(the daemon is unreachable) or the wrong population (anyone may participate).
See `docs/database.md` §"Provisioning the host-wide state directory and the rendezvous" for the
by-hand equivalent on hosts not managed by Nix, and §"When the group does not
exist: single-user mode" for what a host without a `runquota` group gets: a
`0700`/`0600` owner-only endpoint and a daemon that says so, rather than a
`0750` one whose group nothing verified.

## What has actually been evaluated

Both modules are put through their **real** module systems by
`checks.module-eval` in `flake.nix`, which forces the activation script
nix-darwin assembles (so a step that never reaches it fails the check), the
launchd job's script and `serviceConfig` values, the `runquota` account, the NixOS `systemd.tmpfiles` rules and the
unit's `serviceConfig`, and greps the resulting strings for the two directories,
their modes and the group. Run it with:

```sh
nix build .#checks.<system>.module-eval
```

The same check holds `nix/host-config.nix`, the host budget file both modules
render from `services.runquotad.hostConfig`, to the daemon's reader. The NixOS
evaluation sets every key the reader accepts (`nix/tests/host-config-full.nix`)
and its rendering must equal `nix/tests/host-config-full.toml`, which
`libs/runquota_daemon/tests/t_host_config_nix_module_covers_reader.nim` parses
with the reader. A key added to the reader therefore fails that test until the
module has an option for it. `nix/tests/render-host-config.nix` checks the
rendering and the refusals with nixpkgs' `lib` alone;
`scripts/check_nix_host_config.sh` runs it, and `just lint` runs that, so the
Nix half is held on every change without building the flake's check.

`nix-darwin` is not a direct input of this flake; the check reaches it through
`inputs.nixos-modules.inputs.nix-darwin`, and a full `darwinSystem` evaluation
succeeds through that path. Neither module has been *activated* on a real host
by this repository's tests. Apart from the NixOS VM test of a class socket
switch above, which activates the NixOS module in a VM, evaluation is what is
claimed here; the nix-darwin module has only been evaluated.
