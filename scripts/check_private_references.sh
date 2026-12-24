#!/usr/bin/env bash
#
# Refuse any reference to a private planning document in this repository.
#
# WHY. RunQuota is public. Its specifications, issue records and milestone
# plans for internal work live in private repositories. A comment, doc,
# message or test name that cites one of them ("see <private repo>
# spec/Some-Spec.md § X") explains nothing to a public reader, who cannot
# open it, and the pointer itself publishes internal planning detail (file
# names, plan names, requirement ids). State the reason in place instead:
# say in the comment, doc or message itself why the code is the way it is,
# in words a reader of this repository can check. This repository's own
# `issues/` and `docs/` are public and may be cited freely.
#
# WHAT COUNTS. Every match, in the content of every TRACKED file (binary
# files included: "it is not text" is no reason a reference may be
# published), of any of these extended regular expressions:
#
#   repository  a private planning repository by name: a name ending in
#               `-pm` or `-specs`, any case. (A singular `-spec` is a
#               public contract-specification repository and is allowed.)
#               Also the private development-policy repository and paths
#               into the private infrastructure repository.
#   document    a private specification file: a Markdown name of
#               capitalised, hyphen-joined words (`Some-Spec-Name.md`), or a
#               path under `spec/` (this repository has no `spec/`). No
#               tracked file here is named that way; public docs use
#               lower-case names. Also a private document by its short
#               name before a section sign (`Some-Spec § Section`), the
#               way the specs cite one another.
#   plan        a private milestone plan (`*.milestones.org`).
#   id          a private requirement or milestone id (`RQE-...`, `AREQ<n>`),
#               and the ids of the fleet store's private plan: requirements
#               (`FS-<n>`), milestones (`RFS-...`), threat-model goals,
#               flows and checks (`G<n>`, `FLOW-<n>`, `EVID-<n>`, `CONF-<n>`,
#               `DET-<n>`) and operator decisions (`D<n>`). Say what the
#               requirement or decision is instead.
#   milestone   a private plan's milestone or invariant id (`M13a`, `OS-4`,
#               `MV3`). Say what the milestone delivered or what the
#               invariant requires instead.
#   host        an internal host or a person's account name. Name the role
#               instead: "a 32-core Linux CI host", "a macOS workstation".
#   agent       the name of an agent session that worked on the code.
#   path        a tracked FILE NAME carrying a milestone id (`_m13_`,
#               `-m5-`) or a host name. Name the file for what it holds.
#   issue       a dated issue path (`issues/YYYY-MM-DD-...`) that names none of
#               this repository's own `issues/` files. Issues recorded in a
#               private repository use the same layout, so a bare path is
#               how a private issue gets cited without its repository's
#               name. A path counts as this repository's when it is a prefix
#               of a tracked `issues/` file, so a path wrapped across two
#               comment lines still resolves.
#
# ZERO TOLERANCE. Every such reference was rewritten when this check was
# added, so there is no baseline to ratchet: one match fails the check.
#
# TWO EXCLUSIONS: this script, which has to spell the patterns to search for
# them (its self-test assembles its samples from parts at run time); and a
# library's vendored third-party sources (`libs/*/src/*/vendor/`), which
# are another project's unmodified code, not this repository's writing:
# zstd's `MEM_write64(dt, D4)` is C, not a cited decision. Each vendored
# directory records its origin in a VENDORED.md that IS scanned.
#
# ANTI-VACUITY. A scan that cannot run, or sees nothing, must not read as
# "no references":
#   * `git grep` exiting with anything but 0 (match) or 1 (no match) fails;
#   * the number of tracked files must reach TRACKED_FILE_FLOOR;
#   * NEGATIVE CONTROL: before the tree is scanned, each pattern must find
#     its planted sample in a scratch directory through the same `git grep`
#     call, and must not match a planted clean sample. A pattern that cannot
#     match, or that matches everything, fails the check.
#
# Locate every reference with:  bash scripts/check_private_references.sh
# Exit 0: none. Exit 1: at least one (each printed as path:line:text), or the
# scan or its self-test failed.
set -euo pipefail

