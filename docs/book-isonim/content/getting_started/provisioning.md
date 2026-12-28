---
title: Provisioning a host
order: 2
---
# Provisioning a host

RunQuota uses two host-wide directories, and **it creates neither of them**.
They are made once, by an install step, before the daemon first runs. If you
have just installed RunQuota and something is refusing to work, this page is
almost certainly why.

| Directory | Linux | macOS | Windows |
|---|---|---|---|
| **Host state** — the host id and the observation store | `/var/lib/runquota` | `/var/db/runquota` | `C:\ProgramData\runquota` |
| **Rendezvous** — the socket the daemon listens on | `/run/runquota` | `/var/run/runquota` | *(none — named pipes)* |

Host state is mode `0755`. The rendezvous directory is `0750`, group
`runquota`, and the socket inside it is `0660`. On Windows there are no modes:
the host state directory must be owned by the daemon's account, SYSTEM or
Administrators, and its DACL must not let anyone else write in it (see
"Provisioning by hand" below).

## Why the daemon will not just create them

Because *a path any caller can create is a path any caller can create
**differently***. Whoever started the daemon first would decide the owner and
the mode of a directory that every user on the host has to trust, and the
difference between a rendezvous point you own and one somebody else owns is
the difference between a socket you can trust and one you cannot.

The `runquota` **group is also the admission boundary**: membership in it is
what the kernel admits a client by. Adding a user to that group is how an
operator says "you may participate in the managed-resource system on this
host". That is a decision an install step makes, not a side effect of a daemon
opening a file.

## Two directories, two very different failures

This distinction is worth internalising, because the symptoms look unrelated:

- **Rendezvous directory missing or untrustworthy → the daemon refuses to
  start**, and exits with status **3**. There is nowhere to listen; there is
  nothing useful to do.
- **Host state directory missing or untrustworthy → the daemon starts and
  serves leases normally**, and only *capture* turns off. Admission is the
  mission; refusing to admit anything because a statistics directory was
  missing would let an advisory subsystem take out the machine's entire build
  capacity.

So a host that was never provisioned at all fails loudly. A host where only
the state directory is missing keeps working, and the only sign is that
`runquota stats` has nothing to tell you — which is exactly why those commands
report *why* they are empty rather than just being empty.

## The refusals, verbatim

Missing rendezvous directory — the daemon prints this and exits 3:

```text
runquota endpoint directory /run/runquota: does not exist. It is created by
the RunQuota install step, never by the daemon; provision it with: sudo mkdir
-p /run/runquota && sudo chown <uid>:runquota /run/runquota && sudo chmod 0750
/run/runquota -- but /run is emptied at every reboot, so that lasts until the
next one. To have it at every boot, with the runquota user and group, enable
the install step: on NixOS services.runquotad.enable = true; elsewhere a
systemd-tmpfiles rule ("d /run/runquota 0750 <uid> runquota -" in
/etc/tmpfiles.d/runquota.conf)
```

On a host that has no `runquota` group, the endpoint is owner-only (directory
`0700`), and the command names only the owner (`chown <uid>`): a group the host
does not have would make `chown` fail. The message then ends by saying that the
host has no such group, and that a host-wide endpoint needs it.

Missing host state directory — the daemon keeps running and says this on its
third startup line:

```text
runquota host identity /var/lib/runquota/host-id: cannot persist -- the
host-wide state directory /var/lib/runquota does not exist. It is created by
the RunQuota install step, never by the daemon; provision it with: sudo mkdir
-p /var/lib/runquota && sudo chown <uid> /var/lib/runquota && sudo chmod 0755
/var/lib/runquota -- no identity was minted and capture stays off
```

Both messages carry the command with **the daemon's own uid already
substituted**, so an operator who hits one does not have to come back here to
work out what to type.

## Provisioning by hand

**These last until the next reboot.** `/run` and `/var/run` are emptied at
every boot, so the rendezvous directory made here is gone after one, and the
daemon refuses again. On NixOS and nix-darwin, enable `services.runquotad`
instead: the module creates the `runquota` user and group and recreates the
directory at every boot. On another systemd host, make the directory a
`systemd-tmpfiles` rule (`/etc/tmpfiles.d/runquota.conf`) rather than a
`mkdir`. The `chown` below also names the `runquota` group, which has to exist
first (`sudo groupadd --system runquota`).

