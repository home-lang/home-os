#!/bin/bash
# check-apps.sh — verifies every apps/**/*.home file passes home check --kernel
# cleanly and enforces the RFC 0002 static verification floor across apps/.
# Uses bounded 2-worker execution (override with HOMEOS_GATE_JOBS=1).
#
# Usage: scripts/check-apps.sh [--list] [--floor N]
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
# shellcheck source=scripts/lib/home-compiler.sh
source "$SCRIPT_DIR/lib/home-compiler.sh"
LIST=0
FLOOR=125

while [ $# -gt 0 ]; do
    case "$1" in
        --list) LIST=1; shift ;;
        --floor)
            [ $# -ge 2 ] || { echo "error: --floor requires a numeric argument" >&2; exit 2; }
            FLOOR="$2"; shift 2 ;;
        --floor=*) FLOOR="${1#*=}"; shift ;;
        *) echo "unknown option: $1" >&2; exit 2 ;;
    esac
done
if ! [[ "$FLOOR" =~ ^[0-9]+$ ]]; then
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
find apps -name '*.home' | sort > "$tmpdir/files.txt"
total="$(wc -l < "$tmpdir/files.txt" | tr -d ' ')"

run_worker() {
    local shard_file="$1"
    local out_file="$2"
    : > "$out_file"
    while IFS= read -r rel; do
        [ -z "$rel" ] && continue
        local check_out ver_out check_rc=0 ver_rc=0
        check_out="$("$HOME_COMPILER" check --kernel "$rel" 2>&1)" || check_rc=$?
        if [ "$check_rc" -eq 0 ] && printf '%s\n' "$check_out" | grep -q "Type checking passed"; then
            ver_out="$("$HOME_COMPILER" verify --kernel "$rel" 2>/dev/null)" || ver_rc=$?
            if [ "$ver_rc" -eq 0 ] && printf '%s\n' "$ver_out" | grep -q "verdict: VERIFIED"; then
                printf 'VERIFIED %s\n' "$rel" >> "$out_file"
            else
                printf 'CHECK_OK %s\n' "$rel" >> "$out_file"
            fi
        else
            printf 'FAIL_CHECK %s\n' "$rel" >> "$out_file"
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
check_only="$(grep -c '^CHECK_OK ' "$tmpdir/res.all" || true)"
checked=$((verified + check_only))

echo "check-apps: $checked/$total apps/**/*.home typecheck clean; $verified/$total RFC 0002 VERIFIED (floor $FLOOR)"

if [ "$checked" -lt "$total" ] || [ "$verified" -lt "$FLOOR" ]; then
    grep -v '^VERIFIED ' "$tmpdir/res.all" >&2 || true
    exit 1
fi
exit 0
