# NixOS module: `runquotad` as a system service, with its host-wide state
# directory provisioned by the install step.
#
# Exposed as `nixosModules.runquotad` (and `.default`) from the flake.
#
# THE POINT OF THIS FILE IS THE DIRECTORY, not the unit. `runquotad` mints
# the machine's `host_id` into `${stateDir}/host-id` on first start and
# refuses -- capture off, path named -- if that directory does not exist.
# Nothing in the daemon creates it, deliberately: see `nix/host-state.nix`.
{ self }:
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.services.runquotad;
  hostState = import ../host-state.nix;
  hostConfigLib = import ../host-config.nix { inherit lib; };
  # The capacity-tool text file's options, arguments and refusals, shared
  # with the other platform's module.
  metricsExport = import ./metrics-export.nix { inherit lib; };
  stateDir = hostState.directories.linux;
  # `StateDirectory=` names a path RELATIVE to /var/lib, so the two have to
  # agree. Deriving it rather than writing "runquota" twice keeps a change
  # to `nix/host-state.nix` from silently provisioning the wrong path.
  stateDirName = lib.removePrefix "/var/lib/" stateDir;
  endpointDir = hostState.endpointDirectories.linux;
  # `RuntimeDirectory=` names a path RELATIVE to /run, so the two have to
  # agree. Derived rather than written twice.
  endpointDirName = lib.removePrefix "/run/" endpointDir;
  endpointPath = "${endpointDir}/${hostState.endpointSocketName}";
  # ONE SOCKET PER RESERVATION CLASS, beside the endpoint: its permissions
  # decide who may claim the class. Under socket activation systemd creates
  # each one, from a socket unit of its own -- `FileDescriptorName=`,
  # `SocketUser=`, `SocketGroup=` and `SocketMode=` are per unit, not per
  # `ListenStream=` -- and the daemon finds it by its descriptor name and
  # checks it against its own reading of the host file.
  classSockets = if cfg.hostConfig == null then [ ] else hostConfigLib.classSockets cfg.hostConfig;
  classSocketUnit = class: "runquotad-class-${class.name}";
  # The owner and group a class socket gets: the class's keys, else the
  # daemon's account, which is what the daemon expects when it checks it.
  classSocketUser = class: if class.owner == null then cfg.user else class.owner;
  classSocketGroup = class: if class.group == null then cfg.group else class.group;
  # WHAT A CHANGED CLASS SOCKET NEEDS: A RESTART, NOT A RELOAD. Under socket
  # activation every class socket is systemd's, and the daemon refuses a
  # reload that changes one (it cannot re-apply what systemd owns), and
  # refuses to start with a socket that differs from the host file. Yet
  # switch-to-configuration never restarts a changed `.socket` unit
  # (`handle_modified_unit` in switch-to-configuration-ng), and it compares
  # only units that are ACTIVE. Two things therefore carry the change:
  #
  #   * the service's restart triggers. While it runs, a change restarts it
  #     rather than reloading it (a reload would be refused), and with it
  #     every socket unit it lists in `Sockets=`, started again from the new
  #     configuration. A change to anything else in the host file differs
  #     only in `reloadTriggers` and stays a reload.
  #   * `runquotad-class-sockets.service`, a oneshot that stays active, so
  #     the switch restarts it on the same triggers whether or not the
  #     daemon runs (an idle socket-activated daemon is inactive). It
  #     compares each class socket with its declaration and, for any that
  #     differs, stops the daemon and restarts that socket unit.
  #
  # A class added or dropped changes `Sockets=` and adds or removes a unit,
  # which the switch starts or stops itself.
  classSocketRestartTriggers = map (
    class:
    builtins.toJSON {
      inherit (class) name mode;
      owner = classSocketUser class;
      group = classSocketGroup class;
    }
  ) classSockets;
  # The named groups of the class sockets (a decimal gid names no group).
  classSocketGroups =
    if cfg.hostConfig == null then [ ] else hostConfigLib.classSocketGroups cfg.hostConfig;
  activationSockets = [
    "runquotad.socket"
  ]
  ++ map (class: "${classSocketUnit class}.socket") classSockets;
  # One line per class socket for the apply script: unit, path, owner, group
  # and mode, as systemd is told to create it. The class-name rule and the
  # account-name type keep every field free of spaces and shell syntax.
  classSocketDeclarations = lib.concatMapStrings (
    class:
    "${classSocketUnit class}.socket ${endpointDir}/${class.fileName} ${classSocketUser class} ${classSocketGroup class} ${class.mode}\n"
  ) classSockets;
