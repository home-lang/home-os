#!/bin/bash
# check-userland.sh — verifies every userland/*.home library and binary
# typechecks with zero errors and reaches freestanding x86-64 codegen.
#
# Usage: scripts/check-userland.sh [--list]
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
LIST=0
while [ $# -gt 0 ]; do
    case "$1" in
        --list) LIST=1; shift ;;
        *) echo "unknown option: $1" >&2; exit 2 ;;
    esac
done

HOME_COMPILER="${HOME_COMPILER:-}"
if [ -z "$HOME_COMPILER" ]; then
    for root in "${HOME_REPO:-}" "$REPO_ROOT/../home" "$REPO_ROOT/../lang" "$REPO_ROOT/../lang-ecosystem"; do
        [ -z "$root" ] && continue
        if [ -x "$root/zig-out/bin/home" ]; then HOME_COMPILER="$root/zig-out/bin/home"; break; fi
    done
fi
[ -x "$HOME_COMPILER" ] || { echo "error: home compiler not found (set HOME_COMPILER)" >&2; exit 2; }

cd "$REPO_ROOT"
tmpdir="$(mktemp -d)"
trap 'rm -rf "$tmpdir"' EXIT

total=0
ok=0
failed=""

while IFS= read -r rel; do
    [ -z "$rel" ] && continue
    total=$((total + 1))
    if "$HOME_COMPILER" build "$rel" --kernel -o "$tmpdir/out.s" >"$tmpdir/out.log" 2>&1 &&
       [ -s "$tmpdir/out.s" ] &&
       ! grep -qE '# (ERROR|unsupported)' "$tmpdir/out.s"; then
        ok=$((ok + 1))
        [ "$LIST" = 1 ] && echo "PASS $rel"
    else
        failed="${failed}FAIL $rel"$'\n'
        [ "$LIST" = 1 ] && echo "FAIL $rel"
    fi
done < <(find userland -name '*.home' | sort)

echo "check-userland: $ok/$total userland .home files typecheck and reach codegen"
if [ "$ok" -lt "$total" ]; then
    printf '%s' "$failed" >&2
    exit 1
fi
exit 0
