#!/usr/bin/env bash
# scripts/lib/source_commit.sh: `source_commit` over real git checkouts, and
# the record `write_source_commit` leaves beside a program.
#
# Falsifying mutations: not comparing the top level (the nested case then
# names the outer repository's commit); leaving out `-dirty`; refusing a
# SHA-256 commit id, or keeping the older record then.
set -euo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=scripts/lib/source_commit.sh
. "$root/scripts/lib/source_commit.sh"
work="$(mktemp -d)"
trap 'rm -r "$work"' EXIT
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE
expect() { # expect CASE WANTED GOT
  [ "$2" = "$3" ] || { echo "FAIL: $1: wanted '$2', got '$3'"; exit 1; }
  echo "PASS: $1"
}
repo="$work/repo"
git init -q "$repo"
expect "no commit yet: nothing" "" "$(source_commit "$repo")"
echo a >"$repo/a"
echo ignored >"$repo/.gitignore"
git -C "$repo" add .
git -C "$repo" -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false commit -q -m a
head="$(git -C "$repo" rev-parse HEAD)"
expect "a clean checkout: its commit" "$head" "$(source_commit "$repo")"
touch "$repo/ignored"
expect "an ignored file changes nothing" "$head" "$(source_commit "$repo")"
git -C "$repo" worktree add -q --detach "$work/linked"
expect "a linked worktree: its commit" "$head" "$(source_commit "$work/linked")"
mkdir "$repo/ignored-dir"
expect "a tree inside another repository: nothing" "" "$(source_commit "$repo/ignored-dir")"
touch "$repo/new"
expect "an untracked file: dirty" "$head-dirty" "$(source_commit "$repo")"
rm "$repo/new"
echo b >"$repo/a"
expect "a changed file: dirty" "$head-dirty" "$(source_commit "$repo")"
mkdir "$work/plain"
expect "no repository: nothing" "" "$(GIT_CEILING_DIRECTORIES="$work" source_commit "$work/plain")"

program="$work/program"
printf 'bytes' >"$program"
write_source_commit "$program" "$head"
expect "a record: the program's digest and the commit" \
  "sha256:277089d91c0bdf4f2e6862ba7e4a07605119431f5d13f726dd352b06f1b206a9 $head" "$(cat "$program.source-commit")"
! write_source_commit "$program" abc123 2>/dev/null || { echo "FAIL: a shortened commit was recorded"; exit 1; }
echo "PASS: a shortened commit is refused"
long="$head${head:0:24}"
for id in "$long" "$long-dirty"; do
  write_source_commit "$program" "$head"
  write_source_commit "$program" "$id" 2>"$work/warning" || { echo "FAIL: a SHA-256 commit id stops the build"; exit 1; }
  [ ! -e "$program.source-commit" ] || { echo "FAIL: a record was left for a SHA-256 commit id"; exit 1; }
  grep -q "warning: '$id'" "$work/warning" || { echo "FAIL: a SHA-256 commit id is skipped without a warning"; exit 1; }
done
echo "PASS: a SHA-256 commit id: a warning and no record"
write_source_commit "$program" "$head"
write_source_commit "$program" ""
[ ! -e "$program.source-commit" ] || { echo "FAIL: an older record was left"; exit 1; }
echo "PASS: no commit known: an older record is removed"
