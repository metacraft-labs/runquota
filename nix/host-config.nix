# The host budget file, `runquotad.toml`, for the Nix modules: the option
# type a module declares it with, and the TOML it renders.
#
# THE SAME PATH AND SHAPE AS `runquota_daemon/host_config`. The daemon reads
# `/etc/runquota/runquotad.toml` (`hostConfigPath`) with a reader
# (`parseHostConfig`) that accepts exactly one subset of TOML and refuses
# anything else, so what is rendered here is that subset and nothing more.
#
# EVERY TABLE AND KEY THE READER ACCEPTS HAS AN OPTION HERE: `[machine]`,
# `[pools]`, `[admission]`, `[benchmark]`, `[enforcement]`, `[memory]` and
# `[reservation.<class>]`. With `hostConfig` set the file is a link into the
# store, and `runquota config set` refuses a link, so this module is then the
# only way to write the file: a key it could not express could not be set on
# that host at all. A KEY ADDED TO THE READER IS ADDED HERE IN THE SAME
# CHANGE. `libs/runquota_daemon/tests/t_host_config_nix_module_covers_reader`
# refuses a reader key that `nix/tests/host-config-full.toml` does not set,
# and `checks.module-eval` in `flake.nix` refuses a rendering of
# `nix/tests/host-config-full.nix` that differs from that file.
#
# A table other than `[machine]` and `[pools]` is rendered only when one of
# its keys is set. A daemon older than a table refuses a file that has it,
# so a configuration that does not use a table must not write its header.
#
# The option types refuse at evaluation what the reader refuses line by
# line. `problems` lists what is left, for the modules' `assertions`: the
# rules the reader judges across keys, and the class names.
{ lib }:
let
  inherit (lib) types;
  positive = types.ints.positive;
  # The reader keeps CPU figures and pool sizes in 32 bits.
  positive32 = types.ints.between 1 4294967295;
  # `[admission] pressure-hold-grants`: the reader's bound
  # (`MaxPressureHoldGrants`).
  holdGrants = types.ints.between 1 1000;
  unsigned32 = types.ints.between 0 4294967295;

  # A bare key of the subset (`isBareKey`), which is also the class-name
  # rule (`reservationClassProblem`) once the length is bounded.
  bareKey = "[A-Za-z0-9_-]+";
  isBareKey = name: builtins.match bareKey name != null;
  isClassName = name: isBareKey name && builtins.stringLength name <= 64;

  # A whole number and a unit: `1500ms`, `90s`, `2m` (`parseDurationMillis`).
  # Twelve digits at most: the reader keeps milliseconds in 64 bits and
  # refuses a figure that does not fit, and twelve digits of minutes do.
  duration = types.strMatching "[0-9]{1,12}(ms|s|m)";
  positiveDuration = types.addCheck duration (text: builtins.match "0+(ms|s|m)" text == null) // {
    description = "positive duration such as \"90s\", \"1500ms\" or \"2m\"";
  };
  # A decimal percentage from 0 to 100, as the file quotes it.
  percent = types.strMatching "(100(\\.0+)?|[1-9]?[0-9](\\.[0-9]+)?)";
  # A positive byte rate as `parseByteRate` reads it: a whole number, an
  # optional unit and an optional `/s` (`"64MiB/s"`, `"500MB"`).
  byteRate =
    types.addCheck
      (types.strMatching "[0-9]{1,9} ?([KMG]i?B|[kmg]i?b)?(/s)?")
      (text: builtins.match "0+ ?([KMG]i?B|[kmg]i?b)?(/s)?" text == null)
    // {
      description = "positive byte rate such as \"64MiB/s\" or \"500MB/s\"";
    };
  # `[admission] load-limit`: "off", or a multiple of the logical processors
  # from 0.1 to 1000 (`host_load.parseLoadLimit`, `MinLoadLimit`,
  # `MaxLoadLimit`). The pattern keeps the text a plain decimal JSON reads,
  # so the bound is checked on its value.
  loadLimit =
    types.addCheck (types.strMatching "off|(0|[1-9][0-9]{0,3})(\\.[0-9]{1,6})?") (
      text:
      text == "off"
      || (
        let
          value = builtins.fromJSON text;
        in
        value >= 0.1 && value <= 1000
      )
    )
    // {
      description = "\"off\", or a multiple of the logical processors from \"0.1\" to \"1000\" such as \"1.5\"";
    };
  # A decimal fraction from 0 to 1 with at most three decimals.
  fraction = types.strMatching "(0(\\.[0-9]{1,3})?|1(\\.0{1,3})?)";
  # The memory-cap factor as the file writes it (a bare number, at most
  # three decimals: `parseFactorMilli`), and at least 1.5, the reader's
  # floor (`MinMemoryCapFactorMilli`). Spelled so it is also a JSON number,
  # which is how the floor is checked.
  memoryCapFactor =
    types.addCheck (types.strMatching "(0|[1-9][0-9]{0,5})(\\.[0-9]{1,3})?") (
      text: builtins.fromJSON text >= 1.5
    )
    // {
      description = "number of at least 1.5 with at most three decimals, such as \"2\" or \"1.5\"";
    };
  # A string of the subset: no quote, no escape. An array item is split at
  # commas, so it carries none either.
  # A user or group name, or a decimal id: no quote, no escape, no space.
  accountName = types.strMatching "[A-Za-z0-9_][A-Za-z0-9_.-]*" // {
    description = "user or group name, or decimal id";
  };
  # `ClassSocketModes` of the daemon's reader.
  classSocketModes = [
    "0600"
    "0660"
    "0666"
  ];
  arrayItem = types.strMatching "[^\"\\\\,\n\r]+" // {
    description = "non-empty string without a quote, a backslash, a comma or a line break";
  };

  admissionOrderKeys = [
    "starvation"
    "priority"
    "cache-deadline"
    "fair-share"
    "arrival"
  ];

  # `DefaultPressureHighPct` / `DefaultPressureLowPct` of the daemon: the
  # reader fills an absent threshold with them before it compares the two.
  defaultPressureHigh = "22";
  defaultPressureLow = "14";
  # `DefaultIoPressureHighPct` / `DefaultIoPressureLowPct`, likewise.
  defaultIoPressureHigh = "60";
  defaultIoPressureLow = "30";
  # `DefaultMemoryPressureHighPct` / `DefaultMemoryPressureLowPct`, likewise;
  # the reader wants high at least `MinMemoryPressureGapPct` (10) above low.
  defaultMemoryPressureHigh = "40";
  defaultMemoryPressureLow = "15";

  # `DefaultMemoryWarningPct` / `DefaultMemoryCriticalPct` of the daemon,
  # filled in the same way before `warning` and `critical` are compared.
  defaultMemoryWarning = "90";
  defaultMemoryCritical = "95";

  nullable =
    type: description:
    lib.mkOption {
      type = types.nullOr type;
      default = null;
      inherit description;
    };

  quoted = value: "\"${value}\"";
  onOff = value: quoted (if value then "on" else "off");
  stringArray = items: "[${lib.concatMapStringsSep ", " quoted items}]";
  entry =
    key: value: spell:
    lib.optional (value != null) "${key} = ${spell value}";
  # A table that is written only when it has a line.
  table =
    header: lines:
    lib.optionals (lines != [ ]) (
      [
        ""
        header
      ]
      ++ lines
    );

  # Saturating, as the daemon adds reservations: two figures near the top
  # of 64 bits are a refusal to report, not an evaluation that aborts.
  maxInt = 9223372036854775807;
  sum = lib.foldl' (total: next: if total > maxInt - next then maxInt else total + next) 0;

  # Which dimensions of the budget `extraArgs` pins, so that the reservations
  # are judged against a budget this configuration does not hold. Read the
  # way `runquotad` reads its arguments: a flag and its value are two
  # arguments. A flag wins over the file for its own dimension only
  # (`resolveBudget` in `libs/runquota_daemon`): `--cpu-milli` the CPU,
  # `--memory-bytes` the memory. `--machine local=CPU,MEMORY,...` pins the
  # local machine whole, both dimensions; a `--machine` that names another
  # machine leaves the local budget to the file, so it pins nothing here.
  pinnedBudget =
    extraArgs:
    let
      count = builtins.length extraArgs;
      # The value each occurrence of `flag` is given.
      valuesOf =
        flag:
        map (i: builtins.elemAt extraArgs (i + 1)) (
          builtins.filter (i: builtins.elemAt extraArgs i == flag) (lib.range 0 (count - 2))
        );
      localMachine = lib.any (lib.hasPrefix "local=") (valuesOf "--machine");
    in
    {
      cpuMilli = localMachine || valuesOf "--cpu-milli" != [ ];
      memoryBytes = localMachine || valuesOf "--memory-bytes" != [ ];
    };

  classSockets =
    cfg:
    lib.mapAttrsToList (name: class: {
      inherit name;
      fileName = "class-${name}.sock";
      owner = class.socketOwner;
      group = class.socketGroup;
      mode = if class.socketMode == null then "0600" else class.socketMode;
    }) cfg.reservations;