in
{
  options.services.runquotad = {
    enable = lib.mkEnableOption "the RunQuota host-wide lease authority";

    package = lib.mkOption {
      type = lib.types.package;
      default = self.packages.${pkgs.stdenv.hostPlatform.system}.runquota;
      defaultText = lib.literalExpression "runquota.packages.\${system}.runquota";
      description = "The RunQuota package providing `runquotad`.";
    };

    user = lib.mkOption {
      type = lib.types.str;
      default = hostState.user;
      description = ''
        The system user `runquotad` runs as, and the OWNER of the
        host-wide state directory. The daemon writes the machine's
        `host_id` there on first start, so a directory owned by anyone
        else leaves the host unprovisioned in practice.
      '';
    };

    group = lib.mkOption {
      type = lib.types.str;
      default = hostState.group;
      description = ''
        The group owning the host-wide state directory AND the rendezvous
        directory. Membership in it is the admission control for "may you
        participate in the managed-resource system on this host": the
        rendezvous directory is `${hostState.endpointDirectoryMode}` and
        the socket is `${hostState.endpointSocketMode}`, so a non-member
        is refused by the KERNEL rather than by anything the daemon runs.

        Add a user to this group to let them use RunQuota:
        `users.users.<name>.extraGroups = [ "${hostState.group}" ];`
      '';
    };

    observationDb = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "/var/lib/runquota/observations.sqlite";
      description = ''
        Path to the observation store, used once capture is on. Capture is
        off by default (it costs more than the measurement budget allows);
        naming a store does not turn it on. Add
        `extraArgs = [ "--measurement" "capture=on" ]` to record; see
        `docs/database.md`.
      '';
    };

    inherit (metricsExport.options) metricsTextfile metricsIntervalMillis;

    extraArgs = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "Additional arguments passed to `runquotad`.";
    };

    socketActivation = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Start `runquotad` through a `runquotad.socket` unit instead of at
        boot. systemd binds the host endpoint (`${endpointPath}`, owned by
        the module's user and group, mode `0660`) and starts the service on
        the first connection, holding that connection queued meanwhile; the
        service is then started ONLY through the socket. `false` (the
        default) keeps the always-running unit.

        Each `hostConfig.reservations` entry gets a socket unit of its own,
        and the sockets are systemd's, so the daemon cannot re-apply a
        changed one at reload. A change to a class socket's `socketOwner`,
        `socketGroup` or `socketMode` therefore stops the daemon at the next
        switch, dropping every lease on the host, and the next connection
        starts it again. While the daemon runs, the switch restarts it with
        ALL of its socket units, `runquotad.socket` included; while it is
        idle, `runquotad-class-sockets.service` restarts only the class
        sockets that changed. Any other change to `hostConfig` is still a
        reload. Rolling back to a generation older than this mechanism does
        not apply a class socket change: restart `runquotad.service` and its
        socket units by hand.
      '';
    };

    idleExitAfter = lib.mkOption {
      type = lib.types.nullOr lib.types.ints.positive;
      default = null;
      example = 600;
      description = ''
        Seconds with no client connection after which `runquotad` exits by
        itself (`--idle-exit-after`), counted from start-up or from the
        moment the last connection closed. systemd starts it again on the
        next connection. Requires `socketActivation`: without the socket
        unit nothing would start it again. `null` (the default) never idles
        out.
      '';
    };

    fleetShip = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = cfg.hostConfig != null && cfg.hostConfig.fleet.enable;
        defaultText = lib.literalExpression "hostConfig.fleet.enable";
        description = ''
          Run `runquota fleet ship` from a timer, every 5 minutes with up to
          60 s of jitter, as the daemon's account, at the lowest CPU and I/O
          priority (`nice 19`, idle I/O). On by default wherever
          `hostConfig.fleet` is: a host that ships needs a shipper.
        '';
      };
      cpuAffinity = lib.mkOption {
        type = lib.types.nullOr (lib.types.listOf lib.types.ints.unsigned);
        default = null;
        description = ''
          The CPUs the shipper may run on (`CPUAffinity`): on a benchmark
          host, its housekeeping CPUs, outside the benchmark slot's
          isolated set. Unrestricted when null.
        '';
      };
      curl = lib.mkOption {
        type = lib.types.package;
        default = pkgs.curl;
        defaultText = lib.literalExpression "pkgs.curl";
        description = ''
          The `curl` the shipper runs (it is on the unit's `PATH`; a
          systemd unit's default `PATH` has none).
        '';
      };
    };

    hostConfig = lib.mkOption {
      type = lib.types.nullOr (hostConfigLib.optionType);
      default = null;
      example = lib.literalExpression ''
        {
          memoryBytes = 103079215104; # 96 GiB
          cpuMilli = 16000;
          pools = { compile = 8; fetch = 2; };
          admission.maxWait = "90s";
          reservations.ci = { cpuMilli = 8000; lend = false; };
        }
      '';
      description = ''
        The host budget, written declaratively to
        `${hostConfigLib.path}` (a link into the store). Every
        key is optional; an absent one keeps the daemon's built-in
        default: 75% of physical memory and one core per logical
        processor. A change is applied by RELOADING the running daemon
        (`runquota config reload`), not by restarting it, so switching
        configurations does not drop every build session on the host.

        Every table of the file has options here: `memoryBytes`, `cpuMilli`,
        `writeBytesPerSec` and `pools`, then `admission`, `benchmark`,
        `enforcement` and `reservations.<class>`. With `hostConfig` set the
        file is a store link that `runquota config set` refuses to edit, so
        these options are the only way to set a key. A value the daemon's
        reader would refuse fails the evaluation instead, except a
        reservation judged against a budget this configuration does not
        declare (the built-in default, or a dimension a flag in
        `extraArgs` pins: `--cpu-milli` the CPU, `--memory-bytes` the
        memory, `--machine local=...` both): the daemon refuses that file
        at reload.

        `null` (the default) writes no file and leaves the directory for
        `runquota config set` to write into, as root.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = cfg.idleExitAfter == null || cfg.socketActivation;
        message = "services.runquotad.idleExitAfter requires services.runquotad.socketActivation: a daemon that exits when idle must have a socket unit to start it again.";
      }
    ]
    ++ metricsExport.assertions cfg
    # What the daemon's reader would refuse across keys, refused here.
    ++ lib.optionals (cfg.hostConfig != null) (
      map (problem: {
        assertion = false;
        message = "services.runquotad.${problem}";
      }) (hostConfigLib.problems { inherit (cfg) extraArgs; } cfg.hostConfig)
    )
    # A decimal id with a leading zero, under socket activation: systemd
    # refuses it as `SocketUser=` / `SocketGroup=`, and the apply script would
    # compare "0610" with the "610" the socket reports and stop the daemon at
    # every run. Write the id without the zero.
    ++ lib.optionals cfg.socketActivation (
      lib.concatMap (
        class:
        map
          (key: {
            assertion = false;
            message = "services.runquotad.hostConfig.reservations.${class.name}.${key.option}: the decimal id \"${key.value}\" has a leading zero, which systemd refuses for a socket; write it without one.";
          })
          (
            builtins.filter (key: key.value != null && builtins.match "0[0-9]+" key.value != null) [
              {
                option = "socketOwner";
                value = class.owner;
              }
              {
                option = "socketGroup";
                value = class.group;
              }
            ]
          )
      ) classSockets
    );

    users.users.${cfg.user} = lib.mkIf (cfg.user == hostState.user) {
      isSystemUser = true;
      group = cfg.group;
      description = "RunQuota lease authority";
      # A DAEMON THAT BINDS ITS CLASS SOCKETS ITSELF can give a socket only a
      # group its account is in, and refuses to start otherwise: so the
      # account joins every class's named `socketGroup`. Under socket
      # activation systemd applies the group and the daemon only checks it,
      # so no membership is needed (and none is given).
      extraGroups = lib.optionals (!cfg.socketActivation) classSocketGroups;
    };
    users.groups.${cfg.group} = lib.mkIf (cfg.group == hostState.group) { };

    # THE PROVISIONING. Two mechanisms on purpose, and they are not
    # redundant:
    #
    #   * `StateDirectory=` creates and chowns the directory as part of
    #     starting the unit, which is what makes the daemon's first start
    #     succeed on a freshly-installed host;
    #   * the tmpfiles rule creates it at ACTIVATION, so the directory
    #     exists with the right owner and mode even before the unit has
    #     ever run and even if an operator runs `runquotad` by hand.
    #
    # Neither is the daemon creating it on demand, which is the thing that
    # must not happen: whichever of the two runs first, the owner and the
    # mode are the ones written down here rather than the ones whoever
    # started the daemon happened to have.
    #
    # THE RENDEZVOUS DIRECTORY IS PROVISIONED THE SAME WAY, and for a
    # sharper reason: its GROUP is the admission list. A directory created
    # by whichever process started first carries whatever group that
    # process had, which is either nobody (the daemon is unreachable) or
    # the wrong population (anyone may participate).
    systemd.tmpfiles.rules = [
      "d ${stateDir} ${hostState.mode} ${cfg.user} ${cfg.group} -"
      "d ${endpointDir} ${hostState.endpointDirectoryMode} ${cfg.user} ${cfg.group} -"
      # THE HOST BUDGET FILE'S DIRECTORY: root-owned 0755, like the rest of
      # /etc. The daemon reads the file and never writes it; root writes it,
      # through `hostConfig` below or `runquota config set`, which never
      # creates the directory itself.
      "d /etc/runquota 0755 root root -"
    ];

    environment.etc = lib.mkIf (cfg.hostConfig != null) {
      # A LINK INTO THE STORE, on purpose (no `mode`): `runquota config set`
      # refuses a symbolic link, so an operator is told to change the module
      # rather than having an edit silently undone by the next activation.
      ${hostConfigLib.etcName}.text = hostConfigLib.render cfg.hostConfig;
    };

    # SOCKET ACTIVATION. systemd binds the host endpoint and hands it to the
    # daemon on descriptor 3 (`sd_listen_fds(3)`); the daemon serves it,
    # never unlinks it, and with `--idle-exit-after` exits when idle and is
    # started again on the next connection.
    # The rendezvous directory is still the tmpfiles rule's, so its owner
    # and group stay the ones written down above rather than the socket
    # unit's default `DirectoryMode`.
    #
    # THE CLASS SOCKETS UNDER SOCKET ACTIVATION: one unit, and so one
    # `ListenStream`, per `hostConfig.reservations` entry, each handed to
    # the daemon under the descriptor name `class-<class>`. A host file
    # written by `runquota config set` instead (`hostConfig = null`) cannot
    # declare its class sockets here, and a socket-activated daemon refuses
    # a file that declares a class it was handed no socket for.
    systemd.sockets = lib.mkIf cfg.socketActivation (
      {
        runquotad = {
          description = "RunQuota host-wide lease authority endpoint";
          wantedBy = [ "sockets.target" ];
          listenStreams = [ endpointPath ];
          socketConfig = {
            # Named, so the daemon tells it from the class sockets when it is
            # handed more than one descriptor.
            FileDescriptorName = "runquotad";
            SocketUser = cfg.user;
            SocketGroup = cfg.group;
            # The group is the admission list, exactly as for a socket the
            # daemon binds itself (`endpointSocketMode`).
            SocketMode = hostState.endpointSocketMode;
            DirectoryMode = hostState.endpointDirectoryMode;
          };
        };
      }
      // lib.listToAttrs (
        map (class: {
          name = classSocketUnit class;
          value = {
            description = "RunQuota socket of reservation class ${class.name}";
            wantedBy = [ "sockets.target" ];
            listenStreams = [ "${endpointDir}/${class.fileName}" ];
            socketConfig = {
              Service = "runquotad.service";
              FileDescriptorName = "class-${class.name}";
              SocketUser = classSocketUser class;
              SocketGroup = classSocketGroup class;
              SocketMode = class.mode;
              DirectoryMode = hostState.endpointDirectoryMode;
            };
          };
        }) classSockets
      )
    );

    # See "WHAT A CHANGED CLASS SOCKET NEEDS" above. At boot every socket
    # is new and matches, so this does nothing; after a switch it brings the
    # sockets the switch left alone in line with the configuration.
    systemd.services.runquotad-class-sockets = lib.mkIf (cfg.socketActivation && classSockets != [ ]) {
      description = "Apply changed RunQuota class sockets";
      wantedBy = [ "multi-user.target" ];
      # After the sockets, so a socket the switch did restart is compared in
      # its new state rather than restarted twice (the script also waits).
      after = lib.tail activationSockets;
      restartTriggers = classSocketRestartTriggers;
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
      };
      script = ''
        # Wait for every class socket to be up, owner and mode applied, before
        # looking at it. `After=` is not enough: a switch starts the units it
        # lists independently, and in a VM this ran while systemd was still
        # giving a just-created socket its owner. Starting an active socket
        # unit does nothing; one whose start is under way is waited for.
        # A socket that fails to start or restart does not stop the others
        # from being handled; the unit fails at the end instead.
        failed=0
        systemctl start ${lib.escapeShellArgs (lib.tail activationSockets)} || failed=1
        changed=()
        while read -r unit path owner group mode; do
          # A decimal id is compared as a number, a name as a name.
          case $owner in *[!0-9]*) ownerFormat=%U ;; *) ownerFormat=%u ;; esac
          case $group in *[!0-9]*) groupFormat=%G ;; *) groupFormat=%g ;; esac
          have=$(stat -c "$ownerFormat $groupFormat %a" -- "$path" 2>/dev/null || echo missing)
          want="$owner $group ''${mode#0}"
          if [ "$have" != "$want" ]; then
            echo "$path is \"$have\", declared \"$want\": restarting runquotad and $unit"
            changed+=("$unit")
          fi
        done <<'EOF'
        ${classSocketDeclarations}EOF
        if [ ''${#changed[@]} -gt 0 ]; then
          systemctl stop runquotad.service || failed=1
          # One call: systemd queues every restart, so one that fails does
          # not keep the rest from happening.
          systemctl restart "''${changed[@]}" || failed=1
        fi
        exit "$failed"
      '';
    };

    systemd.services.runquotad = {
      description = "RunQuota host-wide lease authority";
      # STARTED ONLY THROUGH THE SOCKET when it is activated: a boot-time
      # start beside it would race the socket unit for the endpoint.
      wantedBy = lib.optionals (!cfg.socketActivation) [ "multi-user.target" ];
      requires = lib.optionals cfg.socketActivation activationSockets;
      after = [ "local-fs.target" ] ++ lib.optionals cfg.socketActivation activationSockets;
      serviceConfig = {
        Type = "simple";
        # Every socket unit whose descriptors the daemon inherits: the
        # shared one, and the class sockets' (whose unit names differ from
        # the service's, so systemd would not pass them otherwise).
        Sockets = lib.mkIf cfg.socketActivation activationSockets;
        User = cfg.user;
        Group = cfg.group;
        StateDirectory = stateDirName;
        StateDirectoryMode = hostState.mode;
        RuntimeDirectory = endpointDirName;
        RuntimeDirectoryMode = hostState.endpointDirectoryMode;
        # The rendezvous must survive a restart of the unit; recreating it
        # on every start is the "created by whoever started first" defect
        # with extra steps.
        RuntimeDirectoryPreserve = true;
        # The daemon binds the socket at 0660 itself; this keeps a lax
        # inherited umask from being what decides it.
        UMask = "0007";
        ExecStart = lib.escapeShellArgs (
          [ "${cfg.package}/bin/runquotad" ]
          ++ lib.optionals (cfg.observationDb != null) [
            "--observation-db"
            cfg.observationDb
          ]
          ++ lib.optionals (cfg.idleExitAfter != null) [
            "--idle-exit-after"
            (toString cfg.idleExitAfter)
          ]
          ++ metricsExport.args {
            inherit cfg;
            systemd = true;
          }
          ++ cfg.extraArgs
        );
        Restart = "on-failure";
        # A new budget is a RELOAD: the daemon re-reads its file and keeps
        # every session and lease (granted leases are never revoked; see
        # "Changing it under a running daemon" in the host-configuration
        # spec). A restart would drop every build on the host.
        ExecReload = "${cfg.package}/bin/runquota config reload";
      };
      # Also the endpoint a socket-activated daemon compares the handed
      # socket's bound path with; it refuses one bound anywhere else.
      environment.RUNQUOTA_SOCKET = endpointPath;
      reloadTriggers = lib.optional (cfg.hostConfig != null) (hostConfigLib.render cfg.hostConfig);
      restartTriggers = lib.optionals cfg.socketActivation classSocketRestartTriggers;
    };

    # THE FLEET SHIPPER: a short-lived process a timer starts, never a part
    # of the daemon (docs/database.md, "Shipping to the fleet store"). It
    # runs as the daemon's account, which may export, at the lowest CPU and
    # I/O priority the kernel offers, and is not run under a RunQuota
    # lease: background housekeeping must not cost builds admission.
    systemd.services.runquota-fleet-ship = lib.mkIf cfg.fleetShip.enable {
      description = "RunQuota fleet shipper";
      after = [ "runquotad.service" ];
      serviceConfig = {
        Type = "oneshot";
        User = cfg.user;
        Group = cfg.group;
        Nice = 19;
        IOSchedulingClass = "idle";
        CPUSchedulingPolicy = "idle";
        CPUAffinity = lib.mkIf (cfg.fleetShip.cpuAffinity != null) (
          lib.concatMapStringsSep " " toString cfg.fleetShip.cpuAffinity
        );
        ExecStart = "${cfg.package}/bin/runquota fleet ship";
      };
      environment.RUNQUOTA_SOCKET = endpointPath;
      # The shipper runs `curl` for its requests, found on PATH.
      path = [ cfg.fleetShip.curl ];
    };
    systemd.timers.runquota-fleet-ship = lib.mkIf cfg.fleetShip.enable {
      description = "Ship this host's RunQuota observations to the fleet store";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = "5min";
        OnUnitActiveSec = "5min";
        RandomizedDelaySec = "60s";
      };
    };
  };
}
