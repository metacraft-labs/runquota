# The capacity-tool text file (the daemon's capacity export), shared by the
# NixOS and nix-darwin host modules so both offer the same two options and turn
# them into the same `runquotad` arguments.
#
# `runquotad --metrics-textfile PATH` writes the host's and the session groups'
# capacity figures as a Prometheus text file every 15 s, for node-exporter's
# textfile collector
# (https://github.com/prometheus/node_exporter#textfile-collector). Naming a
# file is what turns the `metrics-export` measurement on; a module without
# `metricsTextfile` passes neither flag, so the default stays off.
{ lib }:
let
  textfileFlag = "--metrics-textfile";
  intervalFlag = "--metrics-interval-millis";
in
{
  options = {
    metricsTextfile = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "/var/lib/runquota/metrics/runquotad.prom";
      description = ''
        Absolute path of the capacity-tool text file (`runquotad
        --metrics-textfile`). `null` (the default) writes none and leaves the
        `metrics-export` measurement off.

        The daemon writes a temporary `.<name>.<pid>.tmp` beside the file and
        renames it over the file, so the DIRECTORY must exist and be writable
        by the daemon's account. A node-exporter textfile directory owned by
        root is not. Name a file in a directory the daemon's account owns, and
        let the host's node-exporter read it there (for example, a textfile
        directory of its own for the collector, or a link to the file from
        the collector's directory). Which of these fits is the host's choice.

        A `%` in the path is passed through unchanged: on NixOS the module
        writes it as `%%`, because systemd would otherwise read it as the
        start of a specifier.

        Changing it changes the daemon's command line, so the switch
        RESTARTS `runquotad`, which drops every lease it holds. It does not
        reload.
      '';
    };

    metricsIntervalMillis = lib.mkOption {
      type = lib.types.nullOr lib.types.ints.positive;
      default = null;
      example = 30000;
      description = ''
        How often the text file is written, in milliseconds
        (`runquotad --metrics-interval-millis`). `null` keeps the daemon's
        default, 15 s. Requires `metricsTextfile`.
      '';
    };
  };

  # The arguments the two options add to `runquotad`'s command line.
  #
  # `systemd`: the arguments go into a systemd unit's ExecStart, where `%`
  # starts a specifier (`%h`, `%n`, …) and `%%` is a literal `%`
  # (https://www.freedesktop.org/software/systemd/man/latest/systemd.unit.html#Specifiers).
  # A path with a `%` would otherwise reach the daemon changed, or make the
  # unit fail to load, so the path's `%` is doubled there. A launchd job's
  # script expands nothing, so on darwin the path is passed as written.
  args =
    {
      cfg,
      systemd ? false,
    }:
    lib.optionals (cfg.metricsTextfile != null) [
      textfileFlag
      (if systemd then lib.replaceStrings [ "%" ] [ "%%" ] cfg.metricsTextfile else cfg.metricsTextfile)
    ]
    ++ lib.optionals (cfg.metricsIntervalMillis != null) [
      intervalFlag
      (toString cfg.metricsIntervalMillis)
    ];

  assertions = cfg: [
    {
      assertion = cfg.metricsTextfile == null || lib.hasPrefix "/" cfg.metricsTextfile;
      message = "services.runquotad.metricsTextfile must be an absolute path, not \"${toString cfg.metricsTextfile}\": the daemon's working directory is not the operator's.";
    }
    {
      assertion = cfg.metricsIntervalMillis == null || cfg.metricsTextfile != null;
      message = "services.runquotad.metricsIntervalMillis requires services.runquotad.metricsTextfile: without a file there is nothing to write.";
    }
    {
      # The same flag twice: the daemon takes the last, and which one that is
      # depends on how the lists happen to be concatenated. Say which to use.
      assertion =
        !(
          (cfg.metricsTextfile != null && builtins.elem textfileFlag cfg.extraArgs)
          || (cfg.metricsIntervalMillis != null && builtins.elem intervalFlag cfg.extraArgs)
        );
      message = "services.runquotad: ${textfileFlag} / ${intervalFlag} are set both by metricsTextfile / metricsIntervalMillis and in extraArgs; set them through the options only.";
    }
  ];
}
