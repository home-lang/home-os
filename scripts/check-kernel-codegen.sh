#!/bin/bash
# check-kernel-codegen.sh — full-corpus kernel codegen ratchet across all
# kernel/src/**/*.home files. Counts files that compile with --kernel and emit
# zero `# ERROR` / `# unsupported` codegen markers, and enforces the floor in
# scripts/kernel-codegen-floor.txt.
#
# Usage: scripts/check-kernel-codegen.sh [--list] [--floor N]
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
FLOOR_FILE="$REPO_ROOT/scripts/kernel-codegen-floor.txt"
LIST=0
FLOOR=""

while [ $# -gt 0 ]; do
    case "$1" in
        --list) LIST=1; shift ;;
        --floor) FLOOR="$2"; shift 2 ;;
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

if [ -z "$FLOOR" ] && [ -f "$FLOOR_FILE" ]; then
    FLOOR="$(awk '{ sub(/#.*/, ""); gsub(/[^0-9]/, ""); if ($0 != "") { print; exit } }' "$FLOOR_FILE")"
fi
[ -n "$FLOOR" ] || FLOOR=380

tmpdir="$(mktemp -d)"
trap 'rm -rf "$tmpdir"' EXIT

cd "$REPO_ROOT"

total=0
ok=0
failed=""

while IFS= read -r rel; do
    [ -z "$rel" ] && continue
    total=$((total + 1))
    out="$tmpdir/out.s"
    rm -f "$out"
    if "$HOME_COMPILER" build "$rel" --kernel -o "$out" >/dev/null 2>&1 \
       && [ -s "$out" ] \
       && ! grep -qE '# (ERROR|unsupported)' "$out"; then
        ok=$((ok + 1))
        [ "$LIST" = 1 ] && echo "PASS $rel"
    else
        failed="${failed}FAIL $rel"$'\n'
        [ "$LIST" = 1 ] && echo "FAIL $rel"
    fi
done < <(find kernel/src -name '*.home' | sort)

echo "check-kernel-codegen: $ok/$total kernel/src .home files reach clean x86_64 codegen (floor $FLOOR)"

if [ "$ok" -lt "$FLOOR" ]; then
    echo "RATCHET BROKEN: $ok < floor $FLOOR" >&2
    [ "$LIST" = 0 ] && printf '%s' "$failed" | head -n 30 >&2
    exit 1
fi
if [ "$ok" -gt "$FLOOR" ]; then
    echo "Ratchet advanced: $ok > floor $FLOOR. Raise $FLOOR_FILE to $ok."
fi
exit 0
