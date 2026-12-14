#!/bin/bash
# Exercise a real pinned download, then mutate only the disposable copies.
set -euo pipefail
fetch="$(cd "$(dirname "$0")" && pwd)/fetch-firmware-dtb.sh"
root="$(mktemp -d)"
trap 'rm -rf "$root"' EXIT
target="$root/test boot"
mkdir "$target"
reject() {
    if "$fetch" "$@" >"$root/check.log" 2>&1; then
        echo "Unexpected success: $*" >&2
        exit 1
    fi
}

"$fetch" "$target"
"$fetch" --verify "$target"
reject "$target"
for tree in "$target"/*.dtb; do
    mv "$tree" "$root/original"
    reject --verify "$target"
    ln -s "$root/original" "$tree"
    reject --verify "$target"
    rm "$tree"
    cp "$root/original" "$tree"
    printf X >>"$tree"
    reject --verify "$target"
    mv "$root/original" "$tree"
done
"$fetch" --verify "$target"
echo "PASS pinned Pi 5 device trees, overwrite refusal and offline verification"
