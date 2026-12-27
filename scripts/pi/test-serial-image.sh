#!/bin/bash
# Independent extraction from the whole raw image. No drive is opened.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
build="$here/../build.sh"
root="$(mktemp -d)"
trap 'rm -rf "$root"' EXIT
export PROJECT_BUILD_DIR="$root/first build" SOURCE_DATE_EPOCH=946684800
target="$PROJECT_BUILD_DIR/rpi5"
packer="$here/serial_image.py"
reject() {
    if "$@" >"$root/failed.log" 2>&1; then
        echo "Unexpected success: $*" >&2
        exit 1
    fi
}

reject "$build" pi-image --target=rpi5
reject "$build" pi-image --target=rpi5 --profile=tv
reject "$build" pi-image --target=rpi5 --profile=serial --size=2G
reject "$build" pi-image --target=rpi5 --profile=serial --boot-size=256M
reject "$build" pi-image --target=rpi5 --target=rpi4 --profile=serial
reject "$build" pi-image --target=rpi5 --profile=serial --profile=tv
[[ ! -e "$target" ]]

SEVENZIP=""
for cand in 7z 7zz; do
    if command -v "$cand" >/dev/null 2>&1; then
        SEVENZIP="$cand"
        break
    fi
done
[ -n "$SEVENZIP" ] || { echo "Error: 7z or 7zz is required to extract FAT32 image readback" >&2; exit 2; }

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

"$build" pi-image --target=rpi5 --profile=serial
disk=home-os-rpi5-serial.img
[[ $(wc -c < "$target/$disk") -eq 537919488 ]]
reject "$build" pi-image --target=rpi5 --profile=serial
reject python3 -B "$packer" "$target"
mkdir -p "$root/readback/rpi5/bin"
"$SEVENZIP" x "-o$root/readback/rpi5/boot" "$target/$disk"
diff -r "$target/boot" "$root/readback/rpi5/boot"
cp "$target/bin/home-kernel.elf" "$root/readback/rpi5/bin/"
PROJECT_BUILD_DIR="$root/readback" python3 -B "$here/test-pl011.py"

export PROJECT_BUILD_DIR="$root/second"
TZ=Pacific/Honolulu "$build" pi-image --profile=serial --target=rpi5
cmp "$target/$disk" "$PROJECT_BUILD_DIR/rpi5/$disk"
sha256_print "$target/$disk"

bad="$root/damaged"
mkdir "$bad"
cp -R "$target/boot" "$target/bin" "$bad/"
ln -s "$root/missing" "$bad/$disk"
reject python3 -B "$packer" "$bad"
[[ -L "$bad/$disk" && ! -e "$root/missing" ]]
unlink "$bad/$disk"
for name in config.txt kernel_2712.img bcm2712-rpi-5-b.dtb; do
    printf x >> "$bad/boot/$name"
    reject python3 -B "$packer" "$bad"
    cp "$target/boot/$name" "$bad/boot/$name"
done
reject env SOURCE_DATE_EPOCH=0 python3 -B "$packer" "$bad"
reject env SOURCE_DATE_EPOCH=invalid python3 -B "$packer" "$bad"
touch "$bad/boot/extra"
reject python3 -B "$packer" "$bad"
unlink "$bad/boot/extra"
unlink "$bad/boot/config.txt"
reject python3 -B "$packer" "$bad"
ln -s "$target/boot/config.txt" "$bad/boot/config.txt"
reject python3 -B "$packer" "$bad"
[[ ! -e "$bad/$disk" ]]
echo "Pi 5 serial disk image checks passed"
