#!/bin/bash
# check-libc.sh — verifies every libs/libc/*.home file and installer/installer.home
# passes home check --kernel cleanly and enforces the RFC 0002 static verification floor.
#
# Usage: scripts/check-libc.sh [--list] [--floor N]
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
LIST=0
FLOOR=12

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

libc_total=0
libc_checked=0
libc_verified=0
failed=""

while IFS= read -r rel; do
    [ -z "$rel" ] && continue
    libc_total=$((libc_total + 1))
    check_out="$("$HOME_COMPILER" check --kernel "$rel" 2>&1 || true)"
    if printf '%s\n' "$check_out" | grep -q "Type checking passed"; then
        libc_checked=$((libc_checked + 1))
        ver_out="$("$HOME_COMPILER" verify --kernel "$rel" 2>/dev/null || true)"
        if printf '%s\n' "$ver_out" | grep -q "verdict: VERIFIED"; then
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
inst_chk="$("$HOME_COMPILER" check --kernel installer/installer.home 2>&1 || true)"
if printf '%s\n' "$inst_chk" | grep -q "Type checking passed"; then
    inst_ver="$("$HOME_COMPILER" verify --kernel installer/installer.home 2>/dev/null || true)"
    if printf '%s\n' "$inst_ver" | grep -q "verdict: VERIFIED"; then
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