Run these as (or on behalf of) the account `runquotad` will run as:

```sh
# Linux
sudo mkdir -p /var/lib/runquota && sudo chown "$(id -u)" /var/lib/runquota && sudo chmod 0755 /var/lib/runquota
sudo mkdir -p /run/runquota     && sudo chown "$(id -u)":runquota /run/runquota && sudo chmod 0750 /run/runquota

# macOS
sudo mkdir -p /var/db/runquota  && sudo chown "$(id -u)" /var/db/runquota  && sudo chmod 0755 /var/db/runquota
sudo mkdir -p /var/run/runquota && sudo chown "$(id -u)":runquota /var/run/runquota && sudo chmod 0750 /var/run/runquota
```

On Windows, from an elevated `cmd.exe` (the shipped service runs as SYSTEM,
which the first two grants cover):

```bat
mkdir "C:\ProgramData\runquota" && icacls "C:\ProgramData\runquota" /reset && icacls "C:\ProgramData\runquota" /inheritance:r /grant:r "*S-1-5-18:(OI)(CI)F" "*S-1-5-32-544:(OI)(CI)F" "%USERDOMAIN%\%USERNAME%:(OI)(CI)F" "*S-1-5-32-545:(OI)(CI)RX"
```

**A bare `mkdir` is not enough on Windows.** `C:\ProgramData` lets every user
create files in every directory made under it, so the daemon refuses such a
directory -- naming the ACE that lets other users write -- and keeps serving
leases with capture off. `/inheritance:r` is what removes that ACE.

**The MSI creates this directory for you** (since 2026-09-30), with the same
access: a protected DACL granting SYSTEM and Administrators full control and
every user read and traverse
(`D:PAI(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)(A;OICI;0x1200a9;;;BU)`), owned by the
installer's account. It is left in place on uninstall, with everything in it.
The command above is for a host that got RunQuota some other way. A
non-elevated Scoop install cannot create it and does not try.

## The host budget file

