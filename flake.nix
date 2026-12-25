{
  description = "RunQuota development environment";

  inputs = {
    nixos-modules.url = "github:metacraft-labs/devops-modules";
    nixpkgs.follows = "nixos-modules/nixpkgs-unstable";
    flake-parts.follows = "nixos-modules/flake-parts";
    git-hooks.follows = "nixos-modules/git-hooks-nix";
    # devops-modules reads Reprobuild from the same pin set
    # (metacraft-github-actions, below). Following ours keeps one record of
    # it in the lock, so the two cannot name different Reprobuild revisions.
    nixos-modules.inputs.metacraft-github-actions.follows = "metacraft-github-actions";

    # Interface catalog consumed by the selected reprobuild SDK. Keep this
    # immutable pin independent of an older workspace catalog checkout.
    runquota-package-catalog = {
      url = "github:metacraft-labs/reprobuild-packages/18723addd9d2b6a63eb76f3689eda7b4055a3650";
      flake = false;
    };

    # The organisation's tool pins (pins/README.md there). The pure package
    # renderers release_metadata.nim compiles come from the Reprobuild source
    # that pins/reprobuild.json names, reached with builtins.getFlake below,
    # so this repository names no Reprobuild revision of its own and the lock
    # has no second reprobuild node; `nix flake update metacraft-github-actions`
    # moves it with the pin. The Windows release (scripts/release/build.ps1)
    # reads the same pin through this input's locked revision. Its flake has
    # no inputs, so the lock gains one node.
    metacraft-github-actions.url = "github:metacraft-labs/metacraft-github-actions/dev";
    release-nimcrypto-src = {
      url = "github:cheatfate/nimcrypto/69eec0375dd146aede41f920c702c531bfe89c6b";
      flake = false;
    };
    release-bearssl-src = {
      url = "git+https://github.com/status-im/nim-bearssl?submodules=1&rev=9a4eed052abbded2d94feaf3f5bbd95a30ec4671";
      flake = false;
    };

    # THE SHARED-MEMORY LIBRARY, and the published aggregate table is the
    # first thing in this repo that needs it. `runquota_stats_table` -- the published aggregate
    # table -- reuses `shm_lease/anchor` (boot id, process start time, the
    # pid-reuse-proof liveness verdict), `shm_lease/waitword` (the host
    # page size, which is 16 KiB on Apple Silicon and never 4096) and, in
    # the tests, `shm_lease/syscount` (the KERNEL-maintained syscall
    # counter the zero-syscall gate is measured with rather than argued
    # from).
    #
    # AN INPUT RATHER THAN A SIBLING CHECKOUT, because `packages.default`
    # builds from a pure `src = ./.` copy with no siblings in it. Wiring
    # this only through `config.nims`'s workspace fallback would have left
    # `nix build .#default` producing a `runquotad` that silently does not
    # publish -- a feature difference between the packaged daemon and the
    # developer's, which is the failure mode this whole campaign keeps
    # finding. `flake = false`: `nim-shm-lease` is a source tree, not a
    # flake.
    nim-shm-lease = {
      url = "github:metacraft-labs/nim-shm-lease";
      flake = false;
    };
  };

  outputs =
    inputs@{
      self,
      flake-parts,
      git-hooks,
      ...
    }:
    flake-parts.lib.mkFlake { inherit inputs; } {
      systems = [
        "x86_64-linux"
        "aarch64-linux"
        "x86_64-darwin"
        "aarch64-darwin"
      ];

      # THE INSTALL STEP. `runquotad` keeps this machine's `host_id` in a
      # host-wide, daemon-owned directory (`/var/lib/runquota` on Linux,
      # `/var/db/runquota` on macOS) and REFUSES -- capture off, path and
      # reason named -- when that directory is missing. It never creates
      # it: a path any caller can create is a path any caller can create
      # differently. These modules are what creates it, with the owner and
      # mode fixed in `nix/host-state.nix`.
      #
      # Hosts not managed by Nix provision it from the runbook in
      # `docs/database.md`, which carries the same owner and mode.
      flake = {
        nixosModules.runquotad = import ./nix/modules/runquotad-nixos.nix { inherit self; };
        nixosModules.default = self.nixosModules.runquotad;
        darwinModules.runquotad = import ./nix/modules/runquotad-darwin.nix { inherit self; };
        darwinModules.default = self.darwinModules.runquotad;
        hostState = import ./nix/host-state.nix;
      };

      perSystem =
        {
          pkgs,
          system,
          self',
          ...
        }:
        let
          hostState = import ./nix/host-state.nix;
          # THE DARWIN MODULE IS EVALUATED, NOT MERELY PARSED.
          #
          # It used to be described in `nix/README.md` and `docs/database.md`
          # exactly as the NixOS one is, while only the NixOS one had ever
          # been through a real module system -- so an operator reading
          # either document could not tell the verified module from the
          # unverified one. `nix-darwin` is not a direct input of this
          # flake, but it is reachable transitively through
          # `nixos-modules`, and a full `darwinSystem` evaluation succeeds
          # through that path. `checks.module-eval` below is that
          # evaluation, and it forces the activation script and the launchd
          # job rather than stopping at the option declarations.
          nix-darwin = inputs.nixos-modules.inputs.nix-darwin;
          darwinEval = nix-darwin.lib.darwinSystem {
            modules = [
              self.darwinModules.runquotad
              {
                nixpkgs.hostPlatform = "aarch64-darwin";
                system.stateVersion = 5;
                system.primaryUser = hostState.user;
                services.runquotad.enable = true;
                services.runquotad.members = [ "alice" ];
                services.runquotad.hostConfig.memoryBytes = 25769803776;
                # The shipper's launchd job, without a [fleet] table to
                # imply it.
                services.runquotad.fleetShip.enable = true;
              }
            ];
          };
          nixosEval = inputs.nixos-modules.inputs.nixpkgs.lib.nixosSystem {
            modules = [
              self.nixosModules.runquotad
              {
                nixpkgs.hostPlatform = "x86_64-linux";
                boot.loader.grub.devices = [ "/dev/sda" ];
                fileSystems."/" = {
                  device = "/dev/sda1";
                  fsType = "ext4";
                };
                system.stateVersion = "24.05";
                services.runquotad.enable = true;
                # Every key the daemon's reader accepts.
                services.runquotad.hostConfig = import ./nix/tests/host-config-full.nix;
              }
            ];
          };
          # A host budget the daemon's reader would refuse: the classes
          # reserve more CPU than the declared budget. The `--machine` flag
          # names a machine other than `local`, so it leaves the local
          # budget to the file and the module must still judge it: the daemon
          # ignores that flag for the local budget, so skipping the check on
          # it would let a host start with a budget its daemon refuses.
          nixosOverReservedEval = inputs.nixos-modules.inputs.nixpkgs.lib.nixosSystem {
            modules = [
              self.nixosModules.runquotad
              {
                nixpkgs.hostPlatform = "x86_64-linux";
                boot.loader.grub.devices = [ "/dev/sda" ];
                fileSystems."/" = {
                  device = "/dev/sda1";
                  fsType = "ext4";
                };
                system.stateVersion = "24.05";
                services.runquotad.enable = true;
                services.runquotad.extraArgs = [
                  "--machine"
                  "x=1000,1024"
                ];
                services.runquotad.hostConfig = {
                  cpuMilli = 4000;
                  reservations.ci.cpuMilli = 6000;
                };
              }
            ];
          };
          darwinOverReservedEval = nix-darwin.lib.darwinSystem {
            modules = [
              self.darwinModules.runquotad
              {
                nixpkgs.hostPlatform = "aarch64-darwin";
                system.stateVersion = 5;
                system.primaryUser = hostState.user;
                services.runquotad.enable = true;
                services.runquotad.extraArgs = [
                  "--machine"
                  "x=1000,1024"
                ];
                services.runquotad.hostConfig = {
                  cpuMilli = 4000;
                  reservations.ci.cpuMilli = 6000;
                };
              }
            ];
          };
          # The capacity-tool text file (`metricsTextfile`,
          # `metricsIntervalMillis`), on both platforms: the arguments the
          # daemon is started with, and the module's refusals.
          metricsModule = {
            services.runquotad.metricsTextfile = "/var/lib/runquota/metrics/runquotad.prom";
            services.runquotad.metricsIntervalMillis = 30000;
          };
          nixosBase = {
            nixpkgs.hostPlatform = "x86_64-linux";
            boot.loader.grub.devices = [ "/dev/sda" ];
            fileSystems."/" = {
              device = "/dev/sda1";
              fsType = "ext4";
            };
            system.stateVersion = "24.05";
            services.runquotad.enable = true;
          };
          darwinBase = {
            nixpkgs.hostPlatform = "aarch64-darwin";
            system.stateVersion = 5;
            system.primaryUser = hostState.user;
            services.runquotad.enable = true;
          };
          nixosWith =
            extra:
            inputs.nixos-modules.inputs.nixpkgs.lib.nixosSystem {
              modules = [
                self.nixosModules.runquotad
                nixosBase
                extra
              ];
            };
          darwinWith =
            extra:
            nix-darwin.lib.darwinSystem {
              modules = [
                self.darwinModules.runquotad
                darwinBase
                extra
              ];
            };
          failedAssertions =
            eval:
            map (assertion: assertion.message) (
              builtins.filter (assertion: !assertion.assertion) eval.config.assertions
            );
          nixosMetricsEval = nixosWith metricsModule;
          darwinMetricsEval = darwinWith metricsModule;
          # A relative path, and the file's flag also in extraArgs.
          metricsBadModule = {
            services.runquotad.metricsTextfile = "runquotad.prom";
            services.runquotad.extraArgs = [
              "--metrics-textfile"
              "/elsewhere.prom"
            ];
          };
          nixosMetricsBadEval = nixosWith metricsBadModule;
          darwinMetricsBadEval = darwinWith metricsBadModule;
          # An interval with no file.
          nixosIntervalOnlyEval = nixosWith { services.runquotad.metricsIntervalMillis = 30000; };
          # A `%` in the path: a systemd specifier unless doubled in ExecStart;
          # a launchd job's script takes it as written.
          percentModule = {
            services.runquotad.metricsTextfile = "/var/lib/runquota/metrics/run%nquota.prom";
          };
          nixosPercentEval = nixosWith percentModule;
          darwinPercentEval = darwinWith percentModule;
          # Socket activation (`services.runquotad.socketActivation`): the
          # `.socket` unit, and a service started only through it with the
          # idle period on its command line.
          nixosSocketEval = inputs.nixos-modules.inputs.nixpkgs.lib.nixosSystem {
            modules = [
              self.nixosModules.runquotad
              {
                nixpkgs.hostPlatform = "x86_64-linux";
                boot.loader.grub.devices = [ "/dev/sda" ];
                fileSystems."/" = {
                  device = "/dev/sda1";
                  fsType = "ext4";
                };
                system.stateVersion = "24.05";
                services.runquotad.enable = true;
                services.runquotad.socketActivation = true;
                services.runquotad.idleExitAfter = 600;
                # Two classes: one claimable by a group, one with the
                # owner-only defaults. Each gets a socket unit of its own.
                services.runquotad.hostConfig.reservations = {
                  ci = {
                    socketGroup = "ci";
                    socketMode = "0660";
                  };
                  gpu = { };
                };
              }
            ];
          };
          # Class sockets the daemon binds itself: its account joins each
          # class's named group, which it must be in to apply it.
          nixosClassGroupEval = inputs.nixos-modules.inputs.nixpkgs.lib.nixosSystem {
            modules = [
              self.nixosModules.runquotad
              {
                nixpkgs.hostPlatform = "x86_64-linux";
                boot.loader.grub.devices = [ "/dev/sda" ];
                fileSystems."/" = {
                  device = "/dev/sda1";
                  fsType = "ext4";
                };
                system.stateVersion = "24.05";
                services.runquotad.enable = true;
                services.runquotad.hostConfig.reservations = {
                  ci = {
                    socketGroup = "ci";
                    socketMode = "0660";
                  };
                  gpu.socketGroup = "2000";
                };
              }
            ];
          };
          # The darwin module's class socket groups. launchd hands the job no
          # sockets, so the daemon always binds its class sockets itself and
          # can give one only a group its account is in: the account joins
          # each class's named group. nix-darwin has no `extraGroups`, so it
          # joins as one of the group's `members`, and nix-darwin writes the
          # members only of a group in `knownGroups`. `ci` is such a group,
          # declared by the host with its gid; the decimal gid of `gpu` names
          # no group and joins nothing.
          darwinClassGroupEval = nix-darwin.lib.darwinSystem {
            modules = [
              self.darwinModules.runquotad
              {
                nixpkgs.hostPlatform = "aarch64-darwin";
                system.stateVersion = 5;
                system.primaryUser = hostState.user;
                users.knownGroups = [ "ci" ];
                users.groups.ci = {
                  gid = 610;
                  members = [ "bob" ];
                };
                services.runquotad.enable = true;
                services.runquotad.hostConfig.reservations = {
                  ci = {
                    socketGroup = "ci";
                    socketMode = "0660";
                  };
                  gpu.socketGroup = "2000";
                };
              }
            ];
          };
          # A class socket group nix-darwin does not manage: the module could
          # list the account as a member and nix-darwin would never write it,
          # so the daemon would refuse to start. Refused at evaluation.
          darwinUnknownClassGroupEval = nix-darwin.lib.darwinSystem {
            modules = [
              self.darwinModules.runquotad
              {
                nixpkgs.hostPlatform = "aarch64-darwin";
                system.stateVersion = 5;
                system.primaryUser = hostState.user;
                services.runquotad.enable = true;
                services.runquotad.hostConfig.reservations.ci.socketGroup = "github-runners";
              }
            ];
          };
          # WHAT A SWITCH DOES WITH A CHANGED CLASS SOCKET. switch-to-configuration
          # never restarts a changed `.socket` unit; it restarts a changed
          # service, and with it every socket unit the service lists in
          # `Sockets=` (stopped, then started from the new configuration). A
          # service whose unit differs only in `X-Reload-Triggers` is
          # reloaded instead (`compare_units` in switch-to-configuration-ng).
          # Under socket activation the daemon refuses a reload that changes
          # a class socket, so a change of a class socket's owner, group or
          # mode must change the service unit beyond its reload triggers,
          # and a change to anything else in the host file must not.
          nixosServiceUnitBeyondReload =
            eval:
            builtins.filter (line: !pkgs.lib.hasPrefix "X-Reload-Triggers=" line) (
              pkgs.lib.splitString "\n" (
                builtins.unsafeDiscardStringContext eval.config.systemd.units."runquotad.service".text
              )
            );
          nixosServiceUnitText =
            eval: builtins.unsafeDiscardStringContext eval.config.systemd.units."runquotad.service".text;
          # "restart": the switch restarts the service and its sockets;
          # "reload": only the reload triggers differ; "none": no change.
          nixosSwitchAction =
            before: after:
            if nixosServiceUnitBeyondReload before != nixosServiceUnitBeyondReload after then
              "restart"
            else if nixosServiceUnitText before != nixosServiceUnitText after then
              "reload"
            else
              "none";
          nixosSocketChanged =
            module:
            nixosSocketEval.extendModules {
              modules = [ module ];
            };
          nixosClassGroupChanged =
            module:
            nixosClassGroupEval.extendModules {
              modules = [ module ];
            };
          # The idle period without socket activation must be refused: nothing
          # would start the daemon again after it idled out.
          nixosIdleWithoutSocketEval = inputs.nixos-modules.inputs.nixpkgs.lib.nixosSystem {
            modules = [
              self.nixosModules.runquotad
              {
                nixpkgs.hostPlatform = "x86_64-linux";
                boot.loader.grub.devices = [ "/dev/sda" ];
                fileSystems."/" = {
                  device = "/dev/sda1";
                  fsType = "ext4";
                };
                system.stateVersion = "24.05";
                services.runquotad.enable = true;
                services.runquotad.idleExitAfter = 600;
              }
            ];
          };
          version =
            let
              versionMatches = builtins.filter (match: match != null) (
                map (line: builtins.match ''version = "([^"]+)"'' line) (
                  pkgs.lib.splitString "\n" (builtins.readFile ./runquota.nimble)
                )
              );
            in
            builtins.elemAt (builtins.head versionMatches) 0;
          # The shell hook installs this repository's git hook (the committed
          # `.pre-commit-config.yaml`, run by the flake's pre-commit:
          # scripts/install-git-hooks.sh) into the repository at
          # `git rev-parse --show-toplevel` of the directory the shell is
          # entered from, so `nix develop /path/to/<this repo>` run inside
          # another checkout would plant this repository's hooks there.
          # `ownRepoOnly` runs a snippet only when that toplevel is this
          # repository, recognised by a `flake.nix` identical to the one this
          # shell was evaluated from; anything it cannot establish counts as
          # another repository, so it fails safe.
          # tests/test_dev_shell_writes_nothing_elsewhere.sh
          #
          # It also does nothing under RUNQUOTA_DEV_SHELL_NO_HOOK_INSTALL, which
          # scripts/pre_commit_lint.sh sets when the commit-time lint enters
          # this shell: a commit must not rewrite the hooks that are running it.
          ownRepoOnly = script: ''
            _own_repo_root="$(${pkgs.git}/bin/git rev-parse --show-toplevel 2>/dev/null || true)"
            if [ -z "''${RUNQUOTA_DEV_SHELL_NO_HOOK_INSTALL:-}" ] \
              && [ -n "$_own_repo_root" ] && [ -f "$_own_repo_root/flake.nix" ] \
              && [ "$(${pkgs.coreutils}/bin/sha256sum "$_own_repo_root/flake.nix" | ${pkgs.coreutils}/bin/cut -d' ' -f1)" \
                = "${builtins.hashFile "sha256" ./flake.nix}" ]; then
            # The two repairs below undo what git-hooks.nix's installer did in
            # checkouts whose dev shell installed the hooks before the config
            # was committed.
            #
            # It left core.hooksPath as the RELATIVE `.git/hooks`, in the config
            # every worktree shares. A linked worktree cannot resolve it (there
            # `.git` is a file), so git silently runs no hooks there. Point it at
            # the common hooks directory instead.
            if [ "$(${pkgs.git}/bin/git config --local --get core.hooksPath 2>/dev/null)" = .git/hooks ]; then
              ${pkgs.git}/bin/git config --local core.hooksPath "$(${pkgs.git}/bin/git rev-parse --path-format=absolute --git-common-dir)/hooks"
            fi
            # It moved each Reprobuild hook dispatcher aside to
            # `<hook>.legacy` and put pre-commit's shim in its slot, so the managed
            # hook (for pre-push, the publication gate) runs only by accident. Put the
            # dispatcher back and chain the shim as `<hook>.repro-local`, which the
            # dispatcher runs: the layout `repro hooks ensure --vcs` produces.
            _hooks="$(${pkgs.git}/bin/git rev-parse --path-format=absolute --git-path hooks 2>/dev/null || true)"
            for _legacy in "$_hooks"/*.legacy; do
              [ -f "$_legacy" ] && grep -q 'reprobuild hook dispatcher' "$_legacy" || continue
              _slot="''${_legacy%.legacy}"
              if [ -f "$_slot" ] && grep -q 'reprobuild hook dispatcher' "$_slot"; then
                rm -f "$_legacy"
              elif [ ! -e "$_slot" ] || grep -Eq '^# File generated by (pre-commit|prek)' "$_slot"; then
                if [ -f "$_slot.repro-local" ] && ! grep -Eq '^# File generated by (pre-commit|prek)' "$_slot.repro-local"; then
                  echo "git-hooks: $_slot.repro-local is your own hook; run 'repro hooks ensure --vcs' to reconcile." >&2
                  continue
                fi
                if [ -e "$_slot" ]; then mv -f "$_slot" "$_slot.repro-local"; fi
                mv -f "$_legacy" "$_slot"
              else
                echo "git-hooks: $_slot is not a pre-commit shim; run 'repro hooks ensure --vcs' to reconcile." >&2
              fi
            done
            unset _hooks _legacy _slot
            ${script}
            fi
            unset _own_repo_root
          '';
          # The MinGW-w64 gcc of the pinned nixpkgs, with which
          # `scripts/check_windows_generated_c.nim` (part of `just lint`)
          # compiles the generated C of the Windows entrypoints, syntax only.
          # The dev shell and the pure lint check (`checks.pre-commit-check`)
          # both export it as `RUNQUOTA_WINDOWS_CC`: a variable, not a
          # `packages` entry, because on PATH its binutils and `cc` would
          # shadow the host toolchain's.
          windowsCc = "${pkgs.pkgsCross.mingwW64.stdenv.cc}/bin/${pkgs.pkgsCross.mingwW64.stdenv.cc.targetPrefix}gcc";
          pre-commit-check = git-hooks.lib.${system}.run {
            src = ./.;
            # THE CHECK'S GENERATED CONFIG GOES BESIDE THE COMMITTED ONE, NOT
            # OVER IT. git-hooks.nix's `run` symlinks the config it generates
            # from `hooks` to `configPath` in its copy of the tree, then runs
            # pre-commit with `-c configPath`. At the default
            # (`.pre-commit-config.yaml`) that replaced the committed file, and
            # `just lint`'s scripts/check_repo_requirements.sh, which requires
            # the committed file, refused the tree this check had made, so the
            # check could never pass. The shell does not use git-hooks.nix's
            # installer (see `shellHook` below), so this path is read only here.
            #   tests/test_flake_lint_check_passes.sh
            configPath = ".pre-commit-config.flake-check.yaml";
            hooks.just-lint = {
              enable = true;
              name = "just lint";
              entry = "just lint";
              language = "system";
              pass_filenames = false;
              # The pure check runs outside the developer shell.
              # nim2 also carries nimpretty and nixfmt formats flake.nix:
              # `just lint` runs tests/test_format_sources.sh, which needs
              # both and fails without them rather than skipping.
              extraPackages = [
                pkgs.just
                pkgs.nim2
                pkgs.nixfmt-rfc-style
              ];
            };
          };
          staticHelperGatePath = pkgs.lib.makeBinPath [
            pkgs.bash
            pkgs.clang
            pkgs.coreutils
            pkgs.findutils
            pkgs.gawk
            pkgs.gnugrep
            pkgs.gnused
            pkgs.llvmPackages.llvm
            pkgs.nim2
            pkgs.stdenv.cc
          ];
          staticHelperGate = pkgs.writeShellScriptBin "runquota-static-helper-gate" ''
            set -euo pipefail

            gate_self="$(${pkgs.coreutils}/bin/realpath -e -- "$0")"
            if [ "$#" -eq 1 ] && [ "$1" = "--print-authority" ]; then
              printf 'nim=%s\nsource=%s\npath=%s\ngate=%s\n' \
                '${pkgs.nim2}/bin/nim' \
                '${./.}' \
                '${staticHelperGatePath}' \
                "$gate_self"
              exit 0
            fi
            if [ "$#" -ne 0 ]; then
              echo "usage: runquota-static-helper-gate [--print-authority]" >&2
              exit 2
            fi

            exec ${pkgs.coreutils}/bin/env -i \
              PATH='${staticHelperGatePath}' \
              LC_ALL=C \
              LANG=C \
              ${pkgs.bash}/bin/bash \
              '${./.}/scripts/check_static_helpers.sh' \
              '${pkgs.nim2}/bin/nim' \
              '${./.}' \
              "$gate_self"
          '';
          shmLeaseSrc = "${inputs.nim-shm-lease}/src";
          # The Reprobuild pins/reprobuild.json names (see the
          # metacraft-github-actions input), whose package renderers the
          # release compiles packaging/release_metadata.nim against.
          pinnedReprobuild = builtins.getFlake inputs.metacraft-github-actions.pins.reprobuild.flakeRef;
          # All native build and lint entrypoints resolve the same pinned sources.
          buildSourceEnv = {
            REPROBUILD_PACKAGES_ROOT = inputs.runquota-package-catalog;
            SHM_LEASE_SRC = shmLeaseSrc;
            # THE SQLITE LIBRARY THE STORES LOAD, recorded into every binary
            # at build time (`runquota_core/sqlite_inproc`). The daemon opens
            # it with dlopen rather than linking it, so that a host without
            # SQLite degrades to no capture instead of failing to start; the
            # recorded store path is what makes nixpkgs' library the one a
            # Nix-built daemon finds, and puts it in the runtime closure.
            RUNQUOTA_SQLITE_LIBRARY = "${pkgs.sqlite.out}/lib/libsqlite3${pkgs.stdenv.hostPlatform.extensions.sharedLibrary}";
          };
          runquota = pkgs.stdenv.mkDerivation {
            pname = "runquota";
            inherit version;
            src = ./.;

            strictDeps = true;
            dontConfigure = true;

            # Read by `config.nims`. Not a convenience: without it the
            # published aggregate table does not compile, and the point of
            # setting it HERE is that the packaged daemon is built from the
            # same sources as the developer's.
            inherit (buildSourceEnv) REPROBUILD_PACKAGES_ROOT SHM_LEASE_SRC RUNQUOTA_SQLITE_LIBRARY;

            # What `--version` names: the build sees a copy without git. A
            # `path:` source has no revision, and the build then says so.
            RUNQUOTA_SOURCE_COMMIT = self.rev or self.dirtyRev or "";

            nativeBuildInputs = [
              pkgs.bash
              pkgs.coreutils
              pkgs.just
              pkgs.nim2
            ];

            buildPhase = ''
              runHook preBuild
              mkdir -p test-logs
              ${pkgs.bash}/bin/bash scripts/build_apps.sh 2>&1 | tee test-logs/build.log
              runHook postBuild
            '';

            installPhase = ''
              runHook preInstall
              mkdir -p "$out/bin"
              install -m755 build/bin/runquota "$out/bin/runquota"
              install -m755 build/bin/runquotad "$out/bin/runquotad"
              runHook postInstall
            '';

            # LAST, after the fixup phase stripped the programs: the record
            # beside each one names its digest.
            postFixup = ''
              . scripts/lib/source_commit.sh
              for program in "$out"/bin/*; do
                write_source_commit "$program" "$RUNQUOTA_SOURCE_COMMIT"
              done
            '';

            meta = {
              description = "Local resource lease coordinator for concurrent process trees";
              homepage = "https://github.com/metacraft-labs/runquota";
              license = pkgs.lib.licenses.mit;
              mainProgram = "runquota";
              platforms = [
                "x86_64-linux"
                "aarch64-linux"
                "x86_64-darwin"
                "aarch64-darwin"
              ];
            };
          };
          # THE FLEET HUB, packaged apart from the hosts' binaries, since no
          # host runs it (apps/hub-entrypoints.txt). Its zstd is compiled in
          # (runquota_zstd), as the shipper's is. Built from the same sources and the same build script, so the
          # daemon a deployment runs and the schema a consumer's check creates
          # with it are the ones the hub tests exercise.
          runquota-hubd = runquota.overrideAttrs (old: {
            pname = "runquota-hubd";
            RUNQUOTA_ENTRYPOINTS = "apps/hub-entrypoints.txt";
            installPhase = ''
              runHook preInstall
              mkdir -p "$out/bin"
              install -m755 build/bin/runquota-hubd "$out/bin/runquota-hubd"
              runHook postInstall
            '';
            meta = old.meta // {
              description = "The RunQuota fleet hub: ingest, schema and read API over ClickHouse";
              mainProgram = "runquota-hubd";
              platforms = [
                "x86_64-linux"
                "aarch64-linux"
              ];
            };
          });
        in
        {
          packages = {
            default = runquota;
            inherit runquota;
          }
          # The hub runs only on Linux; its package is not offered elsewhere.
          // pkgs.lib.optionalAttrs pkgs.stdenv.hostPlatform.isLinux {
            inherit runquota-hubd;
          };

          checks = {
            # Keep the original complete hook, with its native source inputs.
            # `RUNQUOTA_WINDOWS_CC` beside the source inputs: `just lint` compiles
            # the generated Windows C with it (see `windowsCc`).
            pre-commit-check = pre-commit-check.overrideAttrs (
              _: buildSourceEnv // { RUNQUOTA_WINDOWS_CC = windowsCc; }
            );
            package-build = runquota;
          }
          # A switch that changes a class socket, in a NixOS VM (Linux only:
          # it boots a VM). Built from the nixpkgs the NixOS evaluations use.
          // pkgs.lib.optionalAttrs pkgs.stdenv.hostPlatform.isLinux {
            # The hub's package builds, so a consumer's input never names
            # one that does not.
            hub-package-build = runquota-hubd;
            nixos-class-socket-switch = import ./nix/tests/class-socket-switch.nix {
              nixosTest = inputs.nixos-modules.inputs.nixpkgs.legacyPackages.${system}.testers.runNixOSTest;
              runquotadModule = self.nixosModules.runquotad;
            };
            # The host-wide daemon is reachable after a reboot, its account,
            # group and rendezvous directory recreated (`/run` is a tmpfs).
            nixos-reboot-reachable = import ./nix/tests/reboot-reachable.nix {
              nixosTest = inputs.nixos-modules.inputs.nixpkgs.legacyPackages.${system}.testers.runNixOSTest;
              runquotadModule = self.nixosModules.runquotad;
            };
          }
          // {

            # Both install steps, put through their real module systems and
            # asserted on their OUTPUT. The strings compared here are the
            # two host-wide directories, their modes and their group -- the
            # facts the daemon refuses to start without.
            module-eval =
              pkgs.runCommand "runquota-module-eval"
                {
                  # Context discarded: with `hostConfig` set the script calls
                  # `runquota config reload` from the aarch64-darwin package,
                  # and this EVALUATION check must not demand that build.
                  darwinActivation = builtins.unsafeDiscardStringContext darwinEval.config.system.activationScripts.postActivation.text;
                  # THE SCRIPT NIX-DARWIN ACTUALLY RUNS. It assembles `activate`
                  # from a fixed list of script names, so a step is real only
                  # if it reaches this text; the module's old
                  # `runquotadStateDir` was evaluated and never ran.
                  darwinAssembled = builtins.unsafeDiscardStringContext darwinEval.config.system.activationScripts.script.text;
                  # The job's script: provisioning as root, then the drop to
                  # the daemon's account.
                  darwinJobScript = builtins.unsafeDiscardStringContext darwinEval.config.launchd.daemons.runquotad.script;
                  # The account clients look for, with its ids and members.
                  darwinAccounts = builtins.toJSON {
                    user = {
                      inherit (darwinEval.config.users.users.${hostState.user}) uid gid isHidden;
                    };
                    group = {
                      inherit (darwinEval.config.users.groups.${hostState.group}) gid members;
                    };
                    # Membership, not equality: nix-darwin lists its own Nix
                    # build users and group here too.
                    knownUser = builtins.elem hostState.user darwinEval.config.users.knownUsers;
                    knownGroup = builtins.elem hostState.group darwinEval.config.users.knownGroups;
                  };
                  # The VALUES, not the attribute names: nix-darwin
                  # declares every launchd key whether or not it was set,
                  # so a grep over the names would pass against a module
                  # that configured nothing at all.
                  darwinLaunchd = builtins.toJSON {
                    inherit (darwinEval.config.launchd.daemons.runquotad.serviceConfig)
                      Label
                      UserName
                      GroupName
                      RunAtLoad
                      ;
                  };
                  # The fleet shipper's timer and unit (the full host config
                  # has [fleet], which turns it on), and its launchd job.
                  # Store paths are dropped, as below, so this EVALUATION
                  # check demands no build.
                  nixosShipTimer = builtins.toJSON {
                    inherit (nixosEval.config.systemd.timers.runquota-fleet-ship) wantedBy timerConfig;
                  };
                  nixosShipService = builtins.toJSON (
                    removeAttrs nixosEval.config.systemd.services.runquota-fleet-ship.serviceConfig [ "ExecStart" ]
                  );
                  nixosShipExecStart = builtins.unsafeDiscardStringContext nixosEval.config.systemd.services.runquota-fleet-ship.serviceConfig.ExecStart;
                  # The shipper runs `curl` from PATH: the unit's and the
                  # job's must carry a store curl first.
                  nixosShipPath =
                    builtins.unsafeDiscardStringContext
                      nixosEval.config.systemd.services.runquota-fleet-ship.environment.PATH or "";
                  darwinShipPath =
                    builtins.unsafeDiscardStringContext
                      darwinEval.config.launchd.daemons.runquota-fleet-ship.serviceConfig.EnvironmentVariables.PATH or "";
                  darwinShip = builtins.toJSON (
                    let
                      job = darwinEval.config.launchd.daemons.runquota-fleet-ship.serviceConfig;
                    in
                    {
                      inherit (job)
                        Label
                        UserName
                        StartInterval
                        ProcessType
                        LowPriorityIO
                        Nice
                        ;
                      args = map builtins.unsafeDiscardStringContext job.ProgramArguments;
                    }
                  );
                  nixosTmpfiles = builtins.toJSON nixosEval.config.systemd.tmpfiles.rules;
                  # The host budget file each module renders, which the
                  # daemon's strict reader must accept.
                  nixosHostConfig = nixosEval.config.environment.etc."runquota/runquotad.toml".text;
                  darwinHostConfig = darwinEval.config.environment.etc."runquota/runquotad.toml".text;
                  # The file a configuration that sets EVERY key must render
                  # to, which `t_host_config_nix_module_covers_reader` holds
                  # to the daemon's reader.
                  hostConfigFull = builtins.readFile ./nix/tests/host-config-full.toml;
                  # The option types' refusals and the cross-key problems,
                  # judged in `nix/tests/render-host-config.nix`.
                  hostConfigUnexpected = builtins.toJSON (
                    (import ./nix/tests/render-host-config.nix { inherit (pkgs) lib; }).unexpected
                  );
                  hostConfigFailures = builtins.toJSON (
                    map (assertion: assertion.message) (
                      builtins.filter (
                        assertion:
                        !assertion.assertion && pkgs.lib.hasPrefix "services.runquotad.hostConfig" assertion.message
                      ) (nixosEval.config.assertions ++ darwinEval.config.assertions)
                    )
                  );
                  nixosOverReservedFailures = builtins.toJSON (
                    map (assertion: assertion.message) (
                      builtins.filter (assertion: !assertion.assertion) nixosOverReservedEval.config.assertions
                    )
                  );
                  darwinOverReservedFailures = builtins.toJSON (
                    map (assertion: assertion.message) (
                      builtins.filter (assertion: !assertion.assertion) darwinOverReservedEval.config.assertions
                    )
                  );
                  nixosReload = builtins.unsafeDiscardStringContext nixosEval.config.systemd.services.runquotad.serviceConfig.ExecReload;
                  # `ExecStart` is dropped deliberately: it carries the
                  # x86_64-linux package's store path, and keeping it here
                  # would make this EVALUATION check demand a Linux BUILD.
                  # The point is the module system's output, not the
                  # binary's.
                  nixosService = builtins.toJSON (
                    removeAttrs nixosEval.config.systemd.services.runquotad.serviceConfig [
                      "ExecStart"
                      "ExecReload"
                    ]
                  );
                  # The default module keeps the always-running unit and
                  # passes no idle period.
                  nixosDefaultWantedBy = builtins.toJSON nixosEval.config.systemd.services.runquotad.wantedBy;
                  nixosDefaultSocketEnabled = builtins.toJSON (nixosEval.config.systemd.sockets ? runquotad);
                  nixosDefaultExecStart = builtins.unsafeDiscardStringContext nixosEval.config.systemd.services.runquotad.serviceConfig.ExecStart;
                  # The text file's arguments, and none by default.
                  nixosMetricsExecStart = builtins.unsafeDiscardStringContext nixosMetricsEval.config.systemd.services.runquotad.serviceConfig.ExecStart;
                  darwinMetricsJobScript = builtins.unsafeDiscardStringContext darwinMetricsEval.config.launchd.daemons.runquotad.script;
                  metricsFailures = builtins.toJSON (
                    failedAssertions nixosMetricsEval ++ failedAssertions darwinMetricsEval
                  );
                  nixosMetricsBadFailures = builtins.toJSON (failedAssertions nixosMetricsBadEval);
                  darwinMetricsBadFailures = builtins.toJSON (failedAssertions darwinMetricsBadEval);
                  nixosIntervalOnlyFailures = builtins.toJSON (failedAssertions nixosIntervalOnlyEval);
                  nixosPercentExecStart = builtins.unsafeDiscardStringContext nixosPercentEval.config.systemd.services.runquotad.serviceConfig.ExecStart;
                  darwinPercentJobScript = builtins.unsafeDiscardStringContext darwinPercentEval.config.launchd.daemons.runquotad.script;
                  # Socket activation: the socket unit's values, and the
                  # service's wiring and arguments. `ExecStart` with its
                  # context discarded, for the reason given above.
                  nixosSocket = builtins.toJSON {
                    inherit (nixosSocketEval.config.systemd.sockets.runquotad) listenStreams wantedBy;
                    inherit (nixosSocketEval.config.systemd.sockets.runquotad.socketConfig)
                      FileDescriptorName
                      SocketUser
                      SocketGroup
                      SocketMode
                      ;
                  };
                  # One socket unit per class, named for its descriptor.
                  nixosClassSockets = builtins.toJSON (
                    pkgs.lib.mapAttrs
                      (name: unit: {
                        inherit (unit) listenStreams wantedBy;
                        inherit (unit.socketConfig)
                          Service
                          FileDescriptorName
                          SocketUser
                          SocketGroup
                          SocketMode
                          ;
                      })
                      (
                        pkgs.lib.filterAttrs (
                          name: _: pkgs.lib.hasPrefix "runquotad-class-" name
                        ) nixosSocketEval.config.systemd.sockets
                      )
                  );
                  nixosClassGroups =
                    builtins.toJSON
                      nixosClassGroupEval.config.users.users.${hostState.user}.extraGroups;
                  # The members of the host's `ci` group: its own, and the
                  # daemon's account. No group is made of the decimal gid.
                  darwinClassGroupMembers = builtins.toJSON (
                    pkgs.lib.sort (a: b: a < b) darwinClassGroupEval.config.users.groups.ci.members
                  );
                  darwinGidGroupDeclared = builtins.toJSON (darwinClassGroupEval.config.users.groups ? "2000");
                  darwinClassGroupFailures = builtins.toJSON (
                    map (assertion: assertion.message) (
                      builtins.filter (assertion: !assertion.assertion) darwinClassGroupEval.config.assertions
                    )
                  );
                  darwinUnknownClassGroupFailures = builtins.toJSON (
                    map (assertion: assertion.message) (
                      builtins.filter (assertion: !assertion.assertion) darwinUnknownClassGroupEval.config.assertions
                    )
                  );
                  # The switch's action on the service for each change (see
                  # `nixosSwitchAction`).
                  nixosClassSocketSwitch = builtins.toJSON {
                    mode = nixosSwitchAction nixosSocketEval (nixosSocketChanged {
                      services.runquotad.hostConfig.reservations.ci.socketMode = pkgs.lib.mkForce "0666";
                    });
                    group = nixosSwitchAction nixosSocketEval (nixosSocketChanged {
                      services.runquotad.hostConfig.reservations.ci.socketGroup = pkgs.lib.mkForce "github-runners";
                    });
                    owner = nixosSwitchAction nixosSocketEval (nixosSocketChanged {
                      services.runquotad.hostConfig.reservations.ci.socketOwner = "gosti";
                    });
                    # A budget change under socket activation stays a reload.
                    budget = nixosSwitchAction nixosSocketEval (nixosSocketChanged {
                      services.runquotad.hostConfig.cpuMilli = 4000;
                    });
                    # A daemon that binds its class sockets itself re-applies
                    # a changed mode at reload: no restart.
                    boundMode = nixosSwitchAction nixosClassGroupEval (nixosClassGroupChanged {
                      services.runquotad.hostConfig.reservations.ci.socketMode = pkgs.lib.mkForce "0666";
                    });
                  };
                  # A decimal id with a leading zero is refused for a socket
                  # systemd creates.
                  nixosLeadingZeroFailures = builtins.toJSON (
                    map (assertion: assertion.message) (
                      builtins.filter (assertion: !assertion.assertion)
                        (nixosSocketChanged {
                          services.runquotad.hostConfig.reservations.ci.socketGroup = pkgs.lib.mkForce "0610";
                        }).config.assertions
                    )
                  );
                  nixosSocketGroups =
                    builtins.toJSON
                      nixosSocketEval.config.users.users.${hostState.user}.extraGroups;
                  nixosSocketSockets = builtins.toJSON nixosSocketEval.config.systemd.services.runquotad.serviceConfig.Sockets;
                  nixosSocketService = builtins.toJSON {
                    inherit (nixosSocketEval.config.systemd.services.runquotad) wantedBy requires after;
                    inherit (nixosSocketEval.config.systemd.services.runquotad.environment) RUNQUOTA_SOCKET;
                  };
                  nixosSocketExecStart = builtins.unsafeDiscardStringContext nixosSocketEval.config.systemd.services.runquotad.serviceConfig.ExecStart;
                  nixosIdleWithoutSocketFailures = builtins.toJSON (
                    map (assertion: assertion.message) (
                      builtins.filter (assertion: !assertion.assertion) nixosIdleWithoutSocketEval.config.assertions
                    )
                  );
                  nixosSocketFailures = builtins.toJSON (
                    map (assertion: assertion.message) (
                      builtins.filter (assertion: !assertion.assertion) nixosSocketEval.config.assertions
                    )
                  );
                }
                ''
                  printf '%s' "$darwinActivation" > darwin-activation
                  printf '%s' "$darwinAssembled" > darwin-assembled
                  # Both activation steps reach the script nix-darwin runs.
                  grep -F 'install -d -m 0755 -o root -g wheel /etc/runquota' darwin-assembled
                  grep -F 'config reload' darwin-assembled
                  # The job provisions both directories, owned by the
                  # daemon's account, then drops to it.
                  printf '%s' "$darwinJobScript" > darwin-job
                  grep -F -- "-m ${hostState.mode}" darwin-job
                  grep -F -- "-o '${hostState.user}' -g '${hostState.group}' '${hostState.directories.darwin}'" darwin-job
                  grep -F -- "-m ${hostState.endpointDirectoryMode}" darwin-job
                  grep -F -- "-o '${hostState.user}' -g '${hostState.group}' '${hostState.endpointDirectories.darwin}'" darwin-job
                  grep -E -- "^exec /nix/store/[^ ]*-coreutils-[^ ]*/bin/chroot --userspec='${hostState.user}:${hostState.group}' / " darwin-job
                  # The job itself runs as root: no UserName, no GroupName.
                  printf '%s' "$darwinLaunchd" > darwin-launchd
                  grep -F '"GroupName":null' darwin-launchd
                  grep -F '"UserName":null' darwin-launchd
                  grep -F 'org.metacraft-labs.runquotad' darwin-launchd
                  # The account and group, with the default ids and members.
                  test "$darwinAccounts" = '{"group":{"gid":502,"members":["alice"]},"knownGroup":true,"knownUser":true,"user":{"gid":502,"isHidden":true,"uid":390}}' \
                    || { echo "darwin accounts: $darwinAccounts" >&2; exit 1; }

                  printf '%s' "$nixosTmpfiles" > nixos-tmpfiles
                  grep -F '${hostState.directories.linux}' nixos-tmpfiles
                  grep -F '${hostState.endpointDirectories.linux}' nixos-tmpfiles
                  grep -F '${hostState.endpointDirectoryMode}' nixos-tmpfiles
                  grep -F '${hostState.group}' nixos-tmpfiles

                  printf '%s' "$nixosHostConfig" > nixos-host-config
                  grep -Fx 'schema = "runquota.host-config.v1"' nixos-host-config
                  grep -Fx 'memory_bytes = 103079215104' nixos-host-config
                  grep -Fx 'cpu_milli = 16000' nixos-host-config
                  grep -Fx 'compile = 8' nixos-host-config
                  # Every table and key, byte for byte: the NixOS evaluation
                  # sets them all (`nix/tests/host-config-full.nix`).
                  printf '%s' "$hostConfigFull" > host-config-full
                  diff -u host-config-full nixos-host-config
                  test "$hostConfigUnexpected" = '[]'
                  test "$hostConfigFailures" = '[]'
                  # A budget the daemon's reader would refuse does not
                  # evaluate, under either module.
                  printf '%s' "$nixosOverReservedFailures" | grep -F 'services.runquotad.hostConfig.reservations: the classes reserve 6000 milli-CPUs'
                  printf '%s' "$darwinOverReservedFailures" | grep -F 'services.runquotad.hostConfig.reservations: the classes reserve 6000 milli-CPUs'
                  grep -F 'd /etc/runquota 0755 root root -' nixos-tmpfiles
                  printf '%s' "$nixosReload" | grep -F 'runquota config reload'
                  printf '%s' "$darwinHostConfig" > darwin-host-config
                  grep -Fx 'memory_bytes = 25769803776' darwin-host-config
                  # The nix-darwin evaluation sets one key. A table it does
                  # not use is not written: a daemon older than the table
                  # would refuse the file.
                  if grep -E '^\[(admission|benchmark|enforcement|reservation\.)' darwin-host-config; then
                    echo "an unused table was rendered" >&2
                    exit 1
                  fi
                  grep -F '/etc/runquota' darwin-activation

                  # The fleet shipper: every 5 minutes with jitter, as the
                  # daemon's account, at idle priority; the launchd job
                  # under taskpolicy -b.
                  printf '%s' "$nixosShipTimer" > ship-timer
                  grep -F '"wantedBy":["timers.target"]' ship-timer
                  grep -F '"OnUnitActiveSec":"5min"' ship-timer
                  grep -F '"RandomizedDelaySec":"60s"' ship-timer
                  printf '%s' "$nixosShipService" > ship-service
                  grep -F '"User":"${hostState.user}"' ship-service
                  grep -F '"Nice":19' ship-service
                  grep -F '"IOSchedulingClass":"idle"' ship-service
                  grep -F '"Type":"oneshot"' ship-service
                  case "$nixosShipExecStart" in
                    */bin/runquota\ fleet\ ship) ;;
                    *) echo "unexpected shipper ExecStart: $nixosShipExecStart" >&2; exit 1 ;;
                  esac
                  case "$nixosShipPath" in
                    /nix/store/*-curl-*/bin:*) ;;
                    *) echo "the shipper unit's PATH has no store curl first: $nixosShipPath" >&2; exit 1 ;;
                  esac
                  case "$darwinShipPath" in
                    /nix/store/*-curl-*/bin:*) ;;
                    *) echo "the shipper job's PATH has no store curl first: $darwinShipPath" >&2; exit 1 ;;
                  esac
                  printf '%s' "$darwinShip" > darwin-ship
                  grep -F '"StartInterval":300' darwin-ship
                  grep -F '"ProcessType":"Background"' darwin-ship
                  grep -F '"UserName":"${hostState.user}"' darwin-ship
                  grep -F '"args":["/usr/sbin/taskpolicy","-b",' darwin-ship
                  grep -F '/bin/runquota","fleet","ship"]' darwin-ship

                  printf '%s' "$nixosService" > nixos-service
                  grep -F 'RuntimeDirectory' nixos-service
                  grep -F 'StateDirectory' nixos-service

                  # Default: always running, no socket unit, no idle exit.
                  test "$nixosDefaultWantedBy" = '["multi-user.target"]'
                  test "$nixosDefaultSocketEnabled" = 'false'
                  if printf '%s' "$nixosDefaultExecStart" | grep -F -- '--idle-exit-after'; then
                    echo "the default service must not idle out" >&2
                    exit 1
                  fi

                  # Socket activation: the host endpoint, the module's user
                  # and group, 0660, wanted by sockets.target.
                  printf '%s' "$nixosSocket" > nixos-socket
                  grep -F '"listenStreams":["${hostState.endpointDirectories.linux}/${hostState.endpointSocketName}"]' nixos-socket
                  grep -F '"SocketUser":"${hostState.user}"' nixos-socket
                  grep -F '"SocketGroup":"${hostState.group}"' nixos-socket
                  grep -F '"SocketMode":"0660"' nixos-socket
                  grep -F '"wantedBy":["sockets.target"]' nixos-socket
                  grep -F '"FileDescriptorName":"runquotad"' nixos-socket
                  # The class sockets: one unit each, beside the endpoint,
                  # named class-<class>, with the class's keys or the
                  # owner-only defaults, all handed to the one service.
                  printf '%s' "$nixosClassSockets" > nixos-class-sockets
                  grep -F '"runquotad-class-ci":{"FileDescriptorName":"class-ci","Service":"runquotad.service","SocketGroup":"ci","SocketMode":"0660","SocketUser":"${hostState.user}","listenStreams":["${hostState.endpointDirectories.linux}/class-ci.sock"],"wantedBy":["sockets.target"]}' nixos-class-sockets
                  grep -F '"runquotad-class-gpu":{"FileDescriptorName":"class-gpu","Service":"runquotad.service","SocketGroup":"${hostState.group}","SocketMode":"0600","SocketUser":"${hostState.user}","listenStreams":["${hostState.endpointDirectories.linux}/class-gpu.sock"],"wantedBy":["sockets.target"]}' nixos-class-sockets
                  # The account joins a named class group when the daemon
                  # binds the socket, and needs none under socket activation.
                  test "$nixosClassGroups" = '["ci"]'
                  test "$nixosSocketGroups" = '[]'
                  # The darwin account joins the named class group as one of
                  # its members, nothing is made of a decimal gid, and a group
                  # nix-darwin does not manage is refused by name.
                  test "$darwinClassGroupMembers" = '["bob","${hostState.user}"]' \
                    || { echo "darwin ci members: $darwinClassGroupMembers" >&2; exit 1; }
                  test "$darwinGidGroupDeclared" = 'false'
                  test "$darwinClassGroupFailures" = '[]' \
                    || { echo "darwin class group failures: $darwinClassGroupFailures" >&2; exit 1; }
                  printf '%s' "$darwinUnknownClassGroupFailures" | grep -F '`github-runners`' \
                    || { echo "darwin unknown class group failures: $darwinUnknownClassGroupFailures" >&2; exit 1; }
                  printf '%s' "$darwinUnknownClassGroupFailures" | grep -F 'users.knownGroups'
                  # A class socket's owner, group or mode change restarts the
                  # socket-activated service with its sockets; anything else
                  # in the host file, and any change to a socket the daemon
                  # binds itself, stays a reload.
                  test "$nixosClassSocketSwitch" = '{"boundMode":"reload","budget":"reload","group":"restart","mode":"restart","owner":"restart"}' \
                    || { echo "nixos class socket switch: $nixosClassSocketSwitch" >&2; exit 1; }
                  printf '%s' "$nixosLeadingZeroFailures" | grep -F 'reservations.ci.socketGroup: the decimal id \"0610\" has a leading zero' \
                    || { echo "leading zero failures: $nixosLeadingZeroFailures" >&2; exit 1; }
                  test "$nixosSocketSockets" = '["runquotad.socket","runquotad-class-ci.socket","runquotad-class-gpu.socket"]'
                  # The service is started only through the socket, serves
                  # the same endpoint, and carries the idle period.
                  printf '%s' "$nixosSocketService" > nixos-socket-service
                  grep -F '"wantedBy":[]' nixos-socket-service
                  grep -F '"requires":["runquotad.socket","runquotad-class-ci.socket","runquotad-class-gpu.socket"]' nixos-socket-service
                  grep -F 'runquotad.socket' nixos-socket-service
                  grep -F '"RUNQUOTA_SOCKET":"${hostState.endpointDirectories.linux}/${hostState.endpointSocketName}"' nixos-socket-service
                  printf '%s' "$nixosSocketExecStart" | grep -F -- "--idle-exit-after 600"
                  test "$nixosSocketFailures" = '[]'
                  # The idle period without the socket unit is refused.
                  printf '%s' "$nixosIdleWithoutSocketFailures" | grep -F 'idleExitAfter requires services.runquotad.socketActivation'

                  # The capacity-tool text file. With the options set, both
                  # platforms start the daemon with the file and the interval;
                  # without them, neither flag appears (the export stays off).
                  metricsArgs="--metrics-textfile '\?/var/lib/runquota/metrics/runquotad.prom'\? --metrics-interval-millis '\?30000'\?"
                  printf '%s' "$nixosMetricsExecStart" | grep -- "$metricsArgs" \
                    || { echo "nixos metrics ExecStart: $nixosMetricsExecStart" >&2; exit 1; }
                  printf '%s' "$darwinMetricsJobScript" | grep -- "$metricsArgs" \
                    || { echo "darwin metrics job: $darwinMetricsJobScript" >&2; exit 1; }
                  if printf '%s' "$nixosDefaultExecStart" | grep -F -- '--metrics-'; then
                    echo "the default service must not write a metrics text file" >&2
                    exit 1
                  fi
                  if printf '%s' "$darwinJobScript" | grep -F -- '--metrics-'; then
                    echo "the default darwin job must not write a metrics text file" >&2
                    exit 1
                  fi
                  test "$metricsFailures" = '[]' || { echo "metrics failures: $metricsFailures" >&2; exit 1; }
                  # The refusals, on both platforms: a relative path, and the
                  # flag set twice; an interval with no file.
                  for f in "$nixosMetricsBadFailures" "$darwinMetricsBadFailures"; do
                    printf '%s' "$f" | grep -F 'metricsTextfile must be an absolute path' \
                      || { echo "metrics bad failures: $f" >&2; exit 1; }
                    printf '%s' "$f" | grep -F 'set both by metricsTextfile / metricsIntervalMillis and in extraArgs' \
                      || { echo "metrics bad failures: $f" >&2; exit 1; }
                  done
                  printf '%s' "$nixosIntervalOnlyFailures" | grep -F 'metricsIntervalMillis requires services.runquotad.metricsTextfile' \
                    || { echo "interval-only failures: $nixosIntervalOnlyFailures" >&2; exit 1; }
                  # A `%` in the path: doubled in the systemd ExecStart (where `%n`
                  # would otherwise become the unit's name), as written in the
                  # darwin job's script.
                  printf '%s' "$nixosPercentExecStart" | grep -F -- '/var/lib/runquota/metrics/run%%nquota.prom' \
                    || { echo "nixos percent ExecStart: $nixosPercentExecStart" >&2; exit 1; }
                  printf '%s' "$darwinPercentJobScript" | grep -F -- '/var/lib/runquota/metrics/run%nquota.prom' \
                    || { echo "darwin percent job: $darwinPercentJobScript" >&2; exit 1; }
                  if printf '%s' "$darwinPercentJobScript" | grep -F -- 'run%%nquota'; then
                    echo "the darwin job must not double the percent sign" >&2
                    exit 1
                  fi

                  mkdir -p $out
                '';

            repo-requirements =
              pkgs.runCommand "runquota-repo-requirements" { nativeBuildInputs = [ pkgs.just ]; }
                ''
                  cp -R ${./.} source
                  chmod -R u+w source
                  cd source
                  ${pkgs.bash}/bin/bash scripts/check_repo_requirements.sh
                  mkdir -p $out
                '';
            static-helpers =
              pkgs.runCommand "runquota-static-helpers"
                {
                  nativeBuildInputs = [ staticHelperGate ];
                }
                ''
                  mkdir -p hostile-config
                  ${pkgs.coreutils}/bin/env \
                    RUNQUOTA_PINNED_NIM=/usr/bin/false \
                    RUNQUOTA_SOURCE_ROOT="$PWD" \
                    PATH=/runquota-hostile-path \
                    HOME="$PWD/hostile-config" \
                    XDG_CONFIG_HOME="$PWD/hostile-config" \
                    XDG_CONFIG_DIRS="$PWD/hostile-config" \
                    NIMBLE_DIR="$PWD/hostile-config" \
                    NIM_LIB_PREFIX="$PWD/hostile-config" \
                    NIM_CONFIG_DIR="$PWD/hostile-config" \
                    REPROBUILD_SRC="$PWD/hostile-config" \
                    CC=/usr/bin/false \
                    CXX=/usr/bin/false \
                    ${staticHelperGate}/bin/runquota-static-helper-gate
                  mkdir -p $out
                '';
          };

          devShells.default = pkgs.mkShell {
            packages = [
              pkgs.nodejs
              staticHelperGate
              pkgs.just
              pkgs.nim2
              pkgs.nixfmt-rfc-style
              pkgs.repomix
              pkgs.pre-commit
              pkgs.shellcheck
              pkgs.shfmt
              # SQLITE. The stores load the LIBRARY in process, from the path
              # `RUNQUOTA_SQLITE_LIBRARY` (below) records; the `sqlite3` TOOL
              # (the `bin` output, `pkgs.sqlite`'s first) is here for the
              # tests, which inspect and corrupt stores with it, and for a
              # developer reading one. Neither the daemon nor the CLI spawns
              # it.
              pkgs.sqlite
              pkgs.typos
              # THE JOBSERVER CLIENTS `runquota jobserver` IS TESTED AGAINST.
              # Its integration tests run the real tools under the bridge and
              # measure their concurrency: cargo and rustc (an inherited FIFO
              # jobserver plus cargo's own implicit token), GNU make 4.4 (the
              # first make that speaks `--jobserver-auth=fifo:PATH`) and ninja
              # 1.13 (the first ninja that is a jobserver client). A test that
              # cannot find one of them fails rather than skips.
              pkgs.cargo
              pkgs.rustc
              # `runquota run`'s nextest adapter is tested against the real
              # cargo-nextest: the compile it starts and the tests it runs
              # are both measured under the grant.
              pkgs.cargo-nextest
              pkgs.gnumake
              pkgs.ninja
              # PROMETHEUS'S `promtool`, which the capacity-metrics tests run
              # over the file `runquotad --metrics-textfile` writes: the
              # format is checked by the parser and linter of the project
              # that defines it, not by a reimplementation in the test. The
              # `cli` output holds promtool alone, without the server.
              pkgs.prometheus.cli
              # PERL, for the overhead gate's macOS memory-cap probe
              # (`memoryCapProbeScriptMacos`), which touches 1.25 GiB and
              # holds it. Taken from here, not from the host: a self-hosted
              # runner's job PATH need not reach /usr/bin, and a missing perl
              # made both arms of `t_overhead_gate_memory_cap_macos` read the
              # cap as 'unknown'.
              pkgs.perl
              # `flock(1)`, a prerequisite the Nix-daemon budget test declares
              # on Linux and darwin (it serialises its ledger with it). macOS
              # ships none. Only `flock` is exposed, not the rest of
              # util-linux: its `kill`, `script`, `getopt` and the like would
              # shadow the BSD tools the darwin tests run against.
              (pkgs.runCommand "util-linux-flock" { } ''
                mkdir -p $out/bin
                ln -s ${pkgs.util-linux}/bin/flock $out/bin/flock
              '')
            ]
            ++ pkgs.lib.optionals pkgs.stdenv.isLinux [
              # `unshare(1)` and `nsenter(1)` for the tests that need a second
              # kernel uid (`t_session_group_admission`, `t_class_sockets`,
              # `t_foreign_namespace_client` and the others that use user
              # namespaces). Taken from here, not from the host: the second-uid
              # case maps two ranges with two `--map-users` options, and
              # util-linux before 2.40 keeps only the last one. Ubuntu 24.04,
              # GitHub's hosted image, ships 2.39.3, where this user's own uid
              # was left unmapped and the case failed. Only these two are
              # exposed; `newuidmap`/`newgidmap` must stay the host's set-user-id
              # ones.
              (pkgs.runCommand "util-linux-namespaces" { } ''
                mkdir -p $out/bin
                ln -s ${pkgs.util-linux}/bin/unshare $out/bin/unshare
                ln -s ${pkgs.util-linux}/bin/nsenter $out/bin/nsenter
              '')
              pkgs.zig
              pkgs.patchelf
              pkgs.binutils
              pkgs.dpkg
              pkgs.rpm
              pkgs.libarchive
            ];
            inherit (buildSourceEnv) REPROBUILD_PACKAGES_ROOT SHM_LEASE_SRC RUNQUOTA_SQLITE_LIBRARY;
            # The Windows C compiler of `just lint` (see `windowsCc`).
            RUNQUOTA_WINDOWS_CC = windowsCc;
            # The pinned Reprobuild's source tree. The flakeRef carries the
            # pin's rev and narHash, so it is locked; only the source and the
            # one input named below are fetched, none of Reprobuild's others.
            RELEASE_PACKAGING_SRC = pinnedReprobuild.outPath;
            # nim-cli-spec, which the full project DSL the renderers need
            # imports (`clispec`). Taken from the pinned Reprobuild's own
            # lock, so it moves with the pin rather than being a second pin.
            RELEASE_CLI_SPEC_SRC = "${pinnedReprobuild.inputs.nim-cli-spec-src}/src";
            RELEASE_NIMCRYPTO_SRC = inputs.release-nimcrypto-src;
            RELEASE_BEARSSL_SRC = inputs.release-bearssl-src;
            # The committed .pre-commit-config.yaml is the pre-commit hook, run
            # by this shell's pre-commit. git-hooks.nix's installer
            # (`pre-commit-check.shellHook`) is not used: it refuses to replace
            # a committed config and then installs nothing. `pre-commit-check`
            # stays a flake check. Never fails the shell, but says so loudly.
            shellHook = ownRepoOnly ''
              # The cargo shim (reprobuild `repro-cargo-shim`, installed as
              # libexec/repro-cargo-shim/cargo beside the `repro` that ships it) records which
              # units of the target directory a build keeps live, so the daily `repro cargo gc`
              # can free the rest; without a recorded live set gc never touches a target
              # directory. reprobuild docs/cargo-gc.md.
              # Only where the shim exists (a `repro` older than the one that ships it leaves
              # the shell unchanged) and only on Linux until the shim is verified on macOS;
              # REPRO_CARGO_SHIM_DIR names the directory explicitly and opts in on any host.
              # REPRO_CARGO_RECORD=0 switches recording off at run time.
              _cargo_shim_dir="''${REPRO_CARGO_SHIM_DIR:-}"
              if [ -z "$_cargo_shim_dir" ] && [ "$(uname -s)" = Linux ]; then
                if _cargo_shim_repro="$(command -v repro 2>/dev/null)" \
                   && _cargo_shim_repro="$(readlink -f "$_cargo_shim_repro" 2>/dev/null)"; then
                  _cargo_shim_dir="$(dirname "$(dirname "$_cargo_shim_repro")")/libexec/repro-cargo-shim"
                fi
              fi
              if [ -x "$_cargo_shim_dir/cargo" ]; then
                export PATH="$_cargo_shim_dir:$PATH"
              fi
              unset _cargo_shim_dir _cargo_shim_repro

              PATH=${pkgs.git}/bin:${pkgs.coreutils}/bin:$PATH ${pkgs.bash}/bin/bash \
                ${./scripts/install-git-hooks.sh} ${pkgs.lib.getExe pkgs.pre-commit} \
                || echo "warning: the pre-commit hook was not installed; read the diagnostic above, then run 'bash scripts/install-git-hooks.sh \"\$(command -v pre-commit)\"' from this shell." >&2
            '';
          };

          # THE FLEET HUB'S SHELL: the default shell plus a ClickHouse server
          # for `just test-hub` (hub-tests/). Kept out of the default shell
          # because ClickHouse's closure is about 1.4 GB, which every host and
          # runner would otherwise fetch for a suite only the hub needs.
          # ClickHouse refuses to start without a time-zone database, and NixOS
          # has no /usr/share/zoneinfo, hence TZDIR.
          devShells.hub = self'.devShells.default.overrideAttrs (old: {
            # openssl mints the certificate authorities the shipper's
            # pinned-CA case needs, and socat terminates TLS in front of the
            # hub for it (hub-tests/t_fleet_ship.nim).
            nativeBuildInputs = (old.nativeBuildInputs or [ ]) ++ [
              pkgs.clickhouse
              pkgs.openssl
              pkgs.socat
            ];
            RUNQUOTA_CLICKHOUSE = "${pkgs.clickhouse}/bin/clickhouse";
            TZDIR = "${pkgs.tzdata}/share/zoneinfo";
          });
        };
    };
}
