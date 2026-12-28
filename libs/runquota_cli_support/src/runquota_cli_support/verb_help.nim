## THE CLI'S VERB TABLE: every verb and sub-verb `runquota` answers, with the
## text that describes it.
##
## One table feeds three things, so they cannot disagree:
##
## - the general usage (`renderUsage` in `runquota_cli_support`), which is
##   every entry's `synopsis` in table order;
## - each verb's own help (`runquota <verb> --help`, `runquota <verb>
##   <sub-verb> --help`), which is the entry's `synopsis` followed by its
##   `details`: the flags with a one-line meaning each, the exit statuses,
##   and the output's columns or fields;
## - the dispatcher's list of verbs (`isVerb`, `isSubVerb`, `subVerbsOf`):
##   a first word that is not in this table is refused as an unknown verb,
##   so a verb cannot be wired into `runThinApp` without an entry here
##   (`tests/integration/t_cli_unknown_verb_and_help` asks every entry for
##   its help through the shipped binary).
##
## The synopses that a verb's own module also prints in its refusals are
## that module's constants (`configUsage`'s parts, `ExpectGrowthUsage`,
## `EndpointUsage`, the bench usages), reused here rather than copied.
##
## Every synopsis line that names a command starts `  runquota `; the
## renderers substitute the program name the binary was started as.

import std/strutils

import runquota_cli_support/config
import runquota_cli_support/expect_growth_command
import runquota_cli_support/endpoint_command
import runquota_cli_support/bench
from runquota_cli_support/nix_hook import HookVerb

type
  VerbHelp* = object
    ## One command the CLI answers: a verb, or one sub-verb of a verb.
    verb*: string
      ## The first word after the program name.
    subVerb*: string
      ## The second word, for a verb that has sub-verbs; "" for the verb's
      ## own form (`pressure`, `observations --json`, `status`, ...).
    synopsis*: string
      ## The lines shown in the general usage: `  runquota ...` command
      ## lines, then indented prose. Ends with a newline.
    details*: string
      ## What only the verb's own help adds: flags, exit statuses, output.
      ## Ends with a newline.