in
{
  path = "/etc/runquota/runquotad.toml";

  # The class sockets a configuration declares, for a module that has
  # systemd create them (socket activation): one entry per reservation, with
  # the values the daemon would apply itself. The daemon checks the socket
  # it is handed against its own reading of the file, so these must agree.
  inherit classSocketModes;
  inherit classSockets;

  # The named groups of a configuration's class sockets, each once; a
  # decimal gid names no group and is left out. A daemon that binds its
  # class sockets itself can give a socket only a group its account is in,
  # and refuses to start otherwise, so a module puts its account in each.
  classSocketGroups =
    cfg:
    lib.unique (
      map (class: class.group) (
        builtins.filter (class: class.group != null && builtins.match "[0-9]+" class.group == null) (
          classSockets cfg
        )
      )
    );

  # Relative to /etc, for `environment.etc`.
  etcName = "runquota/runquotad.toml";

  schema = "runquota.host-config.v1";

  optionType = types.submodule {
    options = {
      memoryBytes = nullable positive "`[machine] memory_bytes`: the host memory budget.";
      cpuMilli = nullable positive32 "`[machine] cpu_milli`: the host CPU budget; 1000 is one core.";
      writeBytesPerSec = nullable positive ''
        `[machine] write_bytes_per_sec`: what this host's storage sustains,
        in bytes per second. Reported, not enforced.
      '';
      pools = lib.mkOption {
        type = types.addCheck (types.attrsOf positive32) (
          pools: lib.all isBareKey (builtins.attrNames pools)
        );
        default = { };
        description = ''
          `[pools]`: named counters, NAME = UNITS. A name holds only letters,
          digits, `_` and `-`, the file's bare-key rule. A pool whose name
          has a `.` or a `/` cannot be sized in the file: it takes the
          capacity its builds declare, or a `--pool` flag in `extraArgs`.
        '';
      };

      admission = {
        order = nullable (types.listOf (types.enum admissionOrderKeys)) ''
          `[admission] order`: the admission keys, most significant first,
          each of ${lib.concatStringsSep ", " admissionOrderKeys} at most
          once, and at least one.
        '';
        maxWait = nullable duration ''
          `[admission] max-wait`: the starvation bound, as `"120s"`,
          `"1500ms"` or `"2m"`; `"0s"` turns it off.
        '';
        shareBetweenUsers = nullable (types.enum [
          "drf"
          "none"
        ]) "`[admission] share-between-users`.";
        smallJobsPass = nullable types.bool ''
          `[admission] small-jobs-pass`: a small job known to be short may
          start past a starved request that does not fit. Rendered `"on"` or
          `"off"`.
        '';
        predictive = nullable types.bool ''
          `[admission] predictive`: admit into predicted slack. Rendered
          `"on"` or `"off"`.
        '';
        horizon = nullable positiveDuration "`[admission] horizon`: the admission horizon, a positive duration.";
        pressureHigh = nullable percent ''
          `[admission] pressure-high`: the CPU pressure, a percentage such as
          `"22"` or `"2.5"`, above which the gate closes: reclaim and
          widening stop, and declared grants above the floor wait. Unset:
          `"22"`, about 1.3x load.
        '';
        pressureLow = nullable percent ''
          `[admission] pressure-low`: the CPU pressure below which they
          resume. Not above `pressureHigh`. Unset: `"14"`, above what a
          host at about 1.1x load reads.
        '';
        pressureFloor = nullable positive32 ''
          `[admission] pressure-floor`: milli-CPU. While the CPU pressure
          gate is closed, host leases are still granted while what the
          ledger charges running host leases is below it. Unset: a quarter
          of the CPU budget, at least one slot. Rendered quoted.
        '';
        pressureMaxHold = nullable positiveDuration ''
          `[admission] pressure-max-hold`: how long a request the closed
          gate holds may wait before it is granted at its minimum width
          anyway, at most `pressureHoldGrants` per such interval. Unset:
          `"10s"`.
        '';
        pressureHoldGrants = nullable holdGrants ''
          `[admission] pressure-hold-grants`: how many requests whose hold
          has run out may go past the closed gate in one `pressureMaxHold`
          interval, host-wide. From 1 to 1000. Unset: one per eight CPU slots
          of the budget, at least 2. Rendered
          quoted.
        '';
        ioPressureHigh = nullable percent ''
          `[admission] io-pressure-high`: the I/O pressure (Linux PSI `some`
          avg10, the disk busy share on macOS and Windows), a percentage,
          above which io-heavy and exclusive-io requests are held.
        '';
        ioPressureLow = nullable percent ''
          `[admission] io-pressure-low`: the I/O pressure below which they
          are admitted again. Not above `ioPressureHigh`.
        '';
        ioHeavyRate = nullable byteRate ''
          `[admission] io-heavy-rate`: the learned I/O rate above which a
          command is learned io-heavy, such as `"64MiB/s"`.
        '';
        memoryPressureHigh = nullable percent ''
          `[admission] memory-pressure-high`: the memory pressure (Linux PSI
          memory `full` avg10), a percentage, above which the memory-pressure
          gate closes at once and no new top-level request is granted. Read
          only with the daemon's `memory-pressure` measurement on. At least
          10 above `memoryPressureLow`. Unset: `"40"`.
        '';
        memoryPressureLow = nullable percent ''
          `[admission] memory-pressure-low`: the memory pressure below which
          the gate opens again, once closed for `memoryPressureMinHold`.
          Unset: `"15"`.
        '';
        memoryPressureMinHold = nullable positiveDuration ''
          `[admission] memory-pressure-min-hold`: the smallest time the gate
          stays closed, and how long after it opens grants are spaced by
          `memoryPressureOpenStep`. Unset: `"30s"`.
        '';
        memoryPressureMaxHold = nullable positiveDuration ''
          `[admission] memory-pressure-max-hold`: closed this long, the
          oldest waiting request may be granted, one per such window.
          Unset: `"300s"`.
        '';
        memoryPressureOpenStep = nullable positiveDuration ''
          `[admission] memory-pressure-open-step`: after the gate opens, at
          most one new top-level grant per this. Unset: `"10s"`.
        '';
        loadLimit = nullable loadLimit ''
          `[admission] load-limit`: the host-load ceiling, a multiple of the
          host's logical processors such as `"1.5"` or `"3"` (from `"0.1"`
          to `"1000"`), or `"off"`. While the host's one-minute load is
          above it, no new host lease is granted: not within the pressure
          floor, not on the gate's timer, not within a class reservation.
          Unset: `"1.5"`. A host whose ordinary load sits higher sets its
          own.
        '';
        oversubscription = nullable fraction ''
          `[admission] oversubscription`: the CPU oversubscription target, a
          fraction of the budget from `"0"` to `"1"` with at most three
          decimals (`"0.1"` is ten percent).
        '';
      };

      benchmark = {
        allowedUsers = lib.mkOption {
          type = types.listOf arrayItem;
          default = [ ];
          description = ''
            `[benchmark] allowed-users`: user names or decimal uids that may
            take a benchmark lease besides the daemon's own user and root.
          '';
        };
        allowedGroups = lib.mkOption {
          type = types.listOf arrayItem;
          default = [ ];
          description = "`[benchmark] allowed-groups`: groups whose members may take a benchmark lease.";
        };
        maxQueueWait = nullable positiveDuration "`[benchmark] max-queue-wait`: how long a benchmark may sit queued.";
        maxHold = nullable positiveDuration "`[benchmark] max-hold`: how long a granted benchmark gates admission.";
      };

      fleet = {
        enable = lib.mkOption {
          type = types.bool;
          default = false;
          description = ''
            Whether the file has a `[fleet]` table. Its presence turns
            shipping to the fleet store on for this host: the daemon keeps
            its ship journal from then (docs/database.md, "Shipping to the fleet store").
          '';
        };
        hub = nullable (types.strMatching "https://[^\"\\\\[:space:]]+|http://(127\\.0\\.0\\.1|[[]::1[]]|localhost)([:/][^\"\\\\[:space:]@]*)?") "`[fleet] hub`: the fleet hub's `https://` URL, or an `http://` one on a loopback address, without user information (the shipper's).";
        tokenFile = nullable (types.strMatching "/[^\"\\\\\n\r]*") "`[fleet] token-file`: the absolute path of this host's token (the shipper's).";
        hubCaFile = nullable (types.strMatching "/[^\"\\\\\n\r]*") "`[fleet] hub-ca-file`: the absolute path of the only certificate authority the shipper trusts for an `https://` hub.";
        shareOwners = lib.mkOption {
          type = types.listOf arrayItem;
          default = [ ];
          description = "`[fleet] share-owners`: service accounts (names, decimal uids or globs) whose rows ship.";
        };
        agentOwners = lib.mkOption {
          type = types.listOf arrayItem;
          default = [ ];
          description = "`[fleet] agent-owners`: the accounts the fleet's agents run under, whose rows ship.";
        };
        deferWhileLeased = nullable types.bool "`[fleet] defer-while-leased`: the shipper waits while a lease is live (benchmark hosts).";
      };

      enforcement = {
        cgroups = nullable types.bool ''
          `[enforcement] cgroups`: RunQuota's launchers place their trees in
          cgroups (Linux). Rendered `"on"` or `"off"`. Unset leaves the
          default: on on Linux wherever the host can place trees, quietly
          off where it cannot.
        '';
        jobPriority = nullable types.bool ''
          `[enforcement] job-priority`: the Windows key. The reader accepts
          it on every platform and only Windows launchers act on it.
        '';
        qos = nullable types.bool ''
          `[enforcement] qos`: RunQuota's launchers put reclaimed and
          low-priority trees under the background policy (macOS).
        '';
        memoryCap =
          nullable
            (types.enum [
              "off"
              "advisory"
              "kill"
            ])
            ''
              `[enforcement] memoryCap`: what RunQuota's launchers do with each
              grant's memory cap: nothing (`off`, Windows's default),
              measure and report a breach (`advisory`), or kill the tree that
              passes it (`kill`, the default on Linux and macOS). Unset
              leaves the platform's default, which each launch narrows:
              off on Linux without placement, advisory for a derived
              command id or below a systemd unit where a kill is unsafe.
              A mode set here is applied as is.
            '';
        memoryCapFactor = nullable memoryCapFactor ''
          `[enforcement] memoryCapFactor`: the factor runquotad multiplies a
          command's largest successful tree peak by to compute its memory
          cap; at least 1.5 (the daemon's default is 2). A string, rendered
          as a bare number.
        '';
      };

      memory = {
        floorBytes = nullable types.ints.unsigned ''
          `[memory] floor_bytes`: the memory, in bytes, that must stay
          available after a memory-heavy grant (the daemon's default is
          2 GiB); 0 lets the request alone fit what is available.
        '';
        warning = nullable percent ''
          `[memory] warning`: the share of memory in use, a percentage such
          as `"90"` (the daemon's default), from which the host's level is
          warning and memory-heavy grants stop.
        '';
        critical = nullable percent ''
          `[memory] critical`: the share above which the level is critical
          (the daemon's default is `"95"`). Not below `warning`.
        '';
      };

      reservations = lib.mkOption {
        type = types.attrsOf (
          types.submodule {
            options = {
              cpuMilli = nullable unsigned32 "`cpu-milli`: the CPU the class reserves, in milli-CPUs.";
              memoryBytes = nullable types.ints.unsigned "`memory-bytes`: the memory the class reserves.";
              lend = nullable types.bool ''
                `lend`: whether the class's idle reserved CPU may be lent
                (the daemon's default is true).
              '';
              socketOwner = nullable accountName ''
                `socket-owner`: the owner of the class's socket, a user name
                or decimal uid (the daemon's default: its own user). Only a
                daemon running as root can give the socket to another user.
              '';
              socketGroup = nullable accountName ''
                `socket-group`: the group of the class's socket, a group name
                or decimal gid (the daemon's default: its primary group). The
                daemon's account must be in it.
              '';
              socketMode = nullable (types.enum classSocketModes) ''
                `socket-mode`: who may claim the class by connecting to its
                socket: `"0600"` the owner only (the daemon's default),
                `"0660"` the owner and the group, `"0666"` every local user
                who can reach the rendezvous.
              '';
            };
          }
        );
        default = { };
        description = ''
          `[reservation.<class>]`: one table per class. A class name is 1 to
          64 letters, digits, `_` and `-`. Together the reservations must
          fit the budget in force.
        '';
      };
    };
  };

  # What the reader would refuse although every option is well-formed by
  # itself: the rules it judges across keys, the class names, and an
  # admission order that is empty or lists a key twice. Empty when there is
  # none. The modules turn each into a failed assertion, so a system is
  # never built from a file with one.
  #
  # Two of these are judged here and not by an option's type. The module
  # system rebuilds a type that holds a submodule, which drops a check added
  # to it (the class names). And a check added to a list type sees each
  # definition by itself, before two modules' lists are joined (the order).
  #
  # The reservations are compared with the budget one dimension at a time,
  # only where this configuration sets it and no flag in `extraArgs` pins it
  # (`pinnedBudget`). Against a built-in default (a share of the machine's
  # memory, its processor count) or a `runquotad` flag, only the daemon can
  # judge, and it does: it refuses the file.
  problems =
    {
      extraArgs ? [ ],
    }:
    cfg:
    let
      order = cfg.admission.order;
      high =
        if cfg.admission.pressureHigh == null then defaultPressureHigh else cfg.admission.pressureHigh;
      low = if cfg.admission.pressureLow == null then defaultPressureLow else cfg.admission.pressureLow;
      ioHigh =
        if cfg.admission.ioPressureHigh == null then
          defaultIoPressureHigh
        else
          cfg.admission.ioPressureHigh;
      ioLow =
        if cfg.admission.ioPressureLow == null then defaultIoPressureLow else cfg.admission.ioPressureLow;
      memoryHigh =
        if cfg.admission.memoryPressureHigh == null then
          defaultMemoryPressureHigh
        else
          cfg.admission.memoryPressureHigh;
      memoryLow =
        if cfg.admission.memoryPressureLow == null then
          defaultMemoryPressureLow
        else
          cfg.admission.memoryPressureLow;
      warning = if cfg.memory.warning == null then defaultMemoryWarning else cfg.memory.warning;
      critical = if cfg.memory.critical == null then defaultMemoryCritical else cfg.memory.critical;
      # The percent type admits only what is also a JSON number.
      number = builtins.fromJSON;
      classes = builtins.attrValues cfg.reservations;
      pinned = pinnedBudget extraArgs;
      reserved = key: sum (map (class: if class.${key} == null then 0 else class.${key}) classes);
    in
    map (
      name:
      "hostConfig.reservations: `${name}` is not a class name (1 to 64 letters, digits, `_` and `-`)"
    ) (builtins.filter (name: !isClassName name) (builtins.attrNames cfg.reservations))
    ++ lib.optional (order == [ ]) "hostConfig.admission.order is empty; list at least one key"
    ++ lib.optional (
      order != null && lib.unique order != order
    ) "hostConfig.admission.order lists a key twice: ${lib.concatStringsSep ", " order}"
    ++
      lib.optional (number low > number high)
        "hostConfig.admission: pressureLow (${low}) is above pressureHigh (${high}); an unset one is the daemon's default"
    ++
      lib.optional (number ioLow > number ioHigh)
        "hostConfig.admission: ioPressureLow (${ioLow}) is above ioPressureHigh (${ioHigh}); an unset one is the daemon's default"
    ++
      lib.optional (number memoryHigh - number memoryLow < 10)
        "hostConfig.admission: memoryPressureHigh (${memoryHigh}) is less than 10 above memoryPressureLow (${memoryLow}); an unset one is the daemon's default"
    ++
      lib.optional (number warning > number critical)
        "hostConfig.memory: warning (${warning}) is above critical (${critical}); an unset one is the daemon's default"
    ++
      lib.optional (!pinned.cpuMilli && cfg.cpuMilli != null && reserved "cpuMilli" > cfg.cpuMilli)
        "hostConfig.reservations: the classes reserve ${toString (reserved "cpuMilli")} milli-CPUs, more than cpuMilli (${toString cfg.cpuMilli})"
    ++
      lib.optional
        (!pinned.memoryBytes && cfg.memoryBytes != null && reserved "memoryBytes" > cfg.memoryBytes)
        "hostConfig.reservations: the classes reserve ${toString (reserved "memoryBytes")} bytes, more than memoryBytes (${toString cfg.memoryBytes})";

  render =
    cfg:
    lib.concatStringsSep "\n" (
      [
        "# Written by the runquotad Nix module (services.runquotad.hostConfig)."
        "# Change it there: `runquota config set` refuses a file linked into the store."
        "schema = \"runquota.host-config.v1\""
        ""
        "[machine]"
      ]
      ++ entry "memory_bytes" cfg.memoryBytes toString
      ++ entry "cpu_milli" cfg.cpuMilli toString
      ++ entry "write_bytes_per_sec" cfg.writeBytesPerSec toString
      ++ [
        ""
        "[pools]"
      ]
      ++ lib.mapAttrsToList (name: units: "${name} = ${toString units}") cfg.pools
      ++ table "[admission]" (
        entry "order" cfg.admission.order stringArray
        ++ entry "max-wait" cfg.admission.maxWait quoted
        ++ entry "share-between-users" cfg.admission.shareBetweenUsers quoted
        ++ entry "small-jobs-pass" cfg.admission.smallJobsPass onOff
        ++ entry "predictive" cfg.admission.predictive onOff
        ++ entry "horizon" cfg.admission.horizon quoted
        ++ entry "pressure-high" cfg.admission.pressureHigh quoted
        ++ entry "pressure-low" cfg.admission.pressureLow quoted
        ++ entry "pressure-floor" cfg.admission.pressureFloor (value: quoted (toString value))
        ++ entry "pressure-max-hold" cfg.admission.pressureMaxHold quoted
        ++ entry "pressure-hold-grants" cfg.admission.pressureHoldGrants (value: quoted (toString value))
        ++ entry "io-pressure-high" cfg.admission.ioPressureHigh quoted
        ++ entry "io-pressure-low" cfg.admission.ioPressureLow quoted
        ++ entry "io-heavy-rate" cfg.admission.ioHeavyRate quoted
        ++ entry "memory-pressure-high" cfg.admission.memoryPressureHigh quoted
        ++ entry "memory-pressure-low" cfg.admission.memoryPressureLow quoted
        ++ entry "memory-pressure-min-hold" cfg.admission.memoryPressureMinHold quoted
        ++ entry "memory-pressure-max-hold" cfg.admission.memoryPressureMaxHold quoted
        ++ entry "memory-pressure-open-step" cfg.admission.memoryPressureOpenStep quoted
        ++ entry "load-limit" cfg.admission.loadLimit quoted
        ++ entry "oversubscription" cfg.admission.oversubscription quoted
      )
      ++ table "[benchmark]" (
        lib.optional (
          cfg.benchmark.allowedUsers != [ ]
        ) "allowed-users = ${stringArray cfg.benchmark.allowedUsers}"
        ++ lib.optional (
          cfg.benchmark.allowedGroups != [ ]
        ) "allowed-groups = ${stringArray cfg.benchmark.allowedGroups}"
        ++ entry "max-queue-wait" cfg.benchmark.maxQueueWait quoted
        ++ entry "max-hold" cfg.benchmark.maxHold quoted
      )
      # Written whenever it is enabled, keys or not: the table's presence is
      # what turns shipping on.
      ++ lib.optionals cfg.fleet.enable (
        [
          ""
          "[fleet]"
        ]
        ++ entry "hub" cfg.fleet.hub quoted
        ++ entry "token-file" cfg.fleet.tokenFile quoted
        ++ entry "hub-ca-file" cfg.fleet.hubCaFile quoted
        ++ lib.optional (
          cfg.fleet.shareOwners != [ ]
        ) "share-owners = ${stringArray cfg.fleet.shareOwners}"
        ++ lib.optional (
          cfg.fleet.agentOwners != [ ]
        ) "agent-owners = ${stringArray cfg.fleet.agentOwners}"
        ++ entry "defer-while-leased" cfg.fleet.deferWhileLeased (value: if value then "true" else "false")
      )
      ++ table "[enforcement]" (
        entry "cgroups" cfg.enforcement.cgroups onOff
        ++ entry "job-priority" cfg.enforcement.jobPriority onOff
        ++ entry "qos" cfg.enforcement.qos onOff
        ++ entry "memoryCap" cfg.enforcement.memoryCap quoted
        ++ entry "memoryCapFactor" cfg.enforcement.memoryCapFactor (value: value)
      )
      ++ table "[memory]" (
        entry "floor_bytes" cfg.memory.floorBytes toString
        ++ entry "warning" cfg.memory.warning quoted
        ++ entry "critical" cfg.memory.critical quoted
      )
      # A class declared without a key still gets its header: the reader
      # takes a table without keys as a class that reserves nothing.
      ++ lib.concatLists (
        lib.mapAttrsToList (
          name: class:
          [
            ""
            "[reservation.${name}]"
          ]
          ++ entry "cpu-milli" class.cpuMilli toString
          ++ entry "memory-bytes" class.memoryBytes toString
          ++ entry "lend" class.lend lib.boolToString
          ++ entry "socket-owner" class.socketOwner quoted
          ++ entry "socket-group" class.socketGroup quoted
          ++ entry "socket-mode" class.socketMode quoted
        ) cfg.reservations
      )
    )
    + "\n";
}
