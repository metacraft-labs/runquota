#!/usr/bin/env bash
#
# `scripts/check_private_references.sh` with and without its file of private
# names. The real names are not in this repository, so every name here is
# invented. The check runs from a scratch repository, because it always scans
# the repository that it lies in.
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
# A commit hook sets GIT_DIR and GIT_INDEX_FILE for the repository that is
# being committed to; git in the scratch repository must not see them, nor
# the names file of the caller.
hook_variables=$(git rev-parse --local-env-vars)
# shellcheck disable=SC2086  # one name per word
unset $hook_variables
# Nor may the caller's git settings change what git adds or how it prints.
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
unset RUNQUOTA_PRIVATE_NAMES_FILE RUNQUOTA_PRIVATE_NAMES_REQUIRED

mkdir -p "$work/repo/scripts" "$work/repo/files"
cp "$root/scripts/check_private_references.sh" "$work/repo/scripts/"
cd "$work/repo"
git init -q .
# The check refuses a tree too small to be the real one.
for i in $(seq 1 420); do echo "plain text $i" >"files/f$i.txt"; done
git add -A

good=$work/names
cat >"$good" <<'NAMES'
# invented names
host|-i|walrus-[0-9]+
host||(^|[^[:alnum:]])Q7([^[:alnum:]]|$)
agent|-i|juggler-lane
path||walrus-[0-9]+
sample|host|the Walrus-12 run
sample|host|on Q7, once
sample|agent|found by juggler-lane
sample|path|notes/walrus-12.md
clean|a walrus and a juggler
NAMES

failures=0
# expect <case> <status> <text in the output> [VAR=value ...]
expect() {
  local label=$1 want=$2 text=$3 output status=0
  shift 3
  output=$(env "$@" bash scripts/check_private_references.sh 2>&1) || status=$?
  if [[ $status == "$want" && $output == *"$text"* ]]; then
    echo "ok   $label"
  else
    echo "FAIL $label: status $status, wanted $want and \"$text\"; output:"
    printf '%s\n' "$output" | sed 's/^/     /'
    failures=$((failures + 1))
  fi
}
file=RUNQUOTA_PRIVATE_NAMES_FILE
demand=RUNQUOTA_PRIVATE_NAMES_REQUIRED=1

expect "a clean tree with the file" 0 "host and agent names included" "$file=$good"
# Both the notice before the scan and the line after it must say so.
expect "no file, no demand: the notice" 0 "names NOT CHECKED: RUNQUOTA_PRIVATE_NAMES_FILE is not set" A=1
expect "no file, no demand: the result" 0 "no private references; host and agent names NOT CHECKED." A=1
expect "a file that is not there, no demand" 0 "NOT CHECKED" "$file=$work/none"
expect "no file, with the demand" 1 "is not set" "$demand"
expect "a file that is not there, with the demand" 1 "missing or unreadable" "$file=$work/none" "$demand"
: >"$work/empty"
expect "an empty file, no demand" 0 "NOT CHECKED" "$file=$work/empty"
expect "an empty file, with the demand" 1 "holds no host pattern" "$file=$work/empty" "$demand"
expect "any other value demands it too" 1 "is not set" RUNQUOTA_PRIVATE_NAMES_REQUIRED=yes
expect "a directory, with the demand" 1 "missing or unreadable" "$file=$work" "$demand"
expect "a relative path, with the demand" 1 "not an absolute path" "$file=../names" "$demand"
for kind in host agent path; do
  grep -v -E "^($kind|sample[|]$kind)[|]" "$good" >"$work/no-$kind"
  expect "no $kind pattern, with the demand" 1 "holds no $kind pattern" "$file=$work/no-$kind" "$demand"
  expect "no $kind pattern, no demand" 0 "no private references; host and agent names NOT CHECKED." "$file=$work/no-$kind"
done
if [[ $(id -u) != 0 ]]; then
  cp "$good" "$work/closed" && chmod 000 "$work/closed"
  expect "an unreadable file, with the demand" 1 "missing or unreadable" "$file=$work/closed" "$demand"
fi