cd "$(dirname "$0")/.."

# 666 tracked files when this check was added. A floor, not a pin.
TRACKED_FILE_FLOOR=400

self="scripts/check_private_references.sh"

# Word-split `flags` below must not glob.
set -f

# name|flags|pattern. Flags are extra `git grep` options, word-split; a
# `--not -e X --and` prefix drops a line that also matches X.
patterns=(
  'repository|-i|(^|[^[:alnum:]_])[[:alpha:]][[:alnum:]]*(-[[:alnum:]]+)*-(pm|specs)([^[:alnum:]_-]|$)'
  'repository|-i|metacraft-dev-guidelines|(^|[^[:alnum:]_/.-])infra/(docs|machines)/'
  'document||(^|[^[:alnum:]_-])[A-Z][[:alnum:]]*(-[A-Z0-9][[:alnum:]]*)+\.md([^[:alnum:]_]|$)'
  'document||(^|[^[:alnum:]_/.-])spec/[A-Z]'
  # A short name before a section sign and its title (`Some-Spec § The
  # Title`, `Some-Spec, §"Title"`). A numbered section of a public
  # standard (`Apache-License § 4`) is not this form.
  'document||(^|[^[:alnum:]_-])[A-Z][[:alnum:]]*(-[A-Z][[:alnum:]]*)+,? ?§ ?["A-Z]'
  # A private specification by its bare name, `RunQuota-Some-Spec`.
  'document||(^|[^[:alnum:]_-])RunQuota(-[A-Z][[:alnum:]]*)+([^-.[:alnum:]_]|$)'
  'plan|-i|\.milestones\.org'
  'id||(^|[^[:alnum:]_])(RQE-[A-Z0-9]|AREQ[0-9])'
  # The fleet store plan's ids.
  'id||(^|[^[:alnum:]_-])(FS-[0-9]+[a-z]?|RFS-[A-Z0-9]+|FLOW-[0-9]+|EVID-[0-9]+|CONF-[0-9]+|DET-[0-9]+)([^[:alnum:]_]|$)'
  # Its threat-model goals (`G15`) and operator decisions (`D2`) are cited
  # in a list or parentheses: `(G4)`, `(G16, approved)`, `; D2;`. Standing
  # alone they are ordinary names (the G1 collector, D3.js, PCI D3).
  'id||[(;,] ?(G[0-9]{1,2}[a-z]?|D[0-9]{1,2})[);,]'
  # Milestone and requirement ids of private plans: `M13`, `M13a`, `OS-4`,
  # `MV3`. An Apple chip (`Apple M3 Max`) is a product name, not a plan id.
  # One id is frozen in stored data: the observation store's immutability
  # triggers end their message with `(OS-3)`, and that DDL text is part of
  # every existing store's schema and of its canonical digest, so changing
  # it would make identical stores of two builds digest differently.
  'milestone|--not -e Apple.M[[:digit:]] --and --not -e immutable.after.write.\(OS-3\) --and|(^|[^[:alnum:]_])(M[0-9]+[a-z]?|OS-[0-9]+|SM-[0-9]+|MS-[0-9]+|MV[0-9]+|MP[0-9]+)([^[:alnum:]_]|$)'
  # Internal hosts, the people behind them, and the agents that work on
  # them. Name a host by its role instead: "a 32-core Linux CI host".
  'host|-i|high-mem-server|[a-z]+-ci-bare(-[0-9]+)?|(^|[^[:alnum:]_])(bare|gpu-server)-[0-9]+|home-pc|(^|[^[:alnum:]_])xps(-[a-z0-9]+)?([^[:alnum:]_]|$)|wincibare|win-hms|eli-pc|zahary'
  'host||(^|[^[:alnum:]_/-])m[34]([^[:alnum:]_-]|$)'
  'agent|-i|(^|[^[:alnum:]_])(rq-[a-z0-9]+-mgr|rq-memcap(-win|-mac)?|rq-daemon|agent-upgrades|cg5-edges)([^[:alnum:]_-]|$)'
)

