#!/usr/bin/env bash
# The flake's pure `pre-commit-check` passes on a tree whose `just lint`
# passes, and fails on one whose `just lint` fails.
#
# git-hooks.nix's `run` symlinks the pre-commit config it generates to its
# `configPath` in its copy of the tree before it runs the hook (`just lint`).
# At the default path that replaced the committed `.pre-commit-config.yaml`,
# and scripts/check_repo_requirements.sh, the first step of `just lint`,
# requires the committed file. So the check refused the configuration it had
# put there itself and could never pass ("FAIL: .pre-commit-config.yaml must be
# the committed file, not a symlink"). No workflow built the check, so nothing
# noticed. flake.nix now gives the check its own `configPath`.
#
# Asserted, from scratch copies of this checkout's working tree:
#   1. `checks.<system>.pre-commit-check` builds (its `just lint` passed).
#   2. Negative control: with a `prek.toml` added, a file `just lint`
#      forbids, the same check FAILS and says why. A check that passed (1)
#      without running the lint would pass this too.
#
# No mocks: the real flake, its locked inputs, git-hooks.nix's real `run`, the
# real pre-commit and the real `just lint`, in the Nix build sandbox. Each
# build takes about a minute.
#
#   bash tests/test_flake_lint_check_passes.sh
set -euo pipefail
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRATCH="$(mktemp -d)"
trap 'chmod -R u+w "$SCRATCH" 2>/dev/null; rm -rf "$SCRATCH"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

SYSTEM="$(nix eval --impure --raw --expr builtins.currentSystem)"

# THE TREE UNDER TEST is this checkout's working tree (tracked files plus
# untracked files that are not ignored), not its HEAD, so the test grades the
# change being made. A flake in a git repository sees only tracked files, so it
# becomes the first commit of a scratch repository.
TREE="$SCRATCH/tree"
mkdir -p "$TREE"
(cd "$REPO" && git ls-files -z --cached --others --exclude-standard |
  while IFS= read -r -d '' f; do [ -e "$f" ] || [ -L "$f" ] && printf '%s\0' "$f"; done |
  tar --null -T - -cf -) | tar -C "$TREE" -xf -
git -C "$TREE" init -q
git -C "$TREE" add -A
git -C "$TREE" -c user.name=t -c user.email=t@t commit -q --no-verify -m snapshot

build_check() {
  nix build --no-link --no-write-lock-file -L \
    "$TREE#checks.$SYSTEM.pre-commit-check" >"$SCRATCH/build.log" 2>&1
}

# 1. The check passes on this tree.
if ! build_check; then
  tail -n 40 "$SCRATCH/build.log" >&2
  fail "checks.$SYSTEM.pre-commit-check failed on this tree"
fi
grep -Eq '^pre-commit-run> just lint\.+Passed$' "$SCRATCH/build.log" ||
  { tail -n 40 "$SCRATCH/build.log" >&2; fail "the check built, but its log shows no passing 'just lint' hook"; }
echo "ok: checks.$SYSTEM.pre-commit-check passes, its 'just lint' hook Passed"

# 2. Negative control: the same check grades the tree. `prek.toml` is refused
# by check_repo_requirements.sh (prek would read it instead of the committed
# config).
printf '# negative control\n' >"$TREE/prek.toml"
git -C "$TREE" add prek.toml
git -C "$TREE" -c user.name=t -c user.email=t@t commit -q --no-verify -m "negative control"
if build_check; then
  fail "the check passed on a tree carrying prek.toml, which 'just lint' refuses"
fi
grep -Fq 'FAIL: prek.toml must not exist' "$SCRATCH/build.log" ||
  { tail -n 40 "$SCRATCH/build.log" >&2; fail "the check failed on the control, but not for prek.toml"; }
echo "ok: the check fails on a tree 'just lint' refuses, naming the refusal"
