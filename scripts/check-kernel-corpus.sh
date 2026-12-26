#!/bin/bash
# check-kernel-corpus.sh — full-kernel typecheck cleanliness ratchet.
#
# Runs `home check --kernel` across every .home file under kernel/src/ and
# fails if the count of zero-error files drops below scripts/kernel-clean-floor.txt.
#
# Usage: scripts/check-kernel-corpus.sh [--list] [--floor N]
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
FLOOR_FILE="$REPO_ROOT/scripts/kernel-clean-floor.txt"

LIST=0
FLOOR=""
while [ $# -gt 0 ]; do
    case "$1" in
        --list)  LIST=1; shift ;;
        --floor) FLOOR="$2"; shift 2 ;;
        --floor=*) FLOOR="${1#*=}"; shift ;;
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
clean=0

while IFS= read -r rel; do
    [ -z "$rel" ] && continue
    total=$((total + 1))
    if "$HOME_COMPILER" check --kernel "$rel" >/dev/null 2>&1; then
        clean=$((clean + 1))
        [ "$LIST" = 1 ] && echo "CLEAN $rel"
    elif [ "$LIST" = 1 ]; then
        echo "OPEN  $rel"
    fi
done < <(find kernel/src -name '*.home' | sort)

echo "check-kernel-corpus: $clean/$total kernel/src .home files pass typecheck with 0 errors"

if [ -z "$FLOOR" ] && [ -f "$FLOOR_FILE" ]; then
    FLOOR="$(awk '{ sub(/#.*/, ""); gsub(/[^0-9]/, ""); if ($0 != "") { print; exit } }' "$FLOOR_FILE")"
fi

if [ -n "$FLOOR" ]; then
    if [ "$clean" -lt "$FLOOR" ]; then
        echo "RATCHET BROKEN: $clean files clean, floor is $FLOOR." >&2
        exit 1
    fi
    if [ "$clean" -gt "$FLOOR" ]; then
        echo "Ratchet advanced: $clean > floor $FLOOR. Raise $FLOOR_FILE to $clean."
    fi
fi
exit 0
