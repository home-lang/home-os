#!/bin/bash
# check-tools.sh — verifies every tools/**/*.home file passes home check --kernel
# cleanly and enforces the RFC 0002 static verification floor.
#
# Usage: scripts/check-tools.sh [--list] [--floor N]
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
LIST=0
FLOOR=8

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

cd "$REPO_ROOT"

total=0
checked=0
verified=0
failed=""

while IFS= read -r rel; do
    [ -z "$rel" ] && continue
    total=$((total + 1))
    check_out="$("$HOME_COMPILER" check --kernel "$rel" 2>&1 || true)"
    if printf '%s\n' "$check_out" | grep -q "Type checking passed"; then
        checked=$((checked + 1))
        ver_out="$("$HOME_COMPILER" verify --kernel "$rel" 2>/dev/null || true)"
        if printf '%s\n' "$ver_out" | grep -q "verdict: VERIFIED"; then
            verified=$((verified + 1))
            [ "$LIST" = 1 ] && echo "VERIFIED $rel"
        else
            failed="${failed}FAIL_VERIFY $rel"$'\n'
            [ "$LIST" = 1 ] && echo "CHECK_OK $rel"
        fi
    else
        failed="${failed}FAIL_CHECK $rel"$'\n'
        [ "$LIST" = 1 ] && echo "FAIL_CHECK $rel"
    fi
done < <(find tools -name '*.home' | sort)

echo "check-tools: $checked/$total tools/**/*.home typecheck clean; $verified/$total RFC 0002 VERIFIED (floor $FLOOR)"

if [ "$checked" -lt "$total" ] || [ "$verified" -lt "$FLOOR" ]; then
    printf '%s' "$failed" >&2
    exit 1
fi
exit 0