# Files whose bytes are not prose: vector path data (`M200-520q...`) and
# fonts. Every pattern skips them.
not_prose=(':(exclude,glob)**/*.svg' ':(exclude,glob)**/*.woff2')
# Vendored third-party sources (TWO EXCLUSIONS above); their VENDORED.md is
# this repository's and stays in the scan.
vendored=(':(exclude,glob)libs/*/src/*/vendor/**/*.[ch]'
  ':(exclude,glob)libs/*/src/*/vendor/**/LICENSE')

# Lower-case ids are checked in tracked file NAMES only (`bad_paths` below):
# in content they are fixture labels and one wire token, `m1-lease`, which
# every client has sent in its handshake capabilities since the first
# release and which therefore stays as it is.
path_pattern='(^|[/_.-])m[0-9]+[a-z]?([/_.-]|$)|high-mem-server|-ci-bare|eli-pc|zahary|(^|[/_.-])m4([/_.-]|$)'

# bad_paths <file listing>: the listed paths that name a plan id or a host.
bad_paths() {
  grep -i -E -e "$path_pattern" <<<"$1" | sed 's/^/path\t/' || true
}

# scan <extra git-grep options...> -- <pathspec...>: every match of every
# pattern as `path:line:text`, prefixed with the pattern's name. Exits 2 if
# a `git grep` failed outright.
scan() {
  local extra=() status entry name flags pattern
  while [[ $1 != -- ]]; do
    extra+=("$1")
    shift
  done
  shift
  for entry in "${patterns[@]}"; do
    name=${entry%%|*}
    entry=${entry#*|}
    flags=${entry%%|*}
    pattern=${entry#*|}
    status=0
    # shellcheck disable=SC2086  # flags is empty or one option
    git grep "${extra[@]}" --no-color -a -n -E $flags -e "$pattern" -- "$@" |
      while IFS= read -r line; do printf '%s\t%s\n' "$name" "$line"; done ||
      status=${PIPESTATUS[0]}
    if ((status > 1)); then
      echo "check_private_references: git grep failed (exit $status) for the $name pattern" >&2
      return 2
    fi
  done
}

# dangling_issue_refs <tracked issue files> <matches>: the matches (lines of
# `path:line:issues/...`) whose issue path is a prefix of no tracked issue.
dangling_issue_refs() {
  local issues=$1 match ref stem file known
  while IFS= read -r match; do
    [[ -n $match ]] || continue
    ref=${match##*:}
    stem=${ref%.md}
    known=0
    while IFS= read -r file; do
      if [[ -n $file && $file == "$stem"* ]]; then
        known=1
        break
      fi
    done <<<"$issues"
    ((known)) || printf 'issue\t%s\n' "$match"
  done <<<"$2"
}

issue_pattern='issues/20[0-9]{2}-[0-9]{2}-[0-9]{2}-[a-z0-9-]*(\.md)?'

# --- Negative control ------------------------------------------------------
# One planted sample per pattern, spelled from parts so that this file does
# not match itself, and one clean sample that mentions only public things.
scratch=$(mktemp -d)
trap 'rm -rf -- "$scratch"' EXIT
p=pm
s=specs
dash=-
printf 'see reprobuild%s%s/issues for it\n' "$dash" "$p" >"$scratch/repository-1.txt"
printf 'see Other%s%s.\n' "$dash" "$s" >"$scratch/repository-2.txt"
printf 'see metacraft-dev%sguidelines/policies\n' "$dash" >"$scratch/repository-3.txt"
printf 'see infra/%s/runbooks\n' "docs" >"$scratch/repository-4.txt"
printf 'see (Some%sHost%sConfiguration.md)\n' "$dash" "$dash" >"$scratch/document-1.txt"
printf 'see spec/%s for it\n' "Build" >"$scratch/document-2.txt"
printf 'hosts ship (Fleet%sStore %s The shipper)\n' "$dash" "§" >"$scratch/document-3.txt"
printf 'the answer (RunQuota%sObservation-Store, "A store")\n' "$dash" >"$scratch/document-4.txt"
printf 'as said (Build-Engine, %s"Remote builders")\n' "§" >"$scratch/document-5.txt"
printf 'per Campaign.milestones%sorg M3\n' "." >"$scratch/plan-1.txt"
printf 'covers RQE%sM25 and AREQ%s4\n' "$dash" "" >"$scratch/id-1.txt"
printf 'per host (FS%s9).\n' "$dash" >"$scratch/id-2.txt"
printf 'done in RFS%sF2 for it\n' "$dash" >"$scratch/id-3.txt"
printf 'the token is hashed (G%s).\n' "15" >"$scratch/id-4.txt"
printf 'relaxed durability; D%s; the\n' "2" >"$scratch/id-5.txt"
printf 'route vocabulary (FLOW%s2)\n' "$dash" >"$scratch/id-6.txt"
printf 'kept as evidence (EVID%s6)\n' "$dash" >"$scratch/id-7.txt"
printf 'egress policy (CONF%s6)\n' "$dash" >"$scratch/id-8.txt"
printf 'reaches the sink (DET%s2)\n' "$dash" >"$scratch/id-9.txt"
printf 'extensions (G%s, approved)\n' "16" >"$scratch/id-10.txt"
printf 'as %s13a measured\n' "M" >"$scratch/milestone-1.txt"
printf 'invariant (OS%s4) holds\n' "$dash" >"$scratch/milestone-2.txt"
printf 'the %s3 table\n' "MV" >"$scratch/milestone-3.txt"
printf 'asks (SM%s7) for it\n' "$dash" >"$scratch/milestone-4.txt"
printf 'the (MS%s2 shape)\n' "$dash" >"$scratch/milestone-5.txt"
printf 'load 24 on nixos-ci%sbare-002\n' "$dash" >"$scratch/host-1.txt"
printf 'the bare%s003 case\n' "$dash" >"$scratch/host-4.txt"
printf 'measured on %s3) once\n' "m" >"$scratch/host-5.txt"
printf 'the xps%snixos push\n' "$dash" >"$scratch/host-6.txt"
printf 'on Darwin 25.5.0, %s4).\n' "m" >"$scratch/host-2.txt"
printf 'under /Users/%s/work\n' "zahary" >"$scratch/host-3.txt"
printf 'flagged to rq-reform%smgr.\n' "$dash" >"$scratch/agent-1.txt"
printf 'found by rq-memcap%swin, 2026\n' "$dash" >"$scratch/agent-2.txt"
printf '%s\n' \
  'issues/2026-09-29-windows-daemon.md and docs/usage_guide/daemon.md' \
  'nim-cli-spec, the 9-pm run, README.md, socket-baseline.md' \
  'libs/runquota_spec/x and a spec/ dir and RQE without a dash' \
  'nix/infra/docs is a path inside this repository' \
  'an Apple M3 Max, MiB, MAX_M, OSX, the m1-lease token' \
  'rq-memcap-sleeper-1 and rq-daemon-start-x in a temp dir, a m4a file' \
  'a 32-core Linux CI host and a macOS workstation' \
  'XFS-4, OFS-2, a 3D view, a G12x7 grid, GPT-4, D2D, 2 GiB, UTF-8 and SHA-256' \
  'docs/database.md §"Provisioning" and RFC 3986 § 3.1' \
  'charts drawn with D3.js, the JVM G1 collector, PCI D3 sleep, G2 hardware' \
  'Apache-License § 4, POSIX-Shell §2.3, grid cell G7.' \
  'agents/RunQuota-Intro-for-Agents.md and X-RunQuota-Unshipped-Pruned' >"$scratch/clean.txt"
printf '<path d="M200-520q-33,0-56.5" />\n' >"$scratch/icon.svg"

control=$(cd "$scratch" && scan --no-index -- . "${not_prose[@]}") || exit 1
for planted in repository-1 repository-2 repository-3 repository-4 document-1 \
  document-2 document-3 document-4 document-5 plan-1 id-1 id-2 id-3 id-4 \
  id-5 id-6 id-7 id-8 id-9 id-10 milestone-1 milestone-2 milestone-3 milestone-4 milestone-5 host-1 host-2 \
  host-3 host-4 host-5 host-6 agent-1 agent-2; do
  want=${planted%-*}
  if ! grep -q -F "$(printf '%s\t%s.txt:' "$want" "$planted")" <<<"$control"; then
    echo "check_private_references: NEGATIVE CONTROL FAILED: the $want pattern does not find $planted.txt" >&2
    exit 1
  fi
done
if grep -q -F "$(printf '\tclean.txt:')" <<<"$control"; then
  echo "check_private_references: NEGATIVE CONTROL FAILED: a pattern matches the clean sample:" >&2
  grep -F "$(printf '\tclean.txt:')" <<<"$control" >&2
  exit 1
fi
if grep -q -F 'icon.svg:' <<<"$control"; then
  echo "check_private_references: NEGATIVE CONTROL FAILED: vector path data was scanned as prose" >&2
  exit 1
fi
control=$(bad_paths "$(printf '%s\n' \
  'benchmarks/lib/runquota_m13_bench.nim' \
  'scripts/run-m5-benchmark.sh' \
  'issues/2026-12-02-five-tests-fail-on-macos-m4.md' \
  'benchmarks/lib/runquota_lease_bench.nim' \
  'libs/runquota_mmap/src/x.nim')")
if [[ $control != "$(printf 'path\t%s\n' \
  'benchmarks/lib/runquota_m13_bench.nim' \
  'scripts/run-m5-benchmark.sh' \
  'issues/2026-12-02-five-tests-fail-on-macos-m4.md')" ]]; then
  echo "check_private_references: NEGATIVE CONTROL FAILED: the file-name rule reported:" >&2
  printf '%s\n' "${control:-<nothing>}" >&2
  exit 1
fi
control=$(dangling_issue_refs 'issues/2026-01-01-real-thing.md' "$(printf '%s\n' \
  'a:1:issues/2026-01-01-real-thing.md' \
  'b:2:issues/2026-01-01-real-' \
  'c:3:issues/2026-01-02-recorded-elsewhere.md')")
if [[ $control != "$(printf 'issue\tc:3:issues/2026-01-02-recorded-elsewhere.md')" ]]; then
  echo "check_private_references: NEGATIVE CONTROL FAILED: the issue-path rule reported:" >&2
  printf '%s\n' "${control:-<nothing>}" >&2
  exit 1
fi

# --- The tree --------------------------------------------------------------
tracked=$(git ls-files | wc -l)
if ((tracked < TRACKED_FILE_FLOOR)); then
  echo "check_private_references: only $tracked tracked files (floor $TRACKED_FILE_FLOOR); refusing to read a scan this small as clean" >&2
  exit 1
fi

found=$(scan -- . ":(exclude,literal)$self" "${not_prose[@]}" \
  "${vendored[@]}") || exit 1
named=$(bad_paths "$(git ls-files)")
if [[ -n $named ]]; then
  found=$(printf '%s\n%s' "$found" "$named" | grep -v '^$' || true)
fi
status=0
issue_refs=$(git grep --no-color -a -n -o -E -e "$issue_pattern" -- . \
  ":(exclude,literal)$self") || status=$?
if ((status > 1)); then
  echo "check_private_references: git grep failed (exit $status) for issue paths" >&2
  exit 1
fi
dangling=$(dangling_issue_refs "$(git ls-files issues)" "$issue_refs")
if [[ -n $dangling ]]; then
  found=$(printf '%s\n%s' "$found" "$dangling" | grep -v '^$' || true)
fi
if [[ -n $found ]]; then
  count=$(wc -l <<<"$found")
  echo "FAIL: $count reference(s) to private planning documents." >&2
  echo "      This repository is public and they are not: state the reason in" >&2
  echo "      place, in words a reader of this repository can check." >&2
  printf '%s\n' "$found" | sort -t$'\t' -k2 | sed 's/^/  /' >&2
  exit 1
fi
echo "check_private_references: $tracked tracked files, no private references."
