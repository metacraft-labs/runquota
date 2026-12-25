# Which commit a build comes from, recorded beside each program. Source, do
# not execute. The reader is libs/runquota_core/src/runquota_core/source_commit.nim.

# source_commit DIR: the commit of the git checkout whose top level is DIR,
# with `-dirty` when it has uncommitted changes or untracked files that are
# not ignored. Prints nothing when DIR is not itself the top of a checkout: a
# source tree unpacked inside another repository must not claim that
# repository's commit.
source_commit() {
  local dir top commit
  dir="$(cd "$1" && pwd -P)" || return 0
  command -v git >/dev/null 2>&1 || return 0
  top="$(git -C "$dir" rev-parse --show-toplevel 2>/dev/null)" || return 0
  [ "$(cd "$top" 2>/dev/null && pwd -P)" = "$dir" ] || return 0
  commit="$(git -C "$dir" rev-parse --verify HEAD 2>/dev/null)" || return 0
  if [ -n "$(git -C "$dir" --no-optional-locks status --porcelain 2>/dev/null)" ]; then
    commit="${commit}-dirty"
  fi
  printf '%s\n' "$commit"
}

# write_source_commit PROGRAM COMMIT: record COMMIT beside PROGRAM, with the
# digest of PROGRAM as it is NOW: call it after the last step that changes the
# program (strip, patchelf). An empty COMMIT removes an older record.
write_source_commit() {
  local program="$1" commit="$2" digest file="$1.source-commit"
  if [ -z "$commit" ]; then
    rm -f -- "$file"
    return 0
  fi
  if [[ "$commit" =~ ^[0-9a-f]{64}(-dirty)?$ ]]; then
    # A repository in git's SHA-256 format. The record has no form for its
    # ids, and what a program says about itself must not stop its build.
    echo "source_commit: warning: '$commit' is a SHA-256 commit id; $program will say that its commit is not recorded" >&2
    rm -f -- "$file"
    return 0
  fi
  if ! [[ "$commit" =~ ^[0-9a-f]{40}(-dirty)?$ ]]; then
    echo "source_commit: '$commit' is neither a 40-digit commit id nor one followed by -dirty" >&2
    return 1
  fi
  if command -v sha256sum >/dev/null 2>&1; then
    digest="$(sha256sum <"$program")" || return 1
  else
    digest="$(shasum -a 256 <"$program")" || return 1 # macOS
  fi
  printf 'sha256:%s %s\n' "${digest%% *}" "$commit" >"$file"
}
