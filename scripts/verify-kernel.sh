#!/bin/bash
# verify-kernel.sh — RFC 0002 static contract & safety proof ratchet.
#
# Runs `home verify --kernel` over the Appendix A kernel file set and counts
# files that achieve `verdict: VERIFIED` (zero open bounds, division, or
# contract obligations).
#
# Usage: scripts/verify-kernel.sh [--all] [--list] [--floor N]
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
# shellcheck source=scripts/lib/home-compiler.sh
source "$SCRIPT_DIR/lib/home-compiler.sh"
FLOOR_FILE="$REPO_ROOT/scripts/verify-floor.txt"

ALL=0
LIST=0
FLOOR=""
while [ $# -gt 0 ]; do
    case "$1" in
        --all)   ALL=1; shift ;;
        --list)  LIST=1; shift ;;
        --floor) FLOOR="$2"; shift 2 ;;
        --floor=*) FLOOR="${1#*=}"; shift ;;
        *) echo "unknown option: $1" >&2; exit 2 ;;
    esac
done

resolve_home_compiler "$REPO_ROOT" || exit $?
cd "$REPO_ROOT"
if [ "$ALL" = 1 ]; then
    files="$(find kernel/src -name '*.home' | sort)"
    SCOPE_LABEL="kernel/src"
else
    files="$(appendix_a_files "$REPO_ROOT")" || exit $?
    SCOPE_LABEL="Appendix A"
fi
[ -n "$files" ] || { echo "error: no target files found" >&2; exit 2; }

total=0
verified=0

while IFS= read -r rel; do
    [ -z "$rel" ] && continue
    total=$((total + 1))
    out="$("$HOME_COMPILER" verify --kernel "$rel" 2>&1 || true)"
    if printf '%s\n' "$out" | grep -q '^verdict: VERIFIED$'; then
        verified=$((verified + 1))
        [ "$LIST" = 1 ] && echo "VERIFIED $rel"
    elif [ "$LIST" = 1 ]; then
        summary="$(printf '%s\n' "$out" | grep -E '^verdict:|^obligations:' | tr '\n' ' ')"
        echo "OPEN     $rel — ${summary:-check failed}"
    fi
done <<< "$files"

echo "verify-kernel: $verified/$total $SCOPE_LABEL files statically VERIFIED (RFC 0002)"

if [ "$ALL" = 0 ] && [ -z "$FLOOR" ]; then
    FLOOR="$(read_floor_file "$FLOOR_FILE")"
fi

if [ -n "$FLOOR" ]; then
    if [ "$verified" -lt "$FLOOR" ]; then
        echo "RATCHET BROKEN: $verified files verified, floor is $FLOOR." >&2
        exit 1
    fi
    if [ "$verified" -gt "$FLOOR" ]; then
        echo "Ratchet advanced: $verified > floor $FLOOR. Raise $FLOOR_FILE to $verified."
    fi
fi
exit 0
