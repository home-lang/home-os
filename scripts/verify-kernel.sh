#!/bin/bash
# verify-kernel.sh — RFC 0002 static contract & safety proof ratchet.
#
# Runs `home verify --kernel` over the Appendix A (or full kernel/src) file set
# and enforces scripts/verify-floor.txt (or --floor N).
# Uses bounded 2-worker execution (override with HOMEOS_GATE_JOBS=1).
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
if [ "$ALL" = 1 ]; then
    find kernel/src -name '*.home' | sort > "$tmpdir/files.txt"
    SCOPE_LABEL="kernel/src"
else
    appendix_a_files "$REPO_ROOT" > "$tmpdir/files.txt" || exit $?
    SCOPE_LABEL="Appendix A"
fi
total="$(wc -l < "$tmpdir/files.txt" | tr -d ' ')"
[ "$total" -gt 0 ] || { echo "error: no target files found" >&2; exit 2; }

run_worker() {
    local shard_file="$1"
    local out_file="$2"
    : > "$out_file"
    while IFS= read -r rel; do
        [ -z "$rel" ] && continue
        local out summary
        out="$("$HOME_COMPILER" verify --kernel "$rel" 2>&1 || true)"
        if printf '%s\n' "$out" | grep -q '^verdict: VERIFIED$'; then
            printf 'VERIFIED %s\n' "$rel" >> "$out_file"
        else
            summary="$(printf '%s\n' "$out" | grep -E '^verdict:|^obligations:' | tr '\n' ' ')"
            printf 'OPEN     %s — %s\n' "$rel" "${summary:-check failed}" >> "$out_file"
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

verified="$(grep -c '^VERIFIED ' "$tmpdir/res.all" || true)"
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