const
  StatsExitStatuses =
    "  exit status:\n" &
    "    0  ok: rows came back\n" &
    "    2  usage error (an unknown verb, flag or value; nothing was asked)\n" &
    "    3  no answer: no-data, unknown-key or no-rows-in-scope (capture\n" &
    "       works, and nothing matches the query)\n" &
    "    4  no instrument: capture-off, daemon-unreachable or denied; do not\n" &
    "       conclude anything about the work\n"
  StatsScopeFlags =
    "    --all-users      every user's rows, not only the caller's uid\n" &
    "    --all-profiles   every hardware profile, not only this host's\n" &
    "    --json           one JSON document: rows or rankings, status,\n" &
    "                     exit_code, capture_enabled, scope_applied,\n" &
    "                     span_applied, diagnostic and caveats\n" &
    "    --fleet          read the fleet store instead of this host's\n" &
    "                     (with --host NAME, --hardware ID, --repository R,\n" &
    "                     --pool hosts|all); not for capture\n"
  SizingExitStatuses =
    "  exit status:\n" &
    "    0  ok\n" &
    "    2  usage error\n" &
    "    1  the daemon's answer could not be read\n" &
    "    3  no-runs: nothing recorded matches\n" &
    "    4  no instrument (daemon-unreachable, capture off, denied)\n"
  SizingSelectionFlags =
    "    --project P          the project the runs worked for\n" &
    "    --entry-point E      only runs of this entry point\n" &
    "    --since 30d          only runs this recent (a duration: 30d, 12h, 90m)\n" &
    "    --host-profile current|all\n" &
    "                         this host's hardware profile, or every one\n" &
    "    --all-users          every user's runs, not only the caller's\n"
  DaemonExitStatuses =
    "  exit status:\n" &
    "    0  answered\n" &
    "    1  no daemon answered, or it refused (the reason is on stderr; under\n" &
    "       --json, stdout carries {\"error\": ...})\n" &
    "    2  usage error\n"
  LeasesOutput =
    "  output: {\"leases\": [...]}, each lease {id, session_id,\n" &
    "    candidate_id, label, command_stats_id, state, purpose, resources,\n" &
    "    io_class, io_class_learned, expected_memory_bytes,\n" &
    "    expected_memory_applied, state_dependent_peak, peak_memory_bytes,\n" &
    "    process_count, child_process_id, witness {path, problem,\n" &
    "    waiting_for}, parent_lease_id, recharged, width\n" &
    "    {min_milli, preferred_milli, granted_milli, target_milli, ...},\n" &
    "    reclaimed, virtual_machine, diagnostic {code, message, detail}};\n" &
    "    another owner's lease shows only id, other_owner, state, purpose,\n" &
    "    resources and width; and \"warnings\": [...], one text each,\n" &
    "    only when there is one\n"
  InspectionDetails =
    "  flags:\n" &
    "    --json   required: the answer is the daemon's inspection JSON\n" &
    DaemonExitStatuses

  VerbHelpTable*: seq[VerbHelp] = @[
    VerbHelp(verb: "status",
      synopsis: "  runquota status [--json]\n",
      details:
    "    the daemon's counters, its budget and what is reserved, one line\n" &
    "    per session group, class and registered virtual machine, and this\n" &
    "    client's enforcement and measurement records\n" &
    "  flags:\n" &
    "    --json   one JSON object: the daemon's status object with the\n" &
    "             client's records added as enforcement, measurement and\n" &
    "             (with placement on) memory_cap_unit\n" &
    DaemonExitStatuses &
    "  output (text): 'name: value' lines (sessions, leases,\n" &
    "    supervisor_lost_leases, finished_leases, total_granted,\n" &
    "    total_finished, host_id, total_rejected, total_wait_micros,\n" &
    "    admission_*, memory_pressure*), then 'class:', 'session_group:'\n" &
    "    and 'virtual_machine' lines of key=value fields\n"),
    VerbHelp(verb: "sessions",
      synopsis: "  runquota sessions --json\n",
      details: "    the registered client sessions\n" & InspectionDetails &
        "  output: {\"sessions\": [...]}, each {id, name, version,\n" &
        "    session_group}; another owner's session is {other_owner: true}\n"),
    VerbHelp(verb: "leases",
      synopsis: "  runquota leases --json\n",
      details: "    every live lease, with its label and stats key\n" &
        InspectionDetails & LeasesOutput),
    VerbHelp(verb: "leases", subVerb: "release",
      synopsis: "  runquota leases release LEASE [--force]\n",
      details:
    "    ends a lease whose client is lost (supervisor_lost) and which waits\n" &
    "    for a cgroup that never empties or cannot be read; 'waiting_for' in\n" &
    "    'runquota leases --json' says so. Look first: work that still runs\n" &
    "    is no longer accounted for. Only root or the daemon's own account\n" &
    "    may do it.\n" &
    "  flags:\n" &
    "    --force   also while the cgroup holds a process, or while nobody\n" &
    "              can tell whether the lease's work has ended\n" &
    "  exit status:\n" &
    "    0  released\n" &
    "    1  not released, with the reason (not permitted, no such lease, its\n" &
    "       client is there, its child still runs, or it needs --force)\n" &
    "    2  usage error\n"),
    VerbHelp(verb: "topology",
      synopsis: "  runquota topology --json\n",
      details: "    the machine topology the daemon admits against\n" &
        InspectionDetails &
        "  output: one object with machines[] {id, cpu_milli, memory_bytes,\n" &
        "    io_slots, cpu_share_group}, cpu_share_groups[], pools[] {name,\n" &
        "    units, owner}, admission_oversubscription, reservations[]\n" &
        "    {class, cpu_milli, memory_bytes, lend} and host_config {path,\n" &
        "    source, reloads, reloads_refused, pinned_by_flags}\n"),
    VerbHelp(verb: "estimates",
      synopsis: "  runquota estimates --json\n",
      details:
    "    the daemon's learned estimates per command stats key: memory, the\n" &
    "    CPU shape, and the learned I/O class with its figures\n" &
    InspectionDetails &
    "  output: one object with estimates[] (per stats key:\n" &
    "    command_stats_id, conservative_memory_bytes,\n" &
    "    recent_peak_memory_bytes, sample_count, max_observed_peak_bytes,\n" &
    "    declared_cap_bytes, corroborated_peak_bytes, learned_width, ...),\n" &
    "    declarations[] {command_stats_id, declared_cap_bytes,\n" &
    "    declared_by_uid, declared_unix_millis} and cpu_estimates[]\n" &
    "    (command_stats_id, conservative_cpu_millis, shape_milli_cpu,\n" &
    "    expected_duration_by_width, learned_io_class, io_learned,\n" &
    "    conservative_io_rate_bytes, conservative_io_wait_permille, ...)\n"),
    VerbHelp(verb: "observations",
      synopsis: "  runquota observations --json\n",
      details:
    "    whether capture is on, which store is open, and how many in-flight\n" &
    "    client reports were accepted, refused or dropped; the fleet\n" &
    "    shipper's state is its 'fleet' field\n" &
    InspectionDetails &
    "  output: {\"observations\": {...}} with capture_enabled, store_path,\n" &
    "    store_status, store_report, store_healthy, store_read_failures,\n" &
    "    store_read_failure, owner_table, owner_table_failure,\n" &
    "    owner_rows_dropped, owner_table_retries,\n" &
    "    write_stats_disabled, fleet, accepted,\n" &
    "    rejected, queued, dropped, write_failures, last_write_error,\n" &
    "    lost_leases_reaped, run_ends_written, run_ends_lost,\n" &
    "    extension_rows, estimate_rows_written, measurements and further\n" &
    "    counters\n"),
    VerbHelp(verb: "explain",
      synopsis: "  runquota explain SESSION_ID\n",
      details:
    "    the leases belonging to one session\n" &
    "  arguments:\n" &
    "    SESSION_ID   a session's number, as 'runquota sessions --json'\n" &
    "                 lists it\n" &
    DaemonExitStatuses &
    LeasesOutput),
    VerbHelp(verb: "daemon", subVerb: "start",
      synopsis:
    "  runquota daemon start [RUNQUOTAD_ARG...]\n" &
    "    starts a detached runquotad (with those flags) unless one answers;\n" &
    "    its output goes to --log-file, by default the per-user runquotad.log\n",
      details:
    "  arguments:\n" &
    "    RUNQUOTAD_ARG...   passed to runquotad as given (--socket,\n" &
    "                       --log-file FILE, --no-write-stats, ...)\n" &
    "  exit status:\n" &
    "    0  a daemon answers (one already did, or the started one became\n" &
    "       ready; then 'runquotad log: FILE' is printed)\n" &
    "    1  the started daemon did not become ready (see its log)\n"),
    VerbHelp(verb: "daemon", subVerb: "stop",
      synopsis:
    "  runquota daemon stop [--wait] [--timeout SECONDS]\n" &
    "    the daemon exits once no client is connected to it; it cuts off no\n" &
    "    build in flight. --wait waits for the exit (exit 3 on timeout)\n",
      details:
    "  flags:\n" &
    "    --wait              wait until the daemon stops answering\n" &
    "    --timeout SECONDS   how long --wait waits (default 60)\n" &
    "  exit status:\n" &
    "    0  stopping, stopped, or no daemon answers (nothing to stop)\n" &
    "    1  the daemon refused (a service manager or another principal\n" &
    "       owns its lifetime)\n" &
    "    2  usage error\n" &
    "    3  --wait timed out with the daemon still answering\n"),
    VerbHelp(verb: "daemon", subVerb: "status",
      synopsis: "  runquota daemon status\n",
      details: "    the same text as 'runquota status'\n" & DaemonExitStatuses),
    VerbHelp(verb: "daemon", subVerb: "pin",
      synopsis:
    "  runquota daemon pin [RUNQUOTAD | --clear]\n" &
    "    pins the runquotad every session of this user starts (POSIX): repro\n" &
    "    reads it after RUNQUOTAD_BIN and before PATH. With no argument,\n" &
    "    prints the pin; --clear removes it\n",
      details:
    "  arguments and flags:\n" &
    "    RUNQUOTAD   the runquotad executable to pin\n" &
    "    --clear     remove the pin\n" &
    "  exit status:\n" &
    "    0  printed, pinned or cleared\n" &
    "    1  the pin was refused, or the one recorded no longer applies\n" &
    "    2  usage error, or not a POSIX host\n"),
    VerbHelp(verb: "session", subVerb: "set",
      synopsis:
    "  runquota session set GROUP [--priority urgent|high|normal|low]\n" &
    "      [--cache-deadline YYYY-MM-DDTHH:MM:SSZ|none | --cache-ttl SECONDS]\n" &
    "    change a session group's priority or prompt-cache deadline; only the\n" &
    "    group's owner may (exit 1 when the daemon refuses, 2 on bad arguments)\n",
      details:
    "  flags:\n" &
    "    --priority LEVEL        urgent, high, normal or low\n" &
    "    --cache-deadline TIME   a UTC time YYYY-MM-DDTHH:MM:SSZ, or none to\n" &
    "                            clear it\n" &
    "    --cache-ttl SECONDS     a deadline SECONDS from now\n" &
    "  exit status:\n" &
    "    0  changed\n" &
    "    1  the daemon refused or could not be reached\n" &
    "    2  usage error\n" &
    "  output: 'session_group: GROUP priority=... cache_deadline=...\n" &
    "    sessions=N'\n"),
    VerbHelp(verb: "config", subVerb: "path",
      synopsis: configPathSynopsis,
      details:
    "    prints the host budget file's path\n" &
    "  exit status: 0\n"),
    VerbHelp(verb: "config", subVerb: "show",
      synopsis: configShowSynopsis,
      details:
    "    the budget file's settings and the running daemon's\n" &
    "  output: 'host configuration: PATH', then one 'KEY = VALUE' line\n" &
    "    per key (machine.memory_bytes, machine.cpu_milli, pools.NAME,\n" &
    "    admission.order, admission.max-wait,\n" &
    "    admission.share-between-users, admission.small-jobs-pass,\n" &
    "    admission.predictive), then 'in force (runquotad at SOCKET):' and\n" &
    "    the daemon's memory_bytes, cpu_milli and pools\n" &
    "  flags:\n" &
    "    --file PATH   a budget file other than the host's\n" &
    "  exit status: 0 shown; 1 the file or the daemon could not be read;\n" &
    "    2 usage error\n"),
    VerbHelp(verb: "config", subVerb: "set",
      synopsis: configSetSynopsis,
      details:
    "    KEY and VALUE as described under 'runquota config reload'\n" &
    "  flags:\n" &
    "    --file PATH    edit this file instead of the host's\n" &
    "    --no-reload    do not ask the running daemon to reload it\n" &
    "  exit status: 0 written; 1 refused (the daemon's reader rejects the\n" &
    "    edit, or the file cannot be written); 2 usage error\n"),
    VerbHelp(verb: "config", subVerb: "unset",
      synopsis: configUnsetSynopsis,
      details:
    "  flags:\n" &
    "    --file PATH    edit this file instead of the host's\n" &
    "    --no-reload    do not ask the running daemon to reload it\n" &
    "  exit status: 0 removed; 1 refused; 2 usage error\n"),
    VerbHelp(verb: "config", subVerb: "reload",
      synopsis: configReloadSynopsis,
      details:
    "  exit status: 0 reloaded; 1 the daemon refused it or could not be\n" &
    "    reached; 2 usage error\n"),
    VerbHelp(verb: HookVerb,
      synopsis:
    "  runquota nix-build-hook VERBOSITY\n" &
    "    a nix-daemon build hook (build-hook = <path> nix-build-hook in nix.conf):\n" &
    "    each derivation build waits for a lease in its requester's session\n" &
    "    group, as wide as the build's cores; with no daemon, builds unadmitted\n",
      details:
    "  arguments:\n" &
    "    VERBOSITY   the verbosity Nix appends; the hook then speaks Nix's\n" &
    "                build-hook protocol on its standard streams\n" &
    "    --hold ...  internal: the hook starts its lease holders this way\n" &
    "  exit status: 0 when Nix ends the operation; 1 on a platform where\n" &
    "    the hook cannot run\n"),
    VerbHelp(verb: "vm", subVerb: "hold",
      synopsis:
    "  runquota vm hold --name NAME --cpu-milli N --memory-bytes N [--machine ID]\n" &
    "      (--pid PID [--vsock-cid CID] | --started-from-stdin)\n" &
    "      [--restart-grace SECONDS -- PROBE [ARGS...]]\n" &
    "    holds a virtual machine's shape on the host daemon while the VM's\n" &
    "    process runs: prints 'granted LEASE', reads '<pid> [<vsock-cid>]' on\n" &
    "    stdin, prints 'started', releases when that process exits\n",
      details:
    "  flags:\n" &
    "    --name NAME              the VM's name\n" &
    "    --cpu-milli N            its CPU shape, in thousandths of a CPU\n" &
    "    --memory-bytes N         its memory, in bytes or as a size (2GiB)\n" &
    "    --machine ID             the machine it runs on\n" &
    "    --pid PID                the VM's process, already running\n" &
    "    --vsock-cid CID          its vsock context id (with --pid)\n" &
    "    --started-from-stdin     read '<pid> [<vsock-cid>]' on stdin\n" &
    "    --restart-grace SECONDS  keep the hold this long across a restart\n" &
    "                             that PROBE (after --) confirms, and when\n" &
    "                             stdin ends before a pid; choose it longer\n" &
    "                             than the VM's manager needs to start it.\n" &
    "                             A probe failing for the whole grace\n" &
    "                             RELEASES, although the VM may still run\n" &
    "  exit status: 0 the VM's process exited; 1 no lease or the daemon was\n" &
    "    lost; 2 usage error, or not Linux\n" &
    "  output: 'granted LEASE' once the shape is held, then 'started' once\n" &
    "    the VM's process is known\n"),
    VerbHelp(verb: "expect-growth",
      synopsis: ExpectGrowthUsage,
      details:
    "  flags:\n" &
    "    --to SIZE   declare the expected size (at least 1M)\n" &
    "    --reset     withdraw the declaration\n" &
    "    --json      the answer as one JSON object\n" &
    "  output (text): the command's cap figures ('command id:', 'declared\n" &
    "    cap:', 'largest successful peak:', 'last breach:', 'admission\n" &
    "    figure:', 'cap factor:'). --json: command_id, found,\n" &
    "    max_observed_peak_bytes, declared_cap_bytes, declared_by_uid,\n" &
    "    declared_unix_millis, last_breach_cap_bytes,\n" &
    "    last_breach_peak_bytes, last_breach_unix_millis,\n" &
    "    conservative_memory_bytes, factor_milli\n"),
    VerbHelp(verb: "endpoint", subVerb: "attest",
      synopsis: EndpointUsage,
      details:
    "  flags:\n" &
    "    --fd   also hand COMMAND an inherited descriptor of the socket\n"),
    VerbHelp(verb: "pressure",
      synopsis:
    "  runquota pressure [--group GROUP] [--json]\n" &
    "    build-wait pressure per host, session group, open session and class\n" &
    "    (exit 1 when the daemon cannot be reached or predates it, 2 on bad\n" &
    "    arguments)\n",
      details:
    "  flags:\n" &
    "    --group GROUP   only this session group\n" &
    "    --json          the daemon's answer, as the JSON it sent\n" &
    "  exit status: 0 answered; 1 no daemon, or it predates pressure;\n" &
    "    2 usage error\n" &
    "  output (text): 'long-wait threshold: N s', then for the host and\n" &
    "    each group, session and class 'TITLE: N reports over S s (P% of\n" &
    "    reported wall time)', its 'some' and 'full' lines (avg10, avg60,\n" &
    "    avg300, total) and 'waits of 1 s or more: KIND COUNT (S s, N\n" &
    "    long)', then (Linux, without --group) one line per running lease\n" &
    "    with what it holds and uses, the largest unused memory first,\n" &
    "    then 'reports refused: N'. --json: long_wait_millis, host,\n" &
    "    groups[], sessions[], classes[], lease_use, reports_refused;\n" &
    "    each scope has reports, wall_micros, queue_only_reports, some,\n" &
    "    full and waits; lease_use has cpu_measured and leases[]\n"),
    VerbHelp(verb: "pressure", subVerb: "report",
      synopsis:
    "  runquota pressure report [--class CLASS]\n" &
    "    a pool's reporting session: reads 'class-queue <started-unix-millis>\n" &
    "    <length-millis>' lines and reports each as a wait of CLASS's queue\n",
      details:
    "  flags:\n" &
    "    --class CLASS   the class the waits count in (else RUNQUOTA_CLASS)\n" &
    "  output: 'ready SESSION', then per input line 'reported MILLIS',\n" &
    "    'skipped REASON' or 'refused REASON'\n" &
    "  exit status: 0 at end of input; 1 no daemon, or it predates\n" &
    "    classes; 2 usage error\n"),
    VerbHelp(verb: "profile",
      synopsis:
    "  runquota profile [--project P] [--entry-point E] [--quantile Q] [--since 30d] [--host-profile current|all] [--all-users] [--json]\n" &
    "    per project, entry point and host profile: peak memory per job, CPU,\n" &
    "    duration, width and write rate from the observation store\n",
      details:
    "  flags:\n" & SizingSelectionFlags &
    "    --quantile Q         the quantile reported, in (0, 1]\n" &
    "    --json               the answer as one JSON document\n" &
    SizingExitStatuses &
    "  output (text): 'status: S  quantile: Q', then per project, entry\n" &
    "    point and host profile 'P / E on PROFILE: N runs, M executions;\n" &
    "    peak memory .. (max ..), duration .. ms, write .. B/s', 'note:'\n" &
    "    caveats and the host's measurement record. --json: status,\n" &
    "    quantile, profiles[] {project, entry_point, host_profile, runs,\n" &
    "    executions, peak_memory_bytes, duration_millis,\n" &
    "    write_bytes_per_sec}, caveats, measurement\n"),
    VerbHelp(verb: "sizing",
      synopsis:
    "  runquota sizing --project P --cpus N[,N...] [--entry-point E] [--quantile Q] [--since 30d] [--host-profile current|all] [--all-users] [--json]\n" &
    "    replays the project's recorded runs at N CPUs: the memory N CPUs need\n" &
    "    (a quantile over runs of the peak concurrent memory) plus the baseline\n" &
    "    not attributable to leases; caveats say what data was missing\n",
      details:
    "  flags:\n" & SizingSelectionFlags &
    "    --cpus N[,N...]      the CPU counts to size for (required)\n" &
    "    --quantile Q         the quantile over runs, in (0, 1]\n" &
    "    --json               the answer as one JSON document\n" &
    SizingExitStatuses &
    "  output (text): 'status: S  project: P  quantile: Q  host profile:\n" &
    "    H', 'runs: N replayed of M (...)', 'baseline (foreign RSS): ...',\n" &
    "    one 'N=CPUS: memory .. (max ..), with baseline .., makespan .. ms'\n" &
    "    line per CPU count, 'note:' caveats and the measurement record.\n" &
    "    --json: status, project, quantile, host_profile, runs, baseline,\n" &
    "    sizes[] {cpus, memory_quantile_bytes, memory_max_bytes,\n" &
    "    total_bytes, makespan_quantile_millis}, caveats, measurement\n"),
    VerbHelp(verb: "observations", subVerb: "export",
      synopsis:
    "  runquota observations export --format sizing --project P [--entry-point E] [--since 30d] [--host-profile current|all] [--all-users] [--redact default|strict|none]\n" &
    "    the records sizing replays, as NDJSON on stdout (redacted, default\n" &
    "    policy 'default'); scripts/sizing-replay.mjs replays them offline.\n" &
    "    profile/sizing/export exit codes are those of stats\n",
      details:
    "  flags:\n" &
    "    --format sizing      the only format\n" & SizingSelectionFlags &
    "    --redact default|strict|none\n" &
    "                         how much of each record is redacted\n" &
    SizingExitStatuses &
    "  output: NDJSON on stdout, one record per line, each with a 'type'\n" &
    "    of header (first), run, execution or ambient; the status goes to\n" &
    "    stderr\n" &
    "  an execution's cpu_profile, when it has one: interval_ms, samples and\n" &
    "    missed_readings, the readings not taken on time (the cause is not\n" &
    "    known: a starved host and a busy launcher look the same), derived\n" &
    "    from the duration and the samples, so it may be off by one; null\n" &
    "    when the record's duration is not the launcher's own\n"),
    VerbHelp(verb: "stats-table",
      synopsis: "  runquota stats-table [KEY]\n",
      details:
    "    the daemon's published aggregate table as this client maps it,\n" &
    "    with its retry counter; read without a round trip to the daemon\n" &
    "  arguments:\n" &
    "    KEY   also look up this stats key's published memory estimate\n" &
    "  exit status: 0; 2 usage error\n" &
    "  output: the table's report, then 'KEY: BYTES bytes over N samples\n" &
    "    (KNOWLEDGE)' or why KEY is not resident\n"),
    VerbHelp(verb: "stats", subVerb: "capture",
      synopsis: "  runquota stats capture [--json]\n",
      details:
    "    whether this host's daemon records observations, and its store\n" &
    "  flags:\n" &
    "    --json   one JSON document\n" &
    "  exit status:\n" &
    "    0  capture is on\n" &
    "    2  usage error\n" &
    "    4  capture-off, daemon-unreachable or denied: nothing is being\n" &
    "       recorded, or the question could not be asked\n" &
    "  output (text): 'capture: ON|OFF   status: STATUS', any '! CAVEAT'\n" &
    "    lines, then 'daemon detail: ' and the daemon's observations\n" &
    "    object. --json: verb, status, exit_code, capture_enabled,\n" &
    "    caveats, daemon_observations\n"),
    VerbHelp(verb: "stats", subVerb: "top",
      synopsis:
    "  runquota stats top [KEY] [--limit N] [--all-users] [--all-profiles] [--json]\n",
      details:
    "    the costliest stats keys, per hardware profile\n" &
    "  flags:\n" &
    "    KEY              only this stats key\n" &
    "    --limit N        at most N keys (0: no limit)\n" & StatsScopeFlags &
    StatsExitStatuses &
    "  output: a status header, then per profile the columns total, n,\n" &
    "    max and key\n"),
    VerbHelp(verb: "stats", subVerb: "export",
      synopsis:
    "  runquota stats export [KEY] [--limit N] [--all-users] [--all-profiles] [--json]\n" &
    "    export writes one JSON object per execution to stdout (NDJSON) and its\n" &
    "    status to stderr, so 'stats export | jq ...' works; every recorded\n" &
    "    column is on the row, so jq does the ranking, percentiles and diffing.\n",
      details:
    "  flags:\n" &
    "    KEY              only this stats key\n" &
    "    --limit N        the newest N rows (default 250, refused above 600);\n" &
    "                     exit 4 when they are too large for one answer\n" &
    StatsScopeFlags & StatsExitStatuses &
    "  output: one object per execution, newest first, with every\n" &
    "    recorded column (command_stats_id, started_at_unix_millis,\n" &
    "    duration_millis, exit_status, termination, peak_rss_bytes,\n" &
    "    capture_completeness, run_git_commit, the hardware profile, ...)\n"),
    VerbHelp(verb: "stats", subVerb: "summary",
      synopsis:
    "  runquota stats summary KEY [--limit N] [--all-users] [--all-profiles] [--json]\n" &
    "    summary prints one line per hardware profile over the newest --limit\n" &
    "    rows (default and most 600): runs, p50/p90/max duration over the runs\n" &
    "    that ended by themselves, peak memory, how the runs ended, and the\n" &
    "    last pass and failure.\n" &
    "    stats exit codes: 0 rows returned, 3 no answer (no-data/unknown-key/\n" &
    "    no-rows-in-scope), 4 no instrument (capture-off/daemon-unreachable/denied)\n",
      details:
    "  flags:\n" &
    "    KEY              the stats key to summarise (required)\n" &
    "    --limit N        over the newest N rows (default and most 600; fewer\n" &
    "                     when they are too large for one answer)\n" &
    StatsScopeFlags & StatsExitStatuses &
    "  output: per profile 'PROFILE: n RUNS (C complete, T timed) | p50 .. p90 ..\n" &
    "    max .. | peak rss .. | ENDINGS | last pass .. | last fail ..';\n" &
    "    --json: profiles[] with runs, complete_runs, timed_runs, duration_millis\n" &
    "    {p50,p90,max}, peak_rss_bytes, leaf_peak_bytes, need_bytes,\n" &
    "    need_runs, ended, last_pass, last_fail. leaf_peak_bytes is the peak\n" &
    "    with page cache; need_bytes is what could not be given back, over\n" &
    "    the need_runs runs read to their end; null is not measured\n"),
    VerbHelp(verb: "run",
      synopsis:
    "  runquota run [--width N|MIN:PREF] [--mem SIZE] [--stats-key KEY] [--expect-mem SIZE] [--state-dependent-peak] [--io-class CLASS] [--project P] [--entry-point E] [--adapter NAME|none|list] [--cap] [--lane NAME] [--time-limit DURATION] [--stop-grace SECONDS] [--label TEXT] [--verbose] -- COMMAND [ARG...]\n" &
    "    runs COMMAND under a CPU lease and passes the grant to it through an\n" &
    "    adapter (nim, go, nextest, nix, pnpm, yarn, playwright; --adapter list);\n" &
    "    --cap holds the tree to the granted width (Linux cgroup cpu.max; said\n" &
    "    on stderr where it cannot be enforced); --expect-mem SIZE admits the\n" &
    "    run at SIZE when SIZE is above --mem, in place of the key's learned\n" &
    "    figure, which then neither raises nor lowers it (a hint, never a\n" &
    "    cap); --mem SIZE is a floor the learned figure raises;\n" &
    "    --state-dependent-peak says the command's peak depends on state it\n" &
    "    does not name (cargo's target dir), so its memory cap is never\n" &
    "    learned from its history.\n" &
    "    --lane NAME runs the step in session group NAME (its lane) and gives\n" &
    "    the command RUNQUOTA_SESSION=NAME, in place of an inherited one.\n" &
    "    --label TEXT names this run on its lease (runquota leases); never\n" &
    "    part of the stats key, so runs with different labels and one key\n" &
    "    are learned together. Letters, digits and . _ : / @ -, 80 at most.\n" &
    "    --time-limit 10m ends the command when it has run that long.\n" &
    "    Exits with the command's\n" &
    "    status, 124 at the time limit, 2 on bad arguments, 1 when no lease was granted, 127 when it\n" &
    "    cannot start\n",
      details:
    "  flags:\n" &
    "    --width N|MIN:PREF       CPU slots to ask for (default 1)\n" &
    "    --mem SIZE               memory to reserve (e.g. 512M, 2GiB, 4GB;\n" &
    "                             default 128 MiB); a larger learned figure\n" &
    "                             for KEY raises it. --mem is the lease's\n" &
    "                             reservation, --expect-mem the run's expected\n" &
    "                             peak: the run is admitted at the larger one\n" &
    "    --stats-key KEY          the key the run is recorded and learned\n" &
    "                             under (default run/<program>@<checkout>)\n" &
    "    --expect-mem SIZE        the run's expected peak: admits it at SIZE,\n" &
    "                             in place of KEY's learned figure\n" &
    "    --state-dependent-peak   never learn a memory cap from history\n" &
    "    --io-class CLASS         normal, io-heavy or exclusive-io\n" &
    "    --project P              the project the run works for\n" &
    "    --entry-point E          the entry point it runs\n" &
    "    --adapter NAME|none|list how the grant reaches COMMAND\n" &
    "    --cap                    enforce the granted width\n" &
    "    --lane NAME              the session group the step runs in\n" &
    "    --time-limit DURATION    end COMMAND when it has run this long (90s,\n" &
    "                             10m, 2h; at most 7d): SIGTERM, then the stop\n" &
    "                             grace, then its cgroup is ended (without one,\n" &
    "                             what COMMAND started may outlive it).\n" &
    "                             Waiting for the lease doesn't count\n" &
    "    --stop-grace SECONDS     how long a stopped step may take to end\n" &
    "                             before its cgroup is killed (default 5;\n" &
    "                             RUNQUOTA_STOP_GRACE)\n" &
    "    --label TEXT             this run's name on its lease (default\n" &
    "                             run <program>); not part of KEY\n" &
    "    --verbose, -v            say what was granted and passed\n" &
    "  exit status: COMMAND's; 1 no lease; 2 usage error; 124 COMMAND was\n" &
    "    ended at its --time-limit; 127 COMMAND\n" &
    "    cannot start. --help after -- is COMMAND's, not runquota's\n" &
    "  signals: SIGTERM and SIGHUP are passed to COMMAND. Started in the\n" &
    "    background by a script (runquota run ... &), COMMAND keeps SIGINT\n" &
    "    ignored, as it would without run: Ctrl-C does not end it, SIGTERM does.\n" &
    "    On Linux, a step in a cgroup of its own that is still running after\n" &
    "    the stop grace is ended with its cgroup; so is it when run is killed\n"),
    VerbHelp(verb: "jobserver",
      synopsis:
    "  runquota jobserver [--width N|MIN:PREF] [--mem SIZE] [--expect-mem SIZE] [--stats-key KEY] [--project P] [--entry-point E] [--verbose] -- COMMAND [ARG...]\n" &
    "    runs COMMAND under one lease and serves it a GNU make jobserver (FIFO)\n" &
    "    of N-1 tokens for an N-slot grant, through MAKEFLAGS/CARGO_MAKEFLAGS;\n" &
    "    with RUNQUOTA_PARENT_LEASE set the lease is a sub-lease of that parent.\n" &
    "    Exit statuses as for run\n",
      details:
    "  flags:\n" &
    "    --width N|MIN:PREF   CPU slots to ask for\n" &
    "    --mem SIZE           memory to reserve (e.g. 512M, 2GiB, 4GB)\n" &
    "    --expect-mem SIZE    the run's expected peak: a host lease is admitted\n" &
    "                         at the larger of --mem and SIZE, whatever the\n" &
    "                         command's learned figure (not sent for a sub-lease)\n" &
    "    --stats-key KEY      the key the run is recorded under\n" &
    "    --project P          the project the run works for\n" &
    "    --entry-point E      the entry point it runs\n" &
    "    --verbose, -v        say what was granted\n" &
    "  exit status: COMMAND's; 1 no lease; 2 usage error; 127 COMMAND\n" &
    "    cannot start\n"),
    VerbHelp(verb: "acquire",
      synopsis:
    "  runquota acquire --cpu MILLI --mem SIZE [--label TEXT] [--machine ID] [--stats-key KEY] [--io-class CLASS] [--project P] [--entry-point E] [--benchmark] [--stop-grace SECONDS] [-- COMMAND [ARG...]]\n" &
    "    --project/--entry-point declare what the session works for (sizing);\n" &
    "    they override RUNQUOTA_PROJECT/RUNQUOTA_ENTRY_POINT\n",
      details:
    "  flags:\n" &
    "    --cpu MILLI         CPU in thousandths of a CPU (1000 = one CPU)\n" &
    "    --mem SIZE          memory to reserve (e.g. 512M, 2GiB, 4GB)\n" &
    "    --label TEXT        the lease's label\n" &
    "    --machine ID        the machine the lease is for\n" &
    "    --stats-key KEY     the key the run is recorded under\n" &
    "    --io-class CLASS    normal, io-heavy or exclusive-io\n" &
    "    --project P         the project the session works for\n" &
    "    --entry-point E     the entry point it runs\n" &
    "    --benchmark         a benchmark lease\n" &
    "    --stop-grace SECONDS how long a stopped COMMAND may take to end\n" &
    "                        before its cgroup is killed (default 5;\n" &
    "                        RUNQUOTA_STOP_GRACE)\n" &
    "  output: 'lease ID granted', then (after COMMAND) 'lease ID released'\n" &
    "  exit status: 0 granted and released, or COMMAND's; 1 no lease;\n" &
    "    2 usage error\n" &
    "  signals: SIGTERM and SIGHUP are passed to COMMAND, SIGINT to its\n" &
    "    process group (inside a jobserver the terminal sends it); acquire\n" &
    "    then waits for COMMAND to end. On Linux, a COMMAND in a cgroup of its\n" &
    "    own that is still running after the stop grace is ended with its\n" &
    "    cgroup; so is it when acquire is killed\n"),
    VerbHelp(verb: "bench", subVerb: "record",
      synopsis: benchUsage.replace("usage: runquota ", "  runquota ") & "\n" &
        "    records a benchmark run's results through the daemon, with the CI\n" &
        "    job's OIDC token\n",
      details:
    "  flags:\n" &
    "    --suite NAME                    the benchmark suite\n" &
    "    --direction smaller|bigger      which way is better, for entries\n" &
    "                                    that do not say\n" &
    "    --mode measure|correctness      what the run was\n" &
    "  exit status: 0 recorded; 1 refused or failed (no daemon, capture\n" &
    "    off, a refused token or record); 2 usage or input error\n"),
    VerbHelp(verb: "bench", subVerb: "compare",
      synopsis: compareUsage.replace("usage: runquota ", "  runquota ") & "\n" &
        "    compares FILE.json with the fleet hub's baseline; a markdown\n" &
        "    comment goes to stdout\n",
      details:
    "  flags:\n" &
    "    --suite NAME             the benchmark suite\n" &
    "    --baseline-runs N        attested runs in the baseline (default 10)\n" &
    "    --threshold P%           a regression past this (default 120%)\n" &
    "    --threshold-from-extra   take each metric's threshold from the\n" &
    "                             file\n" &
    "  exit status: 0 no regression; 1 a regression; 2 usage or input\n" &
    "    error; 3 no baseline; 4 comparison unavailable (no token, hub or\n" &
    "    daemon)\n" &
    "  output: a markdown table with the columns metric, value, baseline\n" &
    "    (median of n), change and a verdict (REGRESSION or UNMET where\n" &
    "    one applies)\n"),
    VerbHelp(verb: "bench", subVerb: "history",
      synopsis: historyUsage.replace("usage: runquota ", "  runquota ") & "\n" &
        "    each metric's baseline series per approved hardware class\n",
      details:
    "  flags:\n" &
    "    --suite NAME        the benchmark suite\n" &
    "    --metric M          only this metric\n" &
    "    --repository R      only this repository\n" &
    "    --limit N           at most N results per series (default 50)\n" &
    "    --json              one JSON document\n" &
    "  exit status: 0 printed; 2 usage error; 4 unavailable\n" &
    "  output (text): 'class CLASS', then per record 'SHA  HOST  attempt N\n" &
    "    METRIC=VALUE ...'. --json: the fleet hub's document, classes[]\n" &
    "    {class, records[] {sha, host, attempt, values, os_version,\n" &
    "    kernel_version}}\n"),
    VerbHelp(verb: "fleet", subVerb: "ship",
      synopsis:
    "  runquota fleet ship [--now] [--backfill-since YYYY-MM-DD]\n" &
    "    ships this host's journal to the fleet store (what a timer runs)\n",
      details:
    "  flags:\n" &
    "    --now                        ship even if the backoff says wait\n" &
    "    --backfill-since YYYY-MM-DD  also ship rows from this UTC date\n" &
    "  exit status: 0 shipped, or nothing to do; 1 failed (recorded for\n" &
    "    the next attempt); 2 usage error\n"),
    VerbHelp(verb: "fleet", subVerb: "share",
      synopsis:
    "  runquota fleet share on|off\n" &
    "    the caller's consent to ship their rows to the fleet store; off\n" &
    "    also has the rows shipped so far erased by the next ship\n",
      details:
    "  exit status: 0 done; 1 refused or failed; 2 usage error\n"),
    VerbHelp(verb: "fleet", subVerb: "status",
      synopsis:
    "  runquota fleet status [--json]\n" &
    "    whether this host ships, the journal's cursor and backlog, and the\n" &
    "    shipper's last error\n",
      details:
    "  flags:\n" &
    "    --json   the daemon's fleet object as JSON\n" &
    "  output (text): 'configured: BOOL  journal: on|off', 'acknowledged\n" &
    "    seq: N  backlog: N  failures: N', 'last error: ...' and 'pruned\n" &
    "    before export: TABLE ROWS' lines\n" &
    DaemonExitStatuses),
  ]

  SubVerbPrefixFlags* = [("stats", "--fleet")]
    ## A flag a verb accepts before its sub-verb (`stats --fleet top`); the
    ## sub-verb is then the first word after it.

