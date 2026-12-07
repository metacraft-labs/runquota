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
#               lower-case names.
#   plan        a private milestone plan (`*.milestones.org`).
#   id          a private requirement or milestone id (`RQE-...`, `AREQ<n>`).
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
# ONE EXCLUSION: this script, which has to spell the patterns to search for
# them. Its self-test assembles its samples from parts at run time.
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

# name|flags|pattern. Flags are extra `git grep` options.
patterns=(
  'repository|-i|(^|[^[:alnum:]_])[[:alpha:]][[:alnum:]]*(-[[:alnum:]]+)*-(pm|specs)([^[:alnum:]_-]|$)'
  'repository|-i|metacraft-dev-guidelines|(^|[^[:alnum:]_/.-])infra/(docs|machines)/'
  'document||(^|[^[:alnum:]_-])[A-Z][[:alnum:]]*(-[A-Z0-9][[:alnum:]]*)+\.md([^[:alnum:]_]|$)'
  'document||(^|[^[:alnum:]_/.-])spec/[A-Z]'
  'plan|-i|\.milestones\.org'
  'id||(^|[^[:alnum:]_])(RQE-[A-Z0-9]|AREQ[0-9])'
)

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
printf 'per Campaign.milestones%sorg M3\n' "." >"$scratch/plan-1.txt"
printf 'covers RQE%sM25 and AREQ%s4\n' "$dash" "" >"$scratch/id-1.txt"
printf '%s\n' \
  'issues/2026-09-29-windows-daemon.md and docs/usage_guide/daemon.md' \
  'nim-cli-spec, the 9-pm run, README.md, M1-socket-baseline.md' \
  'libs/runquota_spec/x and a spec/ dir and RQE without a dash' \
  'nix/infra/docs is a path inside this repository' >"$scratch/clean.txt"

control=$(cd "$scratch" && scan --no-index -- .) || exit 1
for planted in repository-1 repository-2 repository-3 repository-4 document-1 document-2 plan-1 id-1; do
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

found=$(scan -- . ":(exclude,literal)$self") || exit 1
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
