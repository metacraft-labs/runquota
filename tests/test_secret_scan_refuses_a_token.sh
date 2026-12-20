#!/usr/bin/env bash
# The commit hooks' secret scan refuses a staged GitHub fine-grained personal
# access token, and passes the same file without it.
#
# The scan is the `detect-secrets` hook of .pre-commit-config.yaml. Its
# detectors come from .secrets.baseline, which also loads
# scripts/detect_secrets_github_pat.py: detect-secrets 1.5.0's own GitHub
# detector knows the classic ghp_/gho_/... tokens but not the fine-grained
# `github_pat_` form, so without that plugin such a token commits cleanly.
#
# Asserted, in a scratch repository holding this checkout's hook
# configuration (the config, the baseline and the plugin, as they are in the
# working tree, so the test grades the change being made):
#   1. a staged file carrying a fake `github_pat_` token is REFUSED by the
#      hook, and the refusal names the plugin's token type, so it is the
#      plugin that caught it and not some other detector;
#   2. the same file without the token PASSES, so (1) is a verdict on the
#      token, not a hook that refuses everything (or fails to install).
#
# The token is assembled here at run time from parts and a random tail, so
# no file in this repository holds a literal token for a scanner to find.
#
# No mocks: the real pre-commit runs the hook's own entry from the real,
# pinned hook repository (fetched once into the user's pre-commit cache).
#
#   bash tests/test_secret_scan_refuses_a_token.sh
set -euo pipefail
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRATCH="$(mktemp -d)"
trap 'rm -rf "$SCRATCH"' EXIT
fail() {
	echo "FAIL: $*" >&2
	exit 1
}

# The pre-commit the hook runs: the dev shell's, else the one on PATH. prek
# reads the same config and is the fallback where pre-commit is absent.
runner="$(command -v pre-commit || command -v prek || true)"
[ -n "$runner" ] || fail "neither pre-commit nor prek is on PATH; run this from the dev shell (nix develop)"

work="$SCRATCH/repo"
mkdir -p "$work/scripts"
for f in .pre-commit-config.yaml .secrets.baseline scripts/detect_secrets_github_pat.py; do
	[ -f "$REPO/$f" ] || fail "$f is missing from this checkout"
	cp "$REPO/$f" "$work/$f"
done
git -C "$work" init -q
git -C "$work" add -A

# A fine-grained token is `github_pat_` and at least 80 characters of
# [0-9A-Za-z_]. The prefix is split so this line is not a token itself.
# No `tr </dev/urandom | head` pipe: under pipefail the SIGPIPE that stops
# `tr` would end the script silently.
tail="$(head -c 4096 /dev/urandom | LC_ALL=C tr -dc 'A-Za-z0-9')"
tail="${tail:0:82}"
[ "${#tail}" -eq 82 ] || fail "could not draw an 82-character random tail"
token="github""_pat_$tail"
# A plain-text line, unquoted and with no keyword such as "password" before
# the value, so no detector other than the plugin has a reason to fire.
printf 'notes\nendpoint https://example.invalid/clone?auth=%s\n' "$token" >"$work/leak.txt"

scan() {
	(cd "$work" && "$runner" run detect-secrets --files leak.txt 2>&1)
}

# --- 1. the token is refused, by the plugin ----------------------------------
git -C "$work" add leak.txt
rc=0
out="$(scan)" || rc=$?
[ "$rc" -ne 0 ] || fail "the secret scan passed a staged github_pat_ token:
$out"
grep -q 'GitHub Fine-Grained Token' <<<"$out" ||
	fail "the secret scan refused the file, but not as a GitHub fine-grained token (exit $rc):
$out"
grep -q -- "$tail" <<<"$out" && fail "the refusal printed the token itself:
$out"
echo "ok 1 - a staged github_pat_ token is refused by the github_pat_ detector"

# --- 2. control: the same file without the token passes ----------------------
printf 'notes\nendpoint https://example.invalid/clone\n' >"$work/leak.txt"
git -C "$work" add leak.txt
rc=0
out="$(scan)" || rc=$?
[ "$rc" -eq 0 ] || fail "the secret scan refused the same file without the token (exit $rc):
$out"
grep -q 'Detect secrets' <<<"$out" || fail "the detect-secrets hook did not run on the control file:
$out"
echo "ok 2 - the same file without the token passes the secret scan"
