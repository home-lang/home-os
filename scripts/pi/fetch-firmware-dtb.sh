#!/bin/bash
# Fetch into an existing, privately owned staging directory. Verify all
# inputs before publishing any of them. Never overwrite earlier boot files.
set -euo pipefail

mode=fetch
if [[ ${1:-} == --verify ]]; then mode=verify; shift; fi
if [[ $# != 1 || ! -d $1 || -L $1 ]]; then
    echo "Usage: $0 [--verify] existing-staging-directory" >&2
    exit 2
fi
cd -- "$1"
# Raspberry Pi firmware tag 1.20260915.
firmware_ref=6f0881cba8bea8ec24956a5718714730e9936ec5
firmware_url="https://raw.githubusercontent.com/raspberrypi/firmware/$firmware_ref/boot"
readonly pins='a5165cb562035f479ea9f5a81cedf7b6596ea32a0598608c4dc3b77ada909c60  bcm2712-rpi-5-b.dtb
9d1f50e6b505261ce13fd332ae204b389c58a178c3e8050af2d3235109178f9e  bcm2712-d-rpi-5-b.dtb
4082ebf6aa3203728e6d58449a8162550d06f76b994f590605aaa8638128c6a1  bcm2712d0-rpi-5-b.dtb'

sha256_check() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum -c -
    elif command -v shasum >/dev/null 2>&1; then
        shasum -a 256 -c
    else
        echo "Error: neither sha256sum nor shasum found" >&2
        exit 1
    fi
}

verify() (
    cd -- "$1"
    while read -r digest name; do
        if [[ ! -f $name || -L $name ]]; then
            echo "Missing or indirect device tree: $name" >&2
            exit 1
        fi
        printf '%s  %s\n' "$digest" "$name" | sha256_check
    done <<< "$pins"
)

if [[ $mode == verify ]]; then
    verify .
    exit 0
fi
stage="$(mktemp -d ./.dtb.XXXXXXXX)"
trap 'rm -rf "$stage"' EXIT
while read -r _ name; do
    if [[ -e $name || -L $name ]]; then
        echo "Refusing to replace $name" >&2
        exit 1
    fi
done <<< "$pins"
while read -r _ name; do
    curl --disable --fail --location --proto '=https' --silent --show-error \
        --retry 2 --max-time 60 --output "$stage/$name" "$firmware_url/$name"
done <<< "$pins"
verify "$stage"
while read -r _ name; do
    mv -n "$stage/$name" "./$name"
    test ! -e "$stage/$name"
done <<< "$pins"
verify .
