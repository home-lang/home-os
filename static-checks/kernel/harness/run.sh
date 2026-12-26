#!/usr/bin/env bash
# Build and run the host-side regression harness.
#
# The kernel .home files type-check with the Home compiler but have no
# runnable codegen target today, so the algorithms are mirrored in C
# and executed here to validate the fix logic.

set -euo pipefail
cd "$(dirname "$0")"

ZIG="${ZIG:-$(command -v zig || true)}"
if [ -z "$ZIG" ]; then
  echo "error: zig not found in PATH (set ZIG)" >&2
  exit 2
fi

workdir="$(mktemp -d "${TMPDIR:-/tmp}/homeos-kernel-harness.XXXXXX")"
trap 'rm -rf "$workdir"' EXIT INT TERM

"$ZIG" cc runner.c -o "$workdir/runner" -O2 -Wall -Wextra
"$workdir/runner"
