#!/bin/bash
# mvk-compiles.sh — the codegen ratchet (MASTER_PLAN §5 Phase 0.5, issue #38).
#
# Counts how many Minimum Viable Kernel files in MASTER_PLAN Appendix A reach
# clean codegen + assembly, and enforces scripts/mvk-floor*.txt.
# Uses bounded 2-worker execution (override with HOMEOS_GATE_JOBS=1).
#
# Usage: scripts/mvk-compiles.sh [--list] [--floor N] [--arch ARCH]
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
# shellcheck source=scripts/lib/home-compiler.sh
source "$SCRIPT_DIR/lib/home-compiler.sh"

LIST=0
FLOOR=""
ARCH="x86_64"
while [ $# -gt 0 ]; do
    case "$1" in
        --list)  LIST=1; shift ;;
        --floor)
            [ $# -ge 2 ] || { echo "error: --floor requires a numeric argument" >&2; exit 2; }
            FLOOR="$2"; shift 2 ;;
        --floor=*) FLOOR="${1#*=}"; shift ;;
        --arch)
            [ $# -ge 2 ] || { echo "error: --arch requires an architecture argument" >&2; exit 2; }
            ARCH="$2"; shift 2 ;;
        --arch=*) ARCH="${1#*=}"; shift ;;
        *) echo "unknown option: $1" >&2; exit 2 ;;
    esac
done
if [ -n "$FLOOR" ] && ! [[ "$FLOOR" =~ ^[0-9]+$ ]]; then
    echo "error: --floor must be a non-negative integer (got '$FLOOR')" >&2
    exit 2
fi

case "$ARCH" in
    x86_64|x86-64)
        ARCH="x86_64"
        FLOOR_FILE="$REPO_ROOT/scripts/mvk-floor.txt"
        COMPILER_TARGET_ARGS=""
        ;;
    aarch64|arm64)
        ARCH="aarch64"
        FLOOR_FILE="$REPO_ROOT/scripts/mvk-floor-aarch64.txt"
        COMPILER_TARGET_ARGS="--target=aarch64-freestanding"
        ;;
    *)
        echo "error: --arch $ARCH is not a target this backend lowers for (x86_64, aarch64)" >&2
        exit 2
        ;;
esac

resolve_home_compiler "$REPO_ROOT" || exit $?

if resolve_zig "$REPO_ROOT" >/dev/null 2>&1; then
    ASSEMBLER="$ZIG"
    ASSEMBLER_ARGS="cc -c -x assembler -target ${ARCH}-freestanding"
elif [ "$ARCH" = "x86_64" ] && [ "$(uname -m)" = "x86_64" ] && command -v cc >/dev/null 2>&1; then
    ASSEMBLER="cc"
    ASSEMBLER_ARGS="-c -x assembler"
elif [ "$ARCH" = "x86_64" ] && [ "$(uname -m)" = "x86_64" ] && command -v as >/dev/null 2>&1; then
    ASSEMBLER="as"
    ASSEMBLER_ARGS=""
else
    echo "error: no assembler for $ARCH found (set ZIG to a zig binary)" >&2
    exit 2
fi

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

appendix_a_files "$REPO_ROOT" > "$tmpdir/files.txt" || exit $?
total="$(wc -l < "$tmpdir/files.txt" | tr -d ' ')"
[ "$total" -gt 0 ] || { echo "error: no Appendix A .home files parsed from the plan" >&2; exit 2; }

run_worker() {
    local shard_file="$1"
    local res_file="$2"
    local wid="$3"
    local s_out="$tmpdir/out.$wid.s"
    local o_out="$tmpdir/out.$wid.o"
    local as_log="$tmpdir/as.$wid.log"
    : > "$res_file"
    while IFS= read -r rel; do
        [ -z "$rel" ] && continue
        local abs="$REPO_ROOT/$rel"
        if [ ! -f "$abs" ]; then
            printf 'MISSING %s\n' "$rel" >> "$res_file"
            continue
        fi
        rm -f "$s_out" "$o_out" "$as_log"
        local reason=""
        if ! "$HOME_COMPILER" build "$abs" --kernel $COMPILER_TARGET_ARGS -o "$s_out" >/dev/null 2>&1; then
            reason="compiler exited nonzero"
        elif [ ! -s "$s_out" ]; then
            reason="no output"
        elif grep -qE '# (ERROR|unsupported)' "$s_out"; then
            local n_markers first
            n_markers="$(grep -cE '# (ERROR|unsupported)' "$s_out")"
            first="$(grep -oE '# (ERROR|unsupported).*' "$s_out" | head -1)"
            reason="$n_markers unlowered construct(s), first: ${first}"
        elif ! "$ASSEMBLER" $ASSEMBLER_ARGS "$s_out" -o "$o_out" >"$as_log" 2>&1; then
            reason="assembler rejected it: $(head -1 "$as_log")"
        fi
        if [ -z "$reason" ]; then
            printf 'PASS %s\n' "$rel" >> "$res_file"
        else
            printf 'FAIL %s — %s\n' "$rel" "$reason" >> "$res_file"
        fi
    done < "$shard_file"
}

if [ "$JOBS" -eq 1 ] || [ "$total" -lt 4 ]; then
    run_worker "$tmpdir/files.txt" "$tmpdir/res.all" 0
else
    awk 'NR % 2 == 1' "$tmpdir/files.txt" > "$tmpdir/shard.0"
    awk 'NR % 2 == 0' "$tmpdir/files.txt" > "$tmpdir/shard.1"
    run_worker "$tmpdir/shard.0" "$tmpdir/res.0" 0 &
    worker_pids+=("$!")
    run_worker "$tmpdir/shard.1" "$tmpdir/res.1" 1 &
    worker_pids+=("$!")
    wait "${worker_pids[0]}"
    wait "${worker_pids[1]}"
    worker_pids=()
    sort -k2 "$tmpdir/res.0" "$tmpdir/res.1" > "$tmpdir/res.all"
fi

if [ "$LIST" = 1 ]; then
    cat "$tmpdir/res.all"
fi

ok="$(grep -c '^PASS ' "$tmpdir/res.all" || true)"
echo "mvk-compiles ($ARCH): $ok/$total Appendix A files reach codegen"

if [ -z "$FLOOR" ]; then
    FLOOR="$(read_floor_file "$FLOOR_FILE")"
fi

if [ -n "$FLOOR" ]; then
    if [ "$ok" -lt "$FLOOR" ]; then
        echo "" >&2
        echo "RATCHET BROKEN: $ok files compile, floor is $FLOOR." >&2
        echo "The count may never fall. There are exactly three legitimate" >&2
        echo "reasons to lower $FLOOR_FILE, each requiring the reason in the" >&2
        echo "commit message:" >&2
        echo "  1. a file was deliberately removed from Appendix A" >&2
        echo "  2. this script got stricter, so the old number measured less" >&2
        echo "  3. the compiler pin moved backwards deliberately" >&2
        echo "Anything else is a regression. Fix it." >&2
        [ "$LIST" = 0 ] && grep -v '^PASS ' "$tmpdir/res.all" >&2
        exit 1
    fi
    if [ "$ok" -gt "$FLOOR" ]; then
        echo "Ratchet advanced: $ok > floor $FLOOR. Raise $FLOOR_FILE to $ok."
    fi
fi
exit 0
