#!/bin/bash
# check-kernel-corpus.sh — full-kernel typecheck cleanliness ratchet.
#
# Runs `home check --kernel` across every .home file under kernel/src/ and
# fails if the count of zero-error files drops below scripts/kernel-clean-floor.txt.
# Uses bounded 2-worker execution (override with HOMEOS_GATE_JOBS=1) for ~2x speedup.
#
# Usage: scripts/check-kernel-corpus.sh [--list] [--floor N]
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
# shellcheck source=scripts/lib/home-compiler.sh
source "$SCRIPT_DIR/lib/home-compiler.sh"
FLOOR_FILE="$REPO_ROOT/scripts/kernel-clean-floor.txt"

LIST=0
FLOOR=""
while [ $# -gt 0 ]; do
    case "$1" in
        --list)  LIST=1; shift ;;
        --floor)
            [ $# -ge 2 ] || { echo "error: --floor requires a numeric argument" >&2; exit 2; }
            FLOOR="$2"; shift 2 ;;
        --floor=*) FLOOR="${1#*=}"; shift ;;
        *) echo "unknown option: $1" >&2; exit 2 ;;
    esac
done
if [ -n "$FLOOR" ] && ! [[ "$FLOOR" =~ ^[0-9]+$ ]]; then
    echo "error: --floor must be a non-negative integer (got '$FLOOR')" >&2
    exit 2
fi

resolve_home_compiler "$REPO_ROOT" || exit $?

JOBS="${HOMEOS_GATE_JOBS:-2}"
case "$JOBS" in
    1) JOBS=1 ;;
    *) JOBS=2 ;;
esac

tmpdir="$(mktemp -d)"
worker_pids=()
cleanup() {
    for pid in "${worker_pids[@]:-}"; do
        if [ -n "$pid" ]; then
            pkill -TERM -P "$pid" 2>/dev/null || true
            kill "$pid" 2>/dev/null || true
            pkill -KILL -P "$pid" 2>/dev/null || true
        fi
    done
    rm -rf "$tmpdir"
}
trap cleanup EXIT INT TERM

cd "$REPO_ROOT" || exit 2
find kernel/src -name '*.home' | sort > "$tmpdir/files.txt"
total="$(wc -l < "$tmpdir/files.txt" | tr -d ' ')"

run_worker() {
    local shard_file="$1"
    local out_file="$2"
    : > "$out_file"
    while IFS= read -r rel; do
        [ -z "$rel" ] && continue
        local out rc=0 stripped
        out="$("$HOME_COMPILER" check --kernel "$rel" 2>&1)" || rc=$?
        stripped="$(printf '%s\n' "$out" | sed -E $'s/\x1b\\[[0-9;]*[mK]//g')"
        if [ "$rc" -eq 0 ] && ! printf '%s\n' "$stripped" | grep -qE '(^|[[:space:]])error:'; then
            printf 'CLEAN %s\n' "$rel" >> "$out_file"
        else
            printf 'OPEN  %s\n' "$rel" >> "$out_file"
        fi
    done < "$shard_file"
}

if [ "$JOBS" -eq 1 ] || [ "$total" -lt 4 ]; then
    run_worker "$tmpdir/files.txt" "$tmpdir/res.all"
else
    awk 'NR % 2 == 1' "$tmpdir/files.txt" > "$tmpdir/shard.0"
    awk 'NR % 2 == 0' "$tmpdir/files.txt" > "$tmpdir/shard.1"
    run_worker "$tmpdir/shard.0" "$tmpdir/res.0" &
    worker_pids+=("$!")
    run_worker "$tmpdir/shard.1" "$tmpdir/res.1" &
    worker_pids+=("$!")
    wait "${worker_pids[0]}"
    wait "${worker_pids[1]}"
    worker_pids=()
    sort -k2 "$tmpdir/res.0" "$tmpdir/res.1" > "$tmpdir/res.all"
fi

if [ "$LIST" = 1 ]; then
    cat "$tmpdir/res.all"
fi

clean="$(grep -c '^CLEAN ' "$tmpdir/res.all" || true)"
echo "check-kernel-corpus: $clean/$total kernel/src .home files pass typecheck with 0 errors"

if [ -z "$FLOOR" ]; then
    FLOOR="$(read_floor_file "$FLOOR_FILE")"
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
