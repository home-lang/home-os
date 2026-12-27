#!/bin/bash
# mvk-links.sh — the link ratchet (MASTER_PLAN Phase 0 exit gate).
#
# Compiles and assembles all Appendix A files (bounded 2-worker execution) and
# links them together with zig build-exe, enforcing 0 duplicate symbols and the
# undefined-symbol ceiling in scripts/mvk-links-ceiling.txt.
#
# Usage: scripts/mvk-links.sh [--list] [--keep]
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
# shellcheck source=scripts/lib/home-compiler.sh
source "$SCRIPT_DIR/lib/home-compiler.sh"
FLOOR_FILE="$REPO_ROOT/scripts/mvk-links-ceiling.txt"

LIST=0
KEEP=0
for arg in "$@"; do
    case "$arg" in
        --list) LIST=1 ;;
        --keep) KEEP=1 ;;
        -h|--help)
            echo "Usage: scripts/mvk-links.sh [--list] [--keep]"
            exit 0
            ;;
        *)
            echo "error: unknown option: $arg" >&2
            echo "Usage: scripts/mvk-links.sh [--list] [--keep]" >&2
            exit 2
            ;;
    esac
done

resolve_home_compiler "$REPO_ROOT" || exit $?
resolve_zig "$REPO_ROOT" || exit $?

JOBS="${HOMEOS_GATE_JOBS:-2}"
case "$JOBS" in
    1) JOBS=1 ;;
    *) JOBS=2 ;;
esac

workdir="$(mktemp -d)"
worker_pids=()
cleanup() {
    for pid in "${worker_pids[@]:-}"; do
        if [ -n "$pid" ]; then
            pkill -TERM -P "$pid" 2>/dev/null || true
            kill "$pid" 2>/dev/null || true
            pkill -KILL -P "$pid" 2>/dev/null || true
        fi
    done
    [ "$KEEP" = 1 ] || rm -rf "$workdir"
}
trap cleanup EXIT INT TERM

appendix_a_files "$REPO_ROOT" > "$workdir/files.txt" || exit $?
total="$(wc -l < "$workdir/files.txt" | tr -d ' ')"
[ "$total" -gt 0 ] || { echo "error: no Appendix A files found" >&2; exit 2; }

shopt -s nullglob
cd "$REPO_ROOT" || exit 2

compile_shard() {
    local shard_file="$1"
    local res_file="$2"
    : > "$res_file"
    while IFS= read -r rel; do
        [ -z "$rel" ] && continue
        local base
        base="$(printf '%s' "$rel" | sed 's|/|_|g; s|\.home$||')"
        if "$HOME_COMPILER" build "$rel" --kernel -o "$workdir/$base.s" >/dev/null 2>&1 \
           && [ -s "$workdir/$base.s" ] \
           && ! grep -qE '# (ERROR|unsupported)' "$workdir/$base.s" \
           && "$ZIG" cc -c -x assembler -target x86_64-freestanding \
                "$workdir/$base.s" -o "$workdir/$base.o" >/dev/null 2>&1; then
            printf 'OK %s\n' "$rel" >> "$res_file"
        else
            echo "error: failed to compile/assemble Appendix A file: $rel" >&2
            printf 'FAIL %s\n' "$rel" >> "$res_file"
        fi
    done < "$shard_file"
}

if [ "$JOBS" -eq 1 ] || [ "$total" -lt 4 ]; then
    compile_shard "$workdir/files.txt" "$workdir/res.all"
else
    awk 'NR % 2 == 1' "$workdir/files.txt" > "$workdir/shard.0"
    awk 'NR % 2 == 0' "$workdir/files.txt" > "$workdir/shard.1"
    compile_shard "$workdir/shard.0" "$workdir/res.0" &
    worker_pids+=("$!")
    compile_shard "$workdir/shard.1" "$workdir/res.1" &
    worker_pids+=("$!")
    wait "${worker_pids[0]}"
    wait "${worker_pids[1]}"
    worker_pids=()
    cat "$workdir/res.0" "$workdir/res.1" > "$workdir/res.all"
fi

compiled="$(grep -c '^OK ' "$workdir/res.all" || true)"
compile_failed="$(grep -c '^FAIL ' "$workdir/res.all" || true)"

if [ "$compile_failed" -gt 0 ] || [ "$compiled" -lt "$total" ]; then
    echo "RATCHET BROKEN: only $compiled/$total Appendix A files compiled ($compile_failed failed)." >&2
    exit 1
fi

objs=("$workdir"/*.o)
if [ "${#objs[@]}" -eq 0 ]; then
    echo "error: no object files produced in $workdir" >&2
    exit 1
fi

log="$workdir/link.log"
link_rc=0
"$ZIG" build-exe "$REPO_ROOT/kernel/src/boot.s" "$REPO_ROOT/kernel/src/idt_stubs.s" \
    "$REPO_ROOT/kernel/src/arch/x86_64/s3.s" "${objs[@]}" \
    -target x86_64-freestanding -O ReleaseSafe \
    -T "$REPO_ROOT/kernel/linker.ld" \
    --name mvk-all -femit-bin="$workdir/mvk-all.elf" > "$log" 2>&1 || link_rc=$?

dups="$(grep -oE 'duplicate symbol: [^ ]+' "$log" 2>/dev/null | sort -u | wc -l | tr -d ' ')"
undef="$(grep -oE 'undefined symbol: [^ ]+' "$log" 2>/dev/null | sort -u | wc -l | tr -d ' ')"

if [ "$link_rc" -ne 0 ] && [ "$dups" -eq 0 ] && [ "$undef" -eq 0 ]; then
    echo "error: zig build-exe failed (rc=$link_rc) without symbol diagnostics:" >&2
    cat "$log" >&2
    exit 1
fi

echo "mvk-links: $compiled/$total objects; $dups duplicate symbol(s), $undef undefined symbol(s)"

if [ "$LIST" = 1 ]; then
    grep -oE 'duplicate symbol: [^ ]+' "$log" 2>/dev/null | sort -u
    grep -oE 'undefined symbol: [^ ]+' "$log" 2>/dev/null | sort -u
fi

if [ -f "$workdir/mvk-all.elf" ]; then
    echo "LINKED: the whole Appendix A set produced one image."
fi

ceiling="$(read_floor_file "$FLOOR_FILE")"

rc=0
if [ "$dups" -gt 0 ]; then
    echo "" >&2
    echo "RATCHET BROKEN: $dups duplicate symbol(s); the set must have none." >&2
    grep -oE 'duplicate symbol: [^ ]+' "$log" | sort -u >&2
    rc=1
fi
if [ -n "$ceiling" ] && [ "$undef" -gt "$ceiling" ]; then
    echo "" >&2
    echo "RATCHET BROKEN: $undef undefined symbols, ceiling is $ceiling." >&2
    echo "Something now references a function that was never written." >&2
    rc=1
fi
if [ -n "$ceiling" ] && [ "$undef" -lt "$ceiling" ]; then
    echo "Ratchet advanced: $undef < ceiling $ceiling. Lower $FLOOR_FILE to $undef."
fi
exit $rc
