#!/bin/bash
# Parse-rate checker: runs the Home compiler parser over every kernel .home
# file and reports pass/fail counts plus a list of failures.
# Usage: scripts/parse-rate.sh [--list] [--strict]
#   --strict  exit 1 unless every file parses (used by the parse-rate CI gate)
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
# shellcheck source=scripts/lib/home-compiler.sh
source "$SCRIPT_DIR/lib/home-compiler.sh"
STRICT=0
LIST_ONLY=0
for arg in "$@"; do
    case "$arg" in
        --list) LIST_ONLY=1 ;;
        --strict) STRICT=1 ;;
        *) echo "unknown option: $arg" >&2; exit 2 ;;
    esac
done

resolve_home_compiler "$REPO_ROOT" || exit $?

total=0
fail=0
failed=""
while IFS= read -r f; do
    total=$((total + 1))
    if ! "$HOME_COMPILER" ast "$f" >/dev/null 2>&1; then
        fail=$((fail + 1))
        failed="${failed}${f}"$'\n'
        if [ "$LIST_ONLY" = 1 ]; then
            echo "FAIL $f"
        fi
    fi
done < <(find "$REPO_ROOT/kernel" -name '*.home' | sort)

if [ "$total" -eq 0 ]; then
    echo "error: no kernel .home files found under $REPO_ROOT/kernel" >&2
    exit 2
fi
pass=$((total - fail))
echo "parse-rate: $pass/$total ($(( pass * 100 / total ))%)"
if [ "$STRICT" = 1 ] && [ "$fail" -gt 0 ]; then
    echo "parse-rate gate FAILED: $fail file(s) do not parse" >&2
    printf '%s' "$failed" >&2
    exit 1
fi
exit 0
