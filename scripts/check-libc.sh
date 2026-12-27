#!/bin/bash
# check-libc.sh — verifies every libs/libc/*.home file and installer/installer.home
# passes home check --kernel cleanly and enforces the RFC 0002 static verification floor.
#
# Usage: scripts/check-libc.sh [--list] [--floor N]
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
# shellcheck source=scripts/lib/home-compiler.sh
source "$SCRIPT_DIR/lib/home-compiler.sh"
LIST=0
FLOOR=12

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

cd "$REPO_ROOT" || exit 2

libc_total=0
libc_checked=0
libc_verified=0
failed=""

while IFS= read -r rel; do
    [ -z "$rel" ] && continue
    libc_total=$((libc_total + 1))
    check_rc=0
    check_out="$("$HOME_COMPILER" check --kernel "$rel" 2>&1)" || check_rc=$?
    if [ "$check_rc" -eq 0 ] && printf '%s\n' "$check_out" | grep -q "Type checking passed"; then
        libc_checked=$((libc_checked + 1))
        ver_rc=0
        ver_out="$("$HOME_COMPILER" verify --kernel "$rel" 2>/dev/null)" || ver_rc=$?
        if [ "$ver_rc" -eq 0 ] && printf '%s\n' "$ver_out" | grep -q "verdict: VERIFIED"; then
            libc_verified=$((libc_verified + 1))
            [ "$LIST" = 1 ] && echo "VERIFIED $rel"
        else
            [ "$LIST" = 1 ] && echo "CHECK_OK $rel"
        fi
    else
        failed="${failed}FAIL_CHECK $rel"$'\n'
        [ "$LIST" = 1 ] && echo "FAIL_CHECK $rel"
    fi
done < <(find libs/libc -maxdepth 1 -name '*.home' | sort)

installer_ok=0
inst_chk_rc=0
inst_chk="$("$HOME_COMPILER" check --kernel installer/installer.home 2>&1)" || inst_chk_rc=$?
if [ "$inst_chk_rc" -eq 0 ] && printf '%s\n' "$inst_chk" | grep -q "Type checking passed"; then
    inst_ver_rc=0
    inst_ver="$("$HOME_COMPILER" verify --kernel installer/installer.home 2>/dev/null)" || inst_ver_rc=$?
    if [ "$inst_ver_rc" -eq 0 ] && printf '%s\n' "$inst_ver" | grep -q "verdict: VERIFIED"; then
        installer_ok=1
        [ "$LIST" = 1 ] && echo "VERIFIED installer/installer.home"
    else
        failed="${failed}FAIL_VERIFY installer/installer.home"$'\n'
    fi
else
    failed="${failed}FAIL_CHECK installer/installer.home"$'\n'
fi

echo "check-libc: $libc_checked/$libc_total libs/libc/*.home typecheck clean; $libc_verified/$libc_total RFC 0002 VERIFIED (floor $FLOOR); installer: $installer_ok/1 VERIFIED"

if [ "$libc_checked" -lt "$libc_total" ] || [ "$libc_verified" -lt "$FLOOR" ] || [ "$installer_ok" -lt 1 ]; then
    printf '%s' "$failed" >&2
    exit 1
fi
exit 0
