# nix-darwin module: `runquotad` as a launchd daemon, with its account and
# its host-wide directories provisioned by the module.
#
# Exposed as `darwinModules.runquotad` (and `.default`) from the flake.
#
# THE POINT OF THIS FILE IS THE DIRECTORIES AND THEIR OWNER, not the launchd
# job. On macOS the state directory is `/var/db/runquota` and the rendezvous
# directory `/var/run/runquota`; both parents are `root:wheel`, so an
# unprivileged daemon cannot create them, and a directory owned by anyone
# but the `runquota` account is refused by every client. The module
# therefore creates that account, and its launchd job creates both
# directories as root at every start before it drops to the account.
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
  stateDir = hostState.directories.darwin;
  endpointDir = hostState.endpointDirectories.darwin;
  # THE CLASS SOCKETS' GROUPS. launchd hands this job no sockets, so the
  # daemon always binds its class sockets itself, and a process that is not
  # root can give a socket only a group it is in: without the membership
  # the daemon refuses to start (exit 2). So the module's account joins
  # every class's named `socketGroup`, as on NixOS without socket
  # activation. Its primary group is left out: the job sets it as the
  # daemon's gid (`--userspec`), which needs no membership.
  joinsClassSocketGroups = cfg.user == hostState.user && cfg.hostConfig != null;
  classSocketGroups = lib.optionals joinsClassSocketGroups (
    lib.remove cfg.group (hostConfigLib.classSocketGroups cfg.hostConfig)
  );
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
        The account `runquotad` runs as, and the OWNER of the host-wide
        state directory and the rendezvous directory. A client accepts the
        rendezvous directory only when its owner is
        `RUNQUOTA_ENDPOINT_OWNER_UID`, else the `${hostState.user}` account,
        else the client itself, so the default is that account: with it the
        daemon is accepted by every client with no environment set.

        While this keeps its default the module creates the account (see
        `uid`); a host that names another account provisions it itself.
      '';
    };

    group = lib.mkOption {
      type = lib.types.str;
      default = hostState.group;
      description = ''
        The group owning the host-wide state directory AND the rendezvous
        directory. Membership in it is the admission list for "may you
        participate in the managed-resource system on this host": the
        rendezvous directory is `${hostState.endpointDirectoryMode}` and
        the socket is `${hostState.endpointSocketMode}`, so a non-member is
        refused by the KERNEL rather than by anything the daemon runs.

        While this keeps its default the module creates the group (see
        `gid`) and fills it from `members`.
      '';
    };

    uid = lib.mkOption {
      type = lib.types.int;
      default = 390;
      description = ''
        The uid of the `${hostState.user}` account the module creates.
        nix-darwin creates an account only with an explicit id. 390 is free
        on the Macs this default was chosen against: Apple's accounts are
        below 300 or users from 501, and Nix's build users take 301-332
        (older installs) or 351-382. Set it on a host where 390 is taken.
      '';
    };

    gid = lib.mkOption {
      type = lib.types.int;
      default = 502;
      description = ''
        The gid of the `${hostState.group}` group the module creates. Set
        it on a host where 502 is taken by another group.
      '';
    };

    members = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "alice" ];
      description = ''
        The accounts allowed to use RunQuota on this host: they become the
        members of the `${hostState.group}` group, which the rendezvous
        directory and socket admit. An account that is not listed gets no
        lease. Ignored when `group` is not the default; add members to that
        group yourself.
      '';
    };

    observationDb = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "/var/db/runquota/observations.sqlite";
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

    fleetShip.enable = lib.mkOption {
      type = lib.types.bool;
      default = cfg.hostConfig != null && cfg.hostConfig.fleet.enable;
      defaultText = lib.literalExpression "hostConfig.fleet.enable";
      description = ''
        Run `runquota fleet ship` from a launchd job every 5 minutes, as the
        daemon's account, under `taskpolicy -b` (background CPU and I/O
        priority). On by default wherever `hostConfig.fleet` is.
      '';
    };

    fleetShip.curl = lib.mkOption {
      type = lib.types.package;
      default = pkgs.curl;
      defaultText = lib.literalExpression "pkgs.curl";
      description = ''
        The `curl` the shipper runs, first on the job's `PATH`. Never
        Apple's `/usr/bin/curl`: it falls back to the system keychain when
        a certificate fails against `--cacert`, so it does not pin the
        hub's authority, and the shipper refuses it.
      '';
    };

    hostConfig = lib.mkOption {
      type = lib.types.nullOr hostConfigLib.optionType;
      default = null;
      example = lib.literalExpression ''
        { memoryBytes = 25769803776; pools = { compile = 4; }; }
      '';
      description = ''
        The host budget, written declaratively to `${hostConfigLib.path}`.
        Every key is optional; an absent one keeps the daemon's built-in
        default (75% of physical memory, one core per logical processor).
        Activation asks the running daemon to reload it
        (`runquota config reload`) rather than restarting it.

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

        `null` (the default) writes no file and leaves `/etc/runquota` for
        `runquota config set` to write into, as root.

        A reservation's `socketGroup` that names a group puts the daemon's
        account among that group's `members` while `user` keeps its
        default, since the daemon must be in the group to give it the
        class's socket. nix-darwin writes the members only of a group in
        `users.knownGroups`, so such a group must be declared there with a
        `gid`, or the evaluation fails naming it. A decimal gid joins
        nothing. The daemon gains a group it newly joined when it next
        starts, not at a reload: activation prints the refused reload and
        how to restart it. The module's entry merges with the members the
        host declares, so a host that lists the daemon's account there too
        lists it twice, and one that sets that group's `members` with
        `lib.mkForce` drops the module's entry and the daemon's membership.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    # What the daemon's reader would refuse across keys, refused here.
    assertions =
      metricsExport.assertions cfg
      ++ lib.optionals (cfg.hostConfig != null) (
        map (problem: {
          assertion = false;
          message = "services.runquotad.${problem}";
        }) (hostConfigLib.problems { inherit (cfg) extraArgs; } cfg.hostConfig)
      )
      # A membership nix-darwin would never write: it manages only the
      # groups in `knownGroups`, so the daemon would refuse to start at its
      # next launch instead of this evaluation failing now.
      ++ map (group: {
        assertion = builtins.elem group config.users.knownGroups;
        message = "services.runquotad.hostConfig.reservations: the class socket group `${group}` is not managed by nix-darwin, so the daemon's account `${cfg.user}` cannot be made a member of it and the daemon would refuse to start. Declare it in `users.knownGroups` with a gid (`users.groups.${group}.gid`).";
      }) classSocketGroups;

    # THE ACCOUNT. A client accepts the rendezvous directory only when its
    # owner is RUNQUOTA_ENDPOINT_OWNER_UID, else the `runquota` account,
    # else the client itself (`rendezvousPolicy` in libs/runquota_ipc). With
    # no `runquota` account every client expected to own the directory
    # itself, so a daemon run as anyone else was refused by all of them.
    # nix-darwin creates an account only when it is listed in `knownUsers`
    # / `knownGroups` and carries an explicit id, hence `uid` and `gid`.
    users.users = lib.mkIf (cfg.user == hostState.user) {
      ${hostState.user} = {
        uid = cfg.uid;
        gid = cfg.gid;
        home = "/var/empty";
        shell = "/usr/bin/false";
        isHidden = true;
        description = "RunQuota host-wide lease authority";
      };
    };
    users.groups = lib.mkMerge [
      (lib.mkIf (cfg.group == hostState.group) {
        ${hostState.group} = {
          gid = cfg.gid;
          members = cfg.members;
          description = "RunQuota admission list";
        };
      })
      # nix-darwin has no `extraGroups`: the account joins a class socket's
      # group as one of its `members`, a list merged with the members the
      # host declares for that group.
      (lib.genAttrs classSocketGroups (_: {
        members = [ cfg.user ];
      }))
    ];
    users.knownUsers = lib.optional (cfg.user == hostState.user) hostState.user;
    users.knownGroups = lib.optional (cfg.group == hostState.group) hostState.group;

    # ACTIVATION. nix-darwin assembles its activate script from a FIXED list
    # of script names (modules/system/activation-scripts.nix); a script under
    # any other name is evaluated and never run, which is what happened to
    # this module's old `runquotadStateDir`. `postActivation` is in the list
    # and runs last, after `users` and `launchd`. `/etc/runquota` is root's
    # and is created here too, for `runquota config set`, which never creates
    # it. The two daemon-owned directories are the launchd job's (below):
    # /var/run is emptied at every boot, and activation does not run at boot.
    system.activationScripts.postActivation.text = ''
      printf 'provisioning RunQuota host configuration directory %s\n' /etc/runquota
      /usr/bin/install -d -m 0755 -o root -g wheel /etc/runquota
    ''
    + lib.optionalString (cfg.hostConfig != null) ''
      # A changed budget is a RELOAD, never a restart: the running daemon
      # keeps every session and lease. A reload that does not happen fails
      # no activation (no daemon answering is not an error), but it is
      # printed: the daemon may have refused the file, for example a class
      # socket group its running process does not hold yet.
      if ! reloadOutput=$(RUNQUOTA_SOCKET='${endpointDir}/${hostState.endpointSocketName}' \
        '${cfg.package}/bin/runquota' config reload 2>&1); then
        printf 'runquotad did not reload %s:\n%s\n' '${hostConfigLib.path}' "$reloadOutput" >&2
        printf 'If runquotad is running, restart it to apply the file: sudo launchctl kickstart -k system/org.metacraft-labs.runquotad\n' >&2
      fi
    '';

    # A LINK INTO THE STORE, on purpose: `runquota config set` refuses a
    # symbolic link, so an operator is told to change the module rather than
    # having an edit undone by the next activation.
    environment.etc = lib.mkIf (cfg.hostConfig != null) {
      ${hostConfigLib.etcName}.text = hostConfigLib.render cfg.hostConfig;
    };

    # THE JOB RUNS AS ROOT AND THE DAEMON DOES NOT. A job with `UserName`
    # drops privileges before its script runs, so it could not create
    # /var/run/runquota (root's /var/run, emptied at every boot). So the
    # script provisions first, as root, at every start: `install -d` creates
    # each directory or corrects the owner and mode of one that exists
    # (a root-owned leftover included). Then it replaces itself with the
    # daemon as the daemon's account through coreutils `chroot --userspec`:
    # changing a root process's root to `/` changes nothing, and coreutils
    # then sets the supplementary groups, the gid and the uid, in that
    # order, and execs (src/chroot.c). No sudo, so the job does not depend
    # on the host's sudoers.
    launchd.daemons.runquotad = {
      script = ''
        /usr/bin/install -d -m ${hostState.mode} \
          -o '${cfg.user}' -g '${cfg.group}' '${stateDir}'
        /usr/bin/install -d -m ${hostState.endpointDirectoryMode} \
          -o '${cfg.user}' -g '${cfg.group}' '${endpointDir}'
        /usr/bin/install -d -m 0755 -o root -g wheel /etc/runquota
        exec ${pkgs.coreutils}/bin/chroot --userspec='${cfg.user}:${cfg.group}' / ${
          lib.escapeShellArgs (
            [ "${cfg.package}/bin/runquotad" ]
            ++ lib.optionals (cfg.observationDb != null) [
              "--observation-db"
              cfg.observationDb
            ]
            ++ metricsExport.args { inherit cfg; }
            ++ cfg.extraArgs
          )
        }
      '';
      serviceConfig = {
        Label = "org.metacraft-labs.runquotad";
        RunAtLoad = true;
        KeepAlive = true;
      };
    };

    # THE FLEET SHIPPER: a short-lived process a launchd interval job starts,
    # as the daemon's account, at background priority (docs/database.md,
    # "Shipping to the fleet store"). launchd has no random delay; the
    # shipper's exports are small and the hub accepts them in any order.
    launchd.daemons.runquota-fleet-ship = lib.mkIf cfg.fleetShip.enable {
      serviceConfig = {
        Label = "org.metacraft-labs.runquota-fleet-ship";
        ProgramArguments = [
          "/usr/sbin/taskpolicy"
          "-b"
          "${cfg.package}/bin/runquota"
          "fleet"
          "ship"
        ];
        UserName = cfg.user;
        GroupName = cfg.group;
        StartInterval = 300;
        RunAtLoad = false;
        ProcessType = "Background";
        LowPriorityIO = true;
        Nice = 19;
        EnvironmentVariables = {
          RUNQUOTA_SOCKET = "${endpointDir}/${hostState.endpointSocketName}";
          # launchd's default PATH finds Apple's curl, which does not pin.
          PATH = "${cfg.fleetShip.curl}/bin:/usr/bin:/bin:/usr/sbin:/sbin";
        };
      };
    };
  };
}
