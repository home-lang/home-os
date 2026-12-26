#!/bin/bash
# check-userland.sh — verifies every userland/*.home library and binary
# typechecks with zero errors and reaches freestanding x86-64 codegen.
#
# Usage: scripts/check-userland.sh [--list]
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
# shellcheck source=scripts/lib/home-compiler.sh
source "$SCRIPT_DIR/lib/home-compiler.sh"
LIST=0
while [ $# -gt 0 ]; do
    case "$1" in
        --list) LIST=1; shift ;;
        *) echo "unknown option: $1" >&2; exit 2 ;;
    esac
done

resolve_home_compiler "$REPO_ROOT" || exit $?
resolve_zig "$REPO_ROOT" || exit $?

cd "$REPO_ROOT" || exit 2
tmpdir="$(mktemp -d)"
trap 'rm -rf "$tmpdir"' EXIT

total=0
ok=0
verified=0
failed=""

while IFS= read -r rel; do
    [ -z "$rel" ] && continue
    total=$((total + 1))
    check_rc=0
    check_out="$("$HOME_COMPILER" check --kernel "$rel" 2>&1)" || check_rc=$?
    check_errs="$(printf '%s\n' "$check_out" \
        | sed -E $'s/\x1b\\[[0-9;]*[A-Za-z]//g' \
        | grep -cE '^error:|^[^[:space:]].*:[0-9]+:[0-9]+: error:' || true)"
    ver_out="$("$HOME_COMPILER" verify --kernel "$rel" 2>/dev/null || true)"
    ver_ok=0
    if printf '%s\n' "$ver_out" | grep -q "verdict: VERIFIED"; then
        ver_ok=1
        verified=$((verified + 1))
    fi
    if [ "$check_rc" -eq 0 ] && [ "${check_errs:-0}" -eq 0 ] && [ "$ver_ok" -eq 1 ]; then
        rm -f "$tmpdir/out.s" "$tmpdir/out.o" "$tmpdir/out.log" "$tmpdir/as.log"
    fi
    if [ "$check_rc" -eq 0 ] && [ "${check_errs:-0}" -eq 0 ] && [ "$ver_ok" -eq 1 ] &&
       "$HOME_COMPILER" build "$rel" --kernel -o "$tmpdir/out.s" >"$tmpdir/out.log" 2>&1 &&
       [ -s "$tmpdir/out.s" ] &&
       ! grep -qE '# (ERROR|unsupported)' "$tmpdir/out.s" &&
       "$ZIG" cc -c -x assembler -target x86_64-freestanding "$tmpdir/out.s" -o "$tmpdir/out.o" >"$tmpdir/as.log" 2>&1; then
        ok=$((ok + 1))
        [ "$LIST" = 1 ] && echo "PASS $rel"
    else
        failed="${failed}FAIL $rel"$'\n'
        [ "$LIST" = 1 ] && echo "FAIL $rel"
    fi
done < <(find userland -name '*.home' | sort)

if [ "$total" -eq 0 ]; then
    echo "error: no userland .home files found under $REPO_ROOT/userland" >&2
    exit 2
fi
echo "check-userland: $ok/$total userland .home files typecheck, verify (RFC 0002: $verified/$total), and reach codegen"
if [ "$ok" -lt "$total" ]; then
    printf '%s' "$failed" >&2
    exit 1
fi
exit 0
