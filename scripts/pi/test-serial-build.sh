#!/bin/bash
# Real Home, Zig and pinned firmware downloads. Only the independent checks need LLVM.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
build="$here/../build.sh"
root="$(mktemp -d)"
trap 'rm -rf "$root"' EXIT
export PROJECT_BUILD_DIR="$root/first build"
target="$PROJECT_BUILD_DIR/rpi5"

reject() {
    if "$@" >"$root/rejected.log" 2>&1; then
        echo "Unexpected success: $*" >&2
        exit 1
    fi
}

reject "$build" rpi5 --profile=tv
reject "$build" unified arm64 --profile=desktop
reject "$build" unified rpi5 --run
reject env HOME_COMPILER=/usr/bin/false "$build" rpi5
reject env ZIG="$root/missing" "$build" rpi5
mkdir "$root/invalid"
cp "$here/../../rpi5/config.txt" "$root/invalid/"
printf 'kernel=kernel8.img\n' >> "$root/invalid/config.txt"
reject env RPI5_DIR="$root/invalid" "$build" rpi5
grep -q 'configuration does not match' "$root/rejected.log"
[[ -z $(ls -A "$PROJECT_BUILD_DIR") ]]
mkdir "$PROJECT_BUILD_DIR/.rpi5.lock"
reject "$build" rpi5
rmdir "$PROJECT_BUILD_DIR/.rpi5.lock"
ln -s "$root/absent" "$target"
reject "$build" rpi5
[[ -L $target && ! -e $root/absent ]]
unlink "$target"

resolve_tool() {
    local cand
    for cand in "$@"; do
        if command -v "$cand" >/dev/null 2>&1; then
            printf '%s\n' "$cand"
            return 0
        fi
    done
    return 1
}

READELF="$(resolve_tool llvm-readelf /opt/homebrew/opt/llvm/bin/llvm-readelf /usr/local/opt/llvm/bin/llvm-readelf readelf aarch64-linux-gnu-readelf)" \
    || { echo "Error: llvm-readelf or readelf is required" >&2; exit 2; }
OBJDUMP="$(resolve_tool llvm-objdump /opt/homebrew/opt/llvm/bin/llvm-objdump /usr/local/opt/llvm/bin/llvm-objdump aarch64-linux-gnu-objdump objdump)" \
    || { echo "Error: llvm-objdump or aarch64 objdump is required" >&2; exit 2; }
OBJCOPY_BIN="$(resolve_tool llvm-objcopy /opt/homebrew/opt/llvm/bin/llvm-objcopy /usr/local/opt/llvm/bin/llvm-objcopy aarch64-linux-gnu-objcopy objcopy || true)"

objcopy_to_bin() {
    if [ -n "$OBJCOPY_BIN" ]; then
        "$OBJCOPY_BIN" -O binary "$1" "$2"
    elif command -v "${ZIG:-zig}" >/dev/null 2>&1; then
        "${ZIG:-zig}" objcopy -O binary "$1" "$2"
    else
        echo "Error: llvm-objcopy, objcopy, or zig is required" >&2
        exit 2
    fi
}

sha256_print() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$1"
    elif command -v shasum >/dev/null 2>&1; then
        shasum -a 256 "$1"
    else
        echo "Error: sha256sum or shasum is required" >&2
        exit 2
    fi
}

"$build" rpi5 --profile=serial
"$here/fetch-firmware-dtb.sh" --verify "$target/boot"
elf="$target/bin/home-kernel.elf"
"$READELF" -h "$elf" > "$root/header"
grep -Eq 'Machine: +AArch64$' "$root/header"
grep -Eq 'Entry point address: +0x80000$' "$root/header"
objcopy_to_bin "$elf" "$root/raw"
cmp "$root/raw" "$target/boot/kernel_2712.img"
"$OBJDUMP" -d "$elf" > "$root/disassembly"
grep -qi CNTFRQ_EL0 "$root/disassembly"
grep -qi CNTVCT_EL0 "$root/disassembly"
for message in "debug RX enabled" "debug RX unavailable" "counter Hz " "counter advanced" "counter did not advance" "counter frequency below 1000 Hz"; do
    LC_ALL=C grep -aFq "HomeOS rpi5: $message" "$root/raw"
done
cmp "$here/../../rpi5/config.txt" "$target/boot/config.txt"
reject "$build" rpi5
grep -q 'Refusing to replace' "$root/rejected.log"
export PROJECT_BUILD_DIR="$root/second"
"$build" unified arm64 --profile=serial
diff -r "$target/boot" "$PROJECT_BUILD_DIR/rpi5/boot"
sha256_print "$target/boot/kernel_2712.img"
echo "Pi 5 serial build checks passed"