# A pattern that finds nothing, matches everything or is no pattern at all
# must not pass for a check, with or without the demand.
{ cat "$good"; echo 'host||never-planted'; } >"$work/no-sample"
expect "a pattern without a sample" 1 "finds none of its samples" "$file=$work/no-sample"
{ cat "$good"; echo 'host||Zebra'; echo 'sample|host|a zebra'; } >"$work/case"
expect "a sample in another case, without -i" 1 "finds none of its samples" "$file=$work/case"
{ cat "$good"; echo 'path||never-planted'; } >"$work/no-path-sample"
expect "a path pattern without a sample" 1 "finds none of its samples" "$file=$work/no-path-sample"
{ cat "$good"; echo 'agent||tightrope'; echo 'sample|host|walrus-1 on a tightrope'; } >"$work/wrong-kind"
expect "a sample of another kind does not count" 1 "finds none of its samples" "$file=$work/wrong-kind"
grep -v '^host||' "$good" >"$work/lost"
expect "a sample whose pattern was lost" 1 "no pattern finds private host sample" "$file=$work/lost"
{ cat "$good"; echo 'host||workstation'; echo 'sample|host|one workstation'; } >"$work/public-clean"
expect "a pattern that matches the public clean text" 1 "matches a clean text" "$file=$work/public-clean"
{ cat "$good"; echo 'host||*secret-pattern'; echo 'sample|host|a *secret-pattern'; } >"$work/bad-regex"
expect "a pattern that the search refuses" 1 "finds none of its samples" "$file=$work/bad-regex"
# Captured first: under pipefail the check's own status 1 would hide a match.
output=$(env "$file=$work/bad-regex" bash scripts/check_private_references.sh 2>&1) || true
if [[ $output == *secret-pattern* ]]; then
  echo "FAIL an error printed the pattern"
  failures=$((failures + 1))
fi
{ cat "$good"; echo 'agent||juggler'; } >"$work/too-wide"
expect "a pattern that matches a clean text" 1 "matches a clean text" "$file=$work/too-wide"
{ cat "$good"; echo 'hots||typo'; } >"$work/typo"
expect "a line of no known form" 1 "has no known form" "$file=$work/typo"
{ cat "$good"; echo "host|-Otouch $work/ran|Q7"; } >"$work/option"
expect "a flag other than -i" 1 "has no known form" "$file=$work/option"
[[ ! -e $work/ran ]] || { echo "FAIL the flag started a program"; failures=$((failures + 1)); }

echo "measured on WALRUS-3" >files/f7.txt
expect "a host name in a file" 1 "files/f7.txt:1:measured on WALRUS-3" "$file=$good" "$demand"
expect "the same without the file: named as not checked" 0 "NOT CHECKED" A=1
sed 's/$/\r/' "$good" >"$work/crlf"
expect "a file with CRLF line ends" 1 "files/f7.txt:1:measured on WALRUS-3" "$file=$work/crlf"
{ grep -v 'walrus-\[' "$good" | grep -v 'the Walrus'; echo 'path||walrus-[0-9]+'; echo 'sample|host|the Walrus-12 run'; printf 'host|-i|walrus-[0-9]+'; } >"$work/no-newline"
expect "a last line without a newline" 1 "files/f7.txt:1:measured on WALRUS-3" "$file=$work/no-newline"
echo "asked juggler-lane" >files/f7.txt
expect "an agent name in a file" 1 "files/f7.txt:1:asked juggler-lane" "$file=$good"
echo "plain text" >files/f7.txt
echo "plain text" >files/walrus-3.txt
git add -A
expect "a host name in a file name" 1 "files/walrus-3.txt" "$file=$good"

git rm -q --cached files/walrus-3.txt
rm files/walrus-3.txt
echo "# seen on walrus-3" >>scripts/check_private_references.sh
expect "a host name in the check itself" 1 "check_private_references.sh:" "$file=$good"

git checkout-index -f scripts/check_private_references.sh
# A number of the private issue register, spelled from parts so that the check
# does not find it here. It needs no file of names.
echo "loaded by its full path (SEC""-4711)." >files/f7.txt
expect "a private issue number in a file" 1 "files/f7.txt:1:loaded by its full path" A=1
echo "loaded by its full path. A 30-SEC pause, SEC_PER_MIN." >files/f7.txt
expect "the same sentence without the number" 0 "no private references" A=1

if ((failures > 0)); then
  echo "test_private_names: $failures case(s) FAILED"
  exit 1
fi
echo "test_private_names: PASS"