The daemon's budget lives in one file per host (see
[Running the daemon](/usage_guide/daemon#the-host-file)):

| OS | File | Created by |
|---|---|---|
| Windows | `<Program Files>\runquota\etc\runquotad.toml` (Program Files from the system, never from an environment variable) | installed to its default folder, the MSI makes the folder, with Program Files' rights, when it installs the example `runquotad.toml.example` there; installed to another folder, it puts the example in that folder's `etc` and the host's folder is made by hand (below). No installer writes a settings file, and neither an uninstall nor an upgrade removes one |
| Linux | `/etc/runquota/runquotad.toml` | the deb/rpm/Arch package, as a conffile; `/etc/runquota` is root-owned `0755` |
| macOS, NixOS | `/etc/runquota/runquotad.toml` | the Nix module, from `services.runquotad.hostConfig` |

The seeded file sets nothing — every key is commented out — so installing it
changes no budget; the daemon's default is 75% of physical memory. Change it
with `runquota config set` (elevated on Windows, root elsewhere), which never
creates the directory: a host without it is unprovisioned, and the verb says
so.

**Only an administrator may be able to change the file and every folder on
its path**; otherwise every reader ignores it and keeps the built-in defaults
(see [Running the daemon](/usage_guide/daemon#the-host-file)). On Windows
that is why the file is below Program Files, where only administrators may
create anything, and not in the state folder `C:\ProgramData\runquota`,
which a daemon's account must be able to write. A file left there by an
earlier version is not read; the daemon and `runquota config show` say so.
On a host that got RunQuota another way, or whose MSI went to another
folder, an administrator makes the folder from an elevated `cmd.exe` and
gives it the rights the rule accepts: on client editions a folder an
administrator makes is owned by that administrator's own account, and
Program Files' inherited CREATOR OWNER entry would name that account too.
The file goes there, not beside the example:

```bat
mkdir "%ProgramW6432%\runquota\etc"
icacls "%ProgramW6432%\runquota" /setowner *S-1-5-32-544 /T
icacls "%ProgramW6432%\runquota" /inheritance:r /grant:r *S-1-5-18:(OI)(CI)F *S-1-5-32-544:(OI)(CI)F *S-1-5-32-545:(OI)(CI)RX /T
```

**`/run` is cleared on boot** (and so is `/var/run` on macOS), so the
rendezvous directory has to be re-created on every boot. That is what the
systemd/launchd integration below is for; if you are provisioning by hand, put
it somewhere that runs at startup.

## Granting a user access

```sh
sudo usermod -aG runquota alice                       # Linux
sudo dseditgroup -o edit -a alice -t user runquota    # macOS
```

If the host has no `runquota` group at all, the daemon does not fail — it
degrades **visibly** to single-user mode, tightening the directory to `0700`
and the socket to `0600` and saying so on its first startup line:

```text
(single-user mode: no group "runquota" on this host, so the endpoint is
owner-only -- directory 0700, socket 0600; create the group and restart to
serve every member of it)
```

That is a working daemon that serves exactly one user. It is a reasonable
state for a laptop and the wrong state for a shared builder.

## Under Nix

RunQuota ships modules that do all of the above, including the
boot-time re-creation of the rendezvous directory:

```nix
# NixOS
services.runquotad.enable = true;
```

The NixOS module runs the daemon as user and group `runquota` with
`StateDirectory=runquota` (mode `0755`), `RuntimeDirectory=runquota` (mode
`0750`, preserved across restarts), `UMask=0007` and `Restart=on-failure`, and
adds `tmpfiles` rules so the directories survive a reboot. Options are
`package`, `user`, `group`, `observationDb`, `extraArgs` and `hostConfig`.

`hostConfig` is the host budget, declared:

```nix
services.runquotad.hostConfig = {
  memoryBytes = 103079215104;   # 96 GiB
  cpuMilli = 16000;
  pools = { compile = 8; };
  admission = { maxWait = "90s"; oversubscription = "0.1"; };
  reservations.ci = { cpuMilli = 8000; lend = false; };
};
```

Every table of the host file has options: `memoryBytes`, `cpuMilli`,
`writeBytesPerSec` and `pools`; `admission` (`order`, `maxWait`,
`shareBetweenUsers`, `smallJobsPass`, `predictive`, `horizon`, `pressureHigh`, `pressureLow`,
`oversubscription`); `benchmark` (`allowedUsers`, `allowedGroups`,
`maxQueueWait`, `maxHold`); `enforcement` (`cgroups`, `jobPriority`, `qos`,
`memoryCap`, `memoryCapFactor`); `memory` (`floorBytes`, `warning`,
`critical`); and `reservations.<class>` (`cpuMilli`, `memoryBytes`, `lend`). The names are
the file's keys in camelCase, and the on/off keys are booleans. A value the
daemon would refuse fails the evaluation. One case is left to the daemon:
reservations that do not fit a budget the configuration does not declare: the
built-in default, or a flag in `extraArgs` that pins it. `--cpu-milli` pins
the CPU budget, `--memory-bytes` the memory budget, and `--machine local=...`
both; each dimension a flag does not pin is still checked, and a `--machine`
for any other machine pins neither. The daemon refuses that file when it
reloads, and keeps the budget it had. A pool name holds only letters, digits, `_` and `-`.

It is rendered to `/etc/runquota/runquotad.toml` as a link into the store, and
a change is applied by **reloading** the daemon (`ExecReload` runs `runquota
config reload`), never by restarting it. Because the file is a store link,
`runquota config set` refuses to edit it and tells you to change the module.
Left `null`, no file is written and `/etc/runquota` is still created (root,
`0755`) for `runquota config set`.

The nix-darwin module creates a hidden `runquota` user and a `runquota`
group, as the NixOS module does, so clients accept the daemon with no
environment set. nix-darwin needs explicit ids: `services.runquotad.uid`
(default `390`) and `services.runquotad.gid` (default `502`); set them on a
Mac where either is taken. List the accounts that may use RunQuota in
`services.runquotad.members`; the rendezvous directory admits only that
group.

It installs a `launchd` daemon labelled `org.metacraft-labs.runquotad` with
`RunAtLoad` and `KeepAlive`. The job runs as root: at every start it creates
both directories for the `runquota` account (macOS empties `/var/run` at
boot), then runs `runquotad` as that account through coreutils `chroot
--userspec`. Activation creates `/etc/runquota` and asks a running daemon to
reload when `hostConfig` is set.

The machine-readable copy of every path, mode, user and group on this page is
`nix/host-state.nix` in the RunQuota repository, and a test asserts that the
source code and that file agree.
