#!/usr/bin/env bash
# Formats runquota's sources (`just format`), or, with --check, reports what
# formatting would change and changes nothing (`just lint`).
#
#   bash scripts/format_sources.sh           rewrite every file that differs
#   bash scripts/format_sources.sh --check   exit 1 naming every such file
#
# Nim sources under apps/, libs/ and tests/ are formatted with nimpretty, and
# flake.nix with nixfmt. The tree is kept formatter-clean, so on a clean tip
# both forms exit 0 and leave no diff.
#
# nimpretty runs ONE FILE AT A TIME, into a scratch file, and the source is
# replaced only from a complete result. nimpretty re-parses what it rendered
# and writes nothing when that does not parse ("nimpretty_bug.nim(L, C)
# Error: ..."; the file named there is never written to disk). Fed every
# file through one `xargs`, the first such file stopped the run with exit
# 123 after an unpredictable number of others had been rewritten, and named
# no file. Here every file nimpretty cannot round-trip is named, the rest are
# still formatted, and the run fails. The cure for such a file is a source
# change. The constructs nimpretty 0.2 (Nim 2.2.4 and 2.2.10) was measured
# to break, and the form each was rewritten into:
#
#   - a comment inside a `for x in [ ... ]:` literal: hoist the literal
#     into a `let`, where the comment is safe, or move the comment above;
#   - a line ending in `.` before a call: bind the call to a `let` first;
#   - a template body indented twice under its header: indent it once;
#   - (cosmetic, and it parses) an exported name of 32 or more characters,
#     `Name* = v`, is spaced to `Name * = v`: give it a type, `Name*: T = v`.
#
# Two more are WORSE, because nimpretty's output still parses and only means
# something else, so nothing above catches them. nimpretty checks only that
# its output parses, never that it is the same program:
#
#   - a condition whose line runs past 80 columns and ends in `and`: the
#     split glues the operator to the next operand (`andestimate`, which
#     parses as a command call). Break such a condition after every `and`;
#   - an `if` branch whose value sits on its own line inside `( ... )`: the
#     value is dedented out of the branch. Keep it on the `if` line.
#
# So read the diff `just format` makes before committing it, and run the
# tests over it. When this tree was first formatted (2026-12-13), the
# formatted and the original sources were compared by parsed AST, comments
# aside, and every difference was one of the deliberate rewrites above.
#
# A missing formatter is never skipped in silence: the dev shell (flake or
# repro) provides both, so their absence means this is not the dev shell,
# except for nixfmt on Windows, a known platform gap reported as one.
set -euo pipefail
repo_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root"

mode="rewrite"
case "${1-}" in
"") ;;
--check) mode="check" ;;
*)
  echo "usage: $0 [--check]" >&2
  exit 2
  ;;
esac

is_windows() {
  case "$(uname -s)" in
  MINGW* | MSYS* | CYGWIN*) return 0 ;;
  *) return 1 ;;
  esac
}

if ! command -v nimpretty >/dev/null 2>&1; then
  echo "format: nimpretty is not on PATH; run this from the dev shell" >&2
  echo "  (nix develop, or repro shell). It ships with nim." >&2
  exit 1
fi

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

# The list is written to a file first, so that a failing `find` stops the
# run (set -e, pipefail) instead of leaving an empty list that would read as
# "every source is formatted".
#
# tests/fixtures/static-helper-ref-scanner/ is not formatted: its files are
# inputs to the static-helper `ref` scanner's tests, and their spelling is
# what those tests exercise. nimpretty rewrites `r_e_f` and `rEf` to `ref`,
# which leaves the scanner's style-insensitive cases passing without
# testing anything.
find apps libs tests -path tests/fixtures/static-helper-ref-scanner -prune \
  -o -type f -name '*.nim' -print0 | LC_ALL=C sort -z >"$work/sources"
if [ ! -s "$work/sources" ]; then
  echo "format: no *.nim found under apps, libs and tests" >&2
  exit 1
fi

out="$work/formatted.nim"
# nimpretty is a native program: on Windows (Git Bash, MSYS2) hand it the
# scratch path in Windows form rather than rely on MSYS's argument
# conversion to recognise a path behind `--out:`.
out_arg="$out"
if is_windows && command -v cygpath >/dev/null 2>&1; then
  out_arg="$(cygpath -m "$out")"
fi

differs=()
broken=()
while IFS= read -r -d '' src; do
  # nimpretty skips the write when the output file already holds the
  # result (nim-lang/Nim#9499), so a stale scratch file must not survive
  # from the previous source.
  rm -f "$out"
  if ! log="$(nimpretty --out:"$out_arg" "$src" 2>&1)" || [ ! -f "$out" ]; then
    broken+=("$src: ${log:-nimpretty wrote no output}")
    continue
  fi
  if ! cmp -s "$src" "$out"; then
    differs+=("$src")
    if [ "$mode" = rewrite ]; then
      # Copy the bytes over the source rather than moving the scratch file,
      # so the source keeps its own mode and any hard links.
      cat "$out" >"$src"
    fi
  fi
done <"$work/sources"

nix_status=ok
nixfmt_cmd=""
if command -v nixfmt >/dev/null 2>&1; then
  nixfmt_cmd=nixfmt
elif command -v nixfmt-rfc-style >/dev/null 2>&1; then
  nixfmt_cmd=nixfmt-rfc-style
fi
if [ -n "$nixfmt_cmd" ]; then
  if [ "$mode" = check ]; then
    if ! "$nixfmt_cmd" --check flake.nix; then
      differs+=("flake.nix")
    fi
  else
    before="$(cksum <flake.nix)"
    "$nixfmt_cmd" flake.nix || nix_status=failed
    [ "$before" = "$(cksum <flake.nix)" ] || differs+=("flake.nix")
  fi
elif is_windows; then
  echo "format: flake.nix NOT formatted: nixfmt has no Windows build." >&2
  echo "  Upstream publishes only a Linux x86_64 binary, and its executable" >&2
  echo "  depends on the Haskell 'unix' package, which does not build on" >&2
  echo "  Windows (reprobuild-packages: packages/interfaces/nixfmt)." >&2
  echo "  Format flake.nix from a Linux or macOS dev shell." >&2
else
  echo "format: nixfmt is not on PATH; run this from the dev shell" >&2
  echo "  (nix develop, or repro shell)." >&2
  exit 1
fi

rc=0
if [ "${#broken[@]}" -gt 0 ]; then
  echo "format: nimpretty cannot round-trip ${#broken[@]} file(s); each is left as it was:" >&2
  printf '  %s\n' "${broken[@]}" >&2
  echo "  Change the source so nimpretty's output parses (see the header of" >&2
  echo "  scripts/format_sources.sh for the known constructs)." >&2
  rc=1
fi
if [ "$nix_status" != ok ]; then
  echo "format: nixfmt failed on flake.nix" >&2
  rc=1
fi
if [ "${#differs[@]}" -gt 0 ]; then
  if [ "$mode" = check ]; then
    echo "format: ${#differs[@]} file(s) are not formatted; run 'just format':" >&2
    printf '  %s\n' "${differs[@]}" >&2
    rc=1
  else
    echo "format: reformatted ${#differs[@]} file(s)."
  fi
elif [ "$rc" = 0 ]; then
  echo "format: every source is formatted."
fi
exit "$rc"