proc isVerb*(word: string): bool =
  ## Whether `word` is a top-level verb of the CLI.
  for entry in VerbHelpTable:
    if entry.verb == word:
      return true
  false

proc subVerbsOf*(verb: string): seq[string] =
  ## The sub-verbs of `verb`, in table order; empty for a verb with none.
  for entry in VerbHelpTable:
    if entry.verb == verb and entry.subVerb.len > 0 and
        entry.subVerb notin result:
      result.add(entry.subVerb)

proc hasOwnForm*(verb: string): bool =
  ## Whether `verb` runs with no sub-verb (`pressure`, `observations --json`).
  for entry in VerbHelpTable:
    if entry.verb == verb and entry.subVerb.len == 0:
      return true
  false

proc isSubVerb*(verb, word: string): bool =
  word in subVerbsOf(verb)

proc subVerbIndex*(verb: string; args: openArray[string]): int =
  ## Where `verb`'s sub-verb would be in `args` (`args[0]` is the verb):
  ## the first word after the flags `SubVerbPrefixFlags` allows before it.
  ## May be `args.len` when there is no such word.
  result = 1
  while result < args.len and (verb, args[result]) in SubVerbPrefixFlags:
    inc result

proc forProgram(text, programName: string): string =
  text.replace("  runquota ", "  " & programName & " ")

proc renderSynopses*(programName: string): string =
  ## Every entry's synopsis, in table order: the body of the general usage.
  for entry in VerbHelpTable:
    result.add(entry.synopsis.forProgram(programName))

proc renderVerbHelp*(programName, verb: string; subVerb = ""): string =
  ## A verb's own help: with `subVerb`, that sub-verb's entry; without it,
  ## every entry of the verb. Each is its synopsis, then its details.
  result = "usage:\n"
  for entry in VerbHelpTable:
    if entry.verb != verb:
      continue
    if subVerb.len > 0 and entry.subVerb != subVerb:
      continue
    result.add(entry.synopsis.forProgram(programName))
    result.add(entry.details)
  if result.endsWith("\n"):
    result.setLen(result.len - 1)
