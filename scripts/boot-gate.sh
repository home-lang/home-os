#!/bin/bash
# boot-gate.sh — the boot ratchet.
#
# scripts/mvk-links.sh asks whether the Appendix A set links into one image.
# This asks the only question that matters after that: does the image boot,
# and does it still reach as far into init as it did last time?
#
# A kernel can link cleanly and do nothing. This one did, for a long time:
# every inline-asm block with operands compiled to no instructions, so it hung
# polling a serial port it could not read. Nothing in a link check sees that.
#
# The ratchet is a list of milestone strings the boot must print, in order.
# Add to it as the kernel reaches further; never remove one to make CI pass.
#
# Usage: scripts/boot-gate.sh [--verbose] [--keep]
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
PLAN="$REPO_ROOT/docs/MASTER_PLAN.md"
MILESTONES="$REPO_ROOT/scripts/boot-milestones.txt"

# How long a run may take before it is treated as hung. This is a *timeout*,
# not a schedule: the wait loop below exits the moment the last milestone
# appears, so a healthy run never spends it and raising it costs nothing.
#
# It was 45s, then 120s, and the boot grew up against both — the deadline
# fired while the serial shell still had commands queued, and the gate
# reported the *symptom* ("written.txt not present") rather than "the run was
# cut short", which is a much harder thing to read. Guessing a bigger number a
# third time would only postpone the third time this happens, so it is now
# derived from the thing that actually grows: the command feed sends one line
# every two seconds, so the floor is two seconds a line plus slack for the
# boot itself and for the last command to run. And the wait loop below now
# says outright when it hit the deadline, so a short run never again has to be
# diagnosed from its consequences.
BOOT_TIMEOUT="${BOOT_TIMEOUT:-120}"

# The main run is the exception: it feeds boot-commands.txt one line every two
# seconds, so its deadline has to outlast the feed and grows with the file.
# The other phases below — the USB keyboard run, the S3 suspend run — send a
# keystroke or a monitor command and wait for one line, so giving them the
# feed's deadline only made a phase that fails take three times as long to
# say so.
_feed_lines="$(grep -cvE '^[[:space:]]*(#|$)' "$SCRIPT_DIR/boot-commands.txt" 2>/dev/null || true)"
_feed_lines="${_feed_lines:-0}"
FEED_TIMEOUT="${FEED_TIMEOUT:-$(( _feed_lines * 2 + 120 ))}"

VERBOSE=0
KEEP=0
BUILD_ONLY=0
for arg in "$@"; do
    case "$arg" in
        --verbose) VERBOSE=1 ;;
        --keep) KEEP=1 ;;
        # Build the kernel and stop. scripts/crash-gate.sh uses this so both
        # gates test the same image rather than two builds that drifted apart.
        --build-only) BUILD_ONLY=1 ;;
        -h|--help)
            echo "Usage: scripts/boot-gate.sh [--verbose] [--keep] [--build-only]"
            exit 0
            ;;
        *)
            echo "error: unknown option: $arg" >&2
            echo "Usage: scripts/boot-gate.sh [--verbose] [--keep] [--build-only]" >&2
            exit 2
            ;;
    esac
done

HOME_COMPILER="${HOME_COMPILER:-}"
if [ -z "$HOME_COMPILER" ]; then
    for root in "${HOME_REPO:-}" "$REPO_ROOT/../home" "$REPO_ROOT/../lang"; do
        [ -z "$root" ] && continue
        if [ -x "$root/zig-out/bin/home" ]; then HOME_COMPILER="$root/zig-out/bin/home"; break; fi
    done
fi
[ -x "$HOME_COMPILER" ] || { echo "error: home compiler not found (set HOME_COMPILER)" >&2; exit 2; }

ZIG="${ZIG:-}"
if [ -z "$ZIG" ]; then
    if command -v zig >/dev/null 2>&1; then
        ZIG="zig"
    else
        for root in "${HOME_REPO:-}" "$REPO_ROOT/../home" "$REPO_ROOT/../lang"; do
            [ -z "$root" ] && continue
            if [ -x "$root/pantry/.bin/zig" ]; then ZIG="$root/pantry/.bin/zig"; break; fi
        done
    fi
fi
command -v "$ZIG" >/dev/null 2>&1 || { echo "error: no assembler/linker found (set ZIG)" >&2; exit 2; }

QEMU="${QEMU:-}"
if [ -z "$QEMU" ]; then
    if command -v qemu-system-x86_64 >/dev/null 2>&1; then
        QEMU="qemu-system-x86_64"
    elif [ -x "$REPO_ROOT/pantry/.bin/qemu-system-x86_64" ]; then
        QEMU="$REPO_ROOT/pantry/.bin/qemu-system-x86_64"
    fi
fi
if [ "$BUILD_ONLY" != 1 ] && ! command -v "$QEMU" >/dev/null 2>&1; then
    echo "error: qemu-system-x86_64 not found (set QEMU)" >&2
    exit 2
fi

[ -f "$MILESTONES" ] || { echo "error: $MILESTONES not found" >&2; exit 2; }

files="$(awk '
    /^## Appendix A/ { inapp = 1 }
    inapp && /^- `kernel\/.*\.home`/ {
        match($0, /`[^`]+`/)
        print substr($0, RSTART + 1, RLENGTH - 2)
    }
' "$PLAN" | sort -u)"
[ -n "$files" ] || { echo "error: no Appendix A files found in $PLAN" >&2; exit 2; }

workdir="$(mktemp -d)"

# QEMU monitor sockets live in $workdir so concurrent runs never collide on
# TCP ports.
MON_MAIN="$workdir/mon-main.sock"
MON_KBD="$workdir/mon-kbd.sock"
MON_PS2="$workdir/mon-ps2.sock"
MON_S3="$workdir/mon-s3.sock"

mon_send() {
    local sock="$1"
    shift
    python3 - "$sock" "$@" 2>/dev/null <<'MONSEND'
import socket, sys, time
sock_path = sys.argv[1]
cmds = sys.argv[2:]
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.settimeout(3.0)
try:
    s.connect(sock_path)
    for cmd in cmds:
        if cmd.startswith("@sleep:"):
            time.sleep(float(cmd[7:]))
        else:
            s.sendall((cmd + "\n").encode("utf-8"))
finally:
    s.close()
MONSEND
}

mon_query_status() {
    local sock="$1"
    python3 - "$sock" 2>/dev/null <<'MONSTAT'
import socket, sys, time
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.settimeout(2.0)
try:
    s.connect(sys.argv[1])
    s.sendall(b"info status\n")
    buf = b""
    deadline = time.time() + 2.0
    while time.time() < deadline:
        try:
            chunk = s.recv(1024)
        except socket.timeout:
            break
        if not chunk:
            break
        buf += chunk
        if b"VM status" in buf:
            break
    print(buf.decode("utf-8", "replace"))
finally:
    s.close()
MONSTAT
}

reap_pid() {
    local p="${1:-}"
    [ -n "$p" ] || return 0
    if kill -0 "$p" 2>/dev/null; then
        pkill -TERM -P "$p" 2>/dev/null || true
        kill "$p" 2>/dev/null || true
        sleep 0.1
        pkill -KILL -P "$p" 2>/dev/null || true
        kill -9 "$p" 2>/dev/null || true
    fi
    wait "$p" 2>/dev/null || true
}

cleanup() {
    local p
    for p in "${qemu_pid:-}" "${feeder_pid:-}" "${keypress_pid:-}" "${kbd_pid:-}" "${kbd_feeder_pid:-}" "${ps2_pid:-}" "${ps2_feeder_pid:-}" "${s3_pid:-}" "${s3_feeder_pid:-}" "${echo_srv_pid:-}" "${echo_client_pid:-}"; do
        reap_pid "$p"
    done
    [ "$KEEP" = 1 ] || rm -rf "$workdir"
}
trap cleanup EXIT INT TERM

cd "$REPO_ROOT" || exit 2
failed_modules=0
while IFS= read -r rel; do
    [ -z "$rel" ] && continue
    base="$(echo "$rel" | sed 's|/|_|g; s|\.home$||')"
    if ! "$HOME_COMPILER" build "$rel" --kernel -o "$workdir/$base.s" >"$workdir/$base.log" 2>&1 ||
        [ ! -s "$workdir/$base.s" ]; then
        echo "boot-gate: failed to compile $rel" >&2
    elif ! "$ZIG" cc -c -x assembler -target x86_64-freestanding \
        "$workdir/$base.s" -o "$workdir/$base.o" >"$workdir/$base.log" 2>&1 ||
        [ ! -s "$workdir/$base.o" ]; then
        echo "boot-gate: failed to assemble $rel" >&2
    else
        continue
    fi
    head -25 "$workdir/$base.log" >&2
    failed_modules=$((failed_modules + 1))
done <<< "$files"

if [ "$failed_modules" -gt 0 ]; then
    echo "boot-gate: $failed_modules Appendix A module(s) failed, refusing a partial link" >&2
    exit 1
fi

if ! "$ZIG" build-exe "$REPO_ROOT/kernel/src/boot.s" "$REPO_ROOT/kernel/src/idt_stubs.s" \
        "$REPO_ROOT/kernel/src/arch/x86_64/s3.s" "$workdir"/*.o \
        -target x86_64-freestanding -O ReleaseSafe \
        -T "$REPO_ROOT/kernel/linker.ld" \
        --name boot-gate -femit-bin="$workdir/boot-gate.elf" > "$workdir/link.log" 2>&1; then
    echo "boot-gate: link failed" >&2
    tail -20 "$workdir/link.log" >&2
    exit 1
fi
if ! "$ZIG" objcopy -O binary "$workdir/boot-gate.elf" "$workdir/boot-gate.bin" ||
    [ ! -s "$workdir/boot-gate.bin" ]; then
    echo "boot-gate: failed to emit a kernel binary" >&2
    exit 1
fi

# Hand the image to the caller if it asked for one.
#
# Not only under --build-only. A caller that runs this gate and then another
# against the same kernel — scripts/generate_status.py runs den-conform after
# this — would otherwise build it a second time, which is the longest part of
# either gate and invites the two builds to differ. The workdir is removed on
# exit, so a copy is the only way out.
if [ -n "${BUILD_OUT:-}" ]; then
    cp "$workdir/boot-gate.bin" "$BUILD_OUT" || exit 1
fi

if [ "$BUILD_ONLY" = 1 ]; then
    # Without BUILD_OUT there is nowhere for it to go: the workdir is about to
    # be removed. Say so rather than reporting a path that will not exist.
    if [ -z "${BUILD_OUT:-}" ]; then
        echo "boot-gate: built, but BUILD_OUT is unset so nothing was kept" >&2
        exit 2
    fi
    echo "boot-gate: built $BUILD_OUT"
    exit 0
fi

# Build the initramfs the kernel is handed as a boot module. Its contents are
# what `ls` and `cat` are asserted against, so they live in the repo rather
# than being invented here.
# Assemble the userspace programs into the initramfs before packing it. They
# are flat binaries — the kernel's loader reads an image and jumps to offset
# zero — so they are linked against userland/flat.ld rather than the kernel's
# script.
# Userspace programs written in Home. These are the real ones — the assembly
# below is two hand-written proofs that the loaders work, and everything a
# user would actually run is compiled from .home like the rest of the tree.
#
# Each is compiled to freestanding assembly, assembled, and linked as an ELF64
# at the address userland/elf.ld names, which is where the kernel's loader
# maps it. The whole set is linked together so a program can import the libc
# beside it.
# Stage initramfs in $workdir/initramfs so tracked $REPO_ROOT/initramfs is never mutated in-place.
stage_initramfs="$workdir/initramfs"
mkdir -p "$stage_initramfs"
if [ -d "$REPO_ROOT/initramfs" ]; then
    cp -a "$REPO_ROOT/initramfs/." "$stage_initramfs/"
fi

if [ -d "$REPO_ROOT/userland/bin" ]; then
    mkdir -p "$stage_initramfs/bin"

    # The library objects every program links against, compiled once.
    user_lib_objs=()
    for lib in "$REPO_ROOT"/userland/lib/*.home; do
        [ -e "$lib" ] || continue
        libname="$(basename "$lib" .home)"
        "$HOME_COMPILER" build "$lib" --kernel -o "$workdir/ul_$libname.s" >/dev/null 2>&1 || {
            echo "error: could not compile $lib" >&2; exit 2; }
        if grep -qE '# (ERROR|unsupported)' "$workdir/ul_$libname.s"; then
            echo "error: $lib did not fully lower:" >&2
            grep -m3 -E '# (ERROR|unsupported)' "$workdir/ul_$libname.s" >&2
            exit 2
        fi
        "$ZIG" cc -c -x assembler -target x86_64-freestanding \
            "$workdir/ul_$libname.s" -o "$workdir/ul_$libname.o" >/dev/null 2>&1 || {
            echo "error: could not assemble $lib" >&2; exit 2; }
        user_lib_objs+=("$workdir/ul_$libname.o")
    done

    for src in "$REPO_ROOT"/userland/bin/*.home; do
        [ -e "$src" ] || continue
        name="$(basename "$src" .home)"
        "$HOME_COMPILER" build "$src" --kernel -o "$workdir/ub_$name.s" >/dev/null 2>&1 || {
            echo "error: could not compile $src" >&2; exit 2; }
        if grep -qE '# (ERROR|unsupported)' "$workdir/ub_$name.s"; then
            echo "error: $src did not fully lower:" >&2
            grep -m3 -E '# (ERROR|unsupported)' "$workdir/ub_$name.s" >&2
            exit 2
        fi
        "$ZIG" cc -c -x assembler -target x86_64-freestanding \
            "$workdir/ub_$name.s" -o "$workdir/ub_$name.o" >/dev/null 2>&1 || {
            echo "error: could not assemble $src" >&2; exit 2; }
        "$ZIG" build-exe "$workdir/ub_$name.o" "${user_lib_objs[@]}" \
            -target x86_64-freestanding -O ReleaseSmall \
            -T "$REPO_ROOT/userland/elf.ld" \
            --name "$name" -femit-bin="$stage_initramfs/bin/$name" >/dev/null 2>&1 || {
            echo "error: could not link $src" >&2; exit 2; }
    done
fi

if [ -d "$REPO_ROOT/userland" ]; then
    mkdir -p "$stage_initramfs/bin"
    for src in "$REPO_ROOT"/userland/*.s; do
        [ -e "$src" ] || continue
        name="$(basename "$src" .s)"

        # A program ending in _elf keeps its headers and is loaded by
        # kernel/src/loader/elf.home; everything else is flattened and
        # entered at offset zero. The two loaders are both exercised.
        case "$name" in
            *_elf) script="$REPO_ROOT/userland/elf.ld"; flatten=0 ;;
            *)     script="$REPO_ROOT/userland/flat.ld"; flatten=1 ;;
        esac

        "$ZIG" cc -c -x assembler -target x86_64-freestanding "$src" \
            -o "$workdir/$name.o" >/dev/null 2>&1 || {
            echo "error: could not assemble $src" >&2; exit 2; }
        "$ZIG" build-exe "$workdir/$name.o" -target x86_64-freestanding \
            -O ReleaseSmall -T "$script" \
            --name "$name" -femit-bin="$workdir/$name.elf" >/dev/null 2>&1 || {
            echo "error: could not link $src" >&2; exit 2; }

        if [ "$flatten" = 1 ]; then
            "$ZIG" objcopy -O binary "$workdir/$name.elf" "$stage_initramfs/bin/$name"
        else
            cp "$workdir/$name.elf" "$stage_initramfs/bin/$name"
        fi
    done
fi

# Stage the console font. It is generated by tools/make-font.py from glyphs
# authored there, and lives in the image rather than the kernel so a wrong
# pixel is a change to a reviewable file.
if [ -f "$REPO_ROOT/assets/fonts/default.psf" ]; then
    mkdir -p "$stage_initramfs/usr/share/fonts"
    cp "$REPO_ROOT/assets/fonts/default.psf" \
       "$stage_initramfs/usr/share/fonts/default.psf"
fi

initrd=""
if [ -d "$stage_initramfs" ] && command -v cpio >/dev/null 2>&1; then
    ( cd "$stage_initramfs" && find . -print0 | cpio --null -o --format=newc ) \
        > "$workdir/initrd.cpio" 2>/dev/null
    if [ -s "$workdir/initrd.cpio" ]; then
        initrd="$workdir/initrd.cpio"
        echo "boot-gate: initramfs $(wc -c < "$initrd" | tr -d ' ') bytes"
    fi
fi
if [ -z "$initrd" ]; then
    echo "error: could not build the initramfs (need cpio and $REPO_ROOT/initramfs)" >&2
    exit 2
fi

# The kernel drops out of init and idles rather than powering off, so QEMU is
# given a deadline instead of being waited on.
#
# The console is driven rather than only read: the serial line carries the
# scripted commands in, so the shell milestones prove the shell *runs* a
# command, not merely that it printed a banner. Commands are fed one at a
# time — the 16550 receive FIFO is 16 bytes, and a burst of them is dropped
# on the floor.
# A blank disk for the block layer to prove itself against. Written fresh
# each run so a round-trip cannot pass on the previous run's bytes.
# A second, tiny image behind a USB mass-storage device. It exists so the USB
# stack has a device with bulk endpoints to talk to: the hub above it
# enumerates but moves no data, and a usb-kbd would take keystrokes away from
# the PS/2 controller and silence the keyboard milestone — measured, not
# assumed: attaching one drops `keyboard=` to 0 while the PS/2 line is what
# the IRQ milestone counts. The HID driver is therefore exercised against a
# usb-mouse, which QEMU drives from the monitor's `mouse_move` and which
# leaves the keyboard alone.
usbdisk="$workdir/usbdisk.img"
# Known bytes at LBA 0, so a block read can be checked against what was
# written rather than merely against "some bytes came back". Written fresh
# each run for the same reason the ext2 image is.
python3 - "$usbdisk" <<'USBIMG'
import sys
signature = b"HOMEOS-USB-BLOCK0"
block = signature + b"\x00" * (512 - len(signature))
with open(sys.argv[1], "wb") as f:
    f.write(block)
    f.write(b"\x00" * (2 * 1024 * 1024 - 512))
USBIMG

# A blank second drive for homefs. The first stays ext2, so the two
# filesystems are tested against the same machine without sharing a disk.
fsdisk="$workdir/homefs.img"
dd if=/dev/zero of="$fsdisk" bs=1048576 count=16 >/dev/null 2>&1

disk="$workdir/disk.img"
if [ -x "$(command -v python3 2>/dev/null)" ] && [ -f "$REPO_ROOT/tools/mkext2.py" ]; then
    python3 "$REPO_ROOT/tools/mkext2.py" build "$disk" --size-mb 8 \
        --file 'hello.txt=ext2 read path works
' --file 'second.txt=another file
' >/dev/null 2>&1 || {
        echo "error: could not build the ext2 image" >&2; exit 2; }
else
    echo "error: python3 and tools/mkext2.py are needed to build the disk" >&2
    exit 2
fi

# Ports for the net-echo gate: dynamically pick an unused loopback port for
# ECHO_HOST_PORT so concurrent runs on one machine never collide.
ECHO_HOST_PORT="${ECHO_HOST_PORT:-$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); p=s.getsockname()[1]; s.close(); print(p)')}"
ECHO_FWD_PORT="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')"

# An echo server on the host's loopback. The guest reaches it at 10.0.2.2,
# which is what QEMU's user-mode networking maps the host to — so the
# kernel's outbound connection is to a real service, not to QEMU itself.
python3 - "$ECHO_HOST_PORT" > "$workdir/echo-server.log" 2>&1 <<'ECHOSRV' &
import socket, sys
srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
srv.bind(("127.0.0.1", int(sys.argv[1])))
srv.listen(4)
# Long enough to outlast the whole command feed, not a round number that was
# generous once. The guest reaches `netc` near the end of the list, and that
# list has grown from around thirty commands to a hundred-odd — at two seconds
# each the server was timing out and exiting before the kernel ever dialled,
# which the gate then reported as the kernel failing to connect. The server is
# killed at cleanup either way; this bound only exists so a stray process
# cannot outlive a crashed run.
srv.settimeout(1800)
try:
    while True:
        conn, _ = srv.accept()
        conn.settimeout(30)
        try:
            data = conn.recv(4096)
            if data:
                conn.sendall(data)
        finally:
            conn.close()
except Exception:
    pass
ECHOSRV
echo_srv_pid=$!

log="$workdir/serial.log"
SHOT="${BOOT_SCREENSHOT:-$workdir/screen.ppm}"
feed_fifo="$workdir/feed.fifo"
mkfifo "$feed_fifo"
(
    waited=0
    while [ "$waited" -lt "$BOOT_TIMEOUT" ]; do
        if [ -s "$log" ] && grep -qaF '[Kernel] Entering main loop' "$log" 2>/dev/null; then
            break
        fi
        sleep 1
        waited=$(( waited + 1 ))
    done
    sleep 1

    while IFS= read -r cmd; do
        case "$cmd" in ''|\#*) continue ;; esac
        printf '%s\n' "$cmd"
        sleep 2
    done < "$SCRIPT_DIR/boot-commands.txt"
    sleep "$FEED_TIMEOUT"
) > "$feed_fifo" &
feeder_pid=$!

"$QEMU" -kernel "$workdir/boot-gate.bin" -initrd "$initrd" \
    -drive file="$disk",format=raw,if=ide,index=0 \
    -drive file="$fsdisk",format=raw,if=ide,index=1,cache=writethrough \
    -serial stdio \
    -device qemu-xhci,id=xhci \
    -drive file="$usbdisk",format=raw,if=none,id=usbstick,cache=writethrough \
    -device usb-storage,bus=xhci.0,drive=usbstick \
    -device usb-mouse,bus=xhci.0 \
    -netdev "user,id=n0,hostfwd=tcp:127.0.0.1:$ECHO_FWD_PORT-:7002,guestfwd=tcp:10.0.2.2:7001-tcp:127.0.0.1:$ECHO_HOST_PORT" \
    -device e1000,netdev=n0 \
    -monitor "unix:$MON_MAIN,server,nowait" \
    -display none -vga std -no-reboot -m 256M < "$feed_fifo" > "$log" 2>&1 &
qemu_pid=$!

# Press a key on the emulated PS/2 keyboard.
#
# The gate asserts that the keyboard line fires, and with -display none
# nothing else will ever press one. sendkey goes through QEMU's monitor,
# reached over a loopback socket because bash can open one without any extra
# tool being installed.
#
# Shift, not a letter. This used to press `a` and `b`, which was harmless for
# as long as a key press did nothing: the scancode was read and dropped. Now
# that the driver decodes it and the shell reads the buffer, a letter pressed
# here is console input — and this subshell and the command feed both start
# on `Entering main loop`, so those two letters landed inside the first
# command and `uname -a` became something den does not know. A modifier is
# what this phase actually wants: the controller raises IRQ 1 for the make
# and again for the break, so the counter moves, and keyboard_process_scancode
# returns before the buffer for a modifier, so nothing is typed. Whether a
# *character* reaches the shell is the ps2 run's question, further down, and
# it gets a boot of its own precisely so it does not have to share a line
# with the feed.
(
    # Wait for the shell, as the command feed does. Sending keys before the
    # kernel has enabled interrupts delivers them to a masked line, and the
    # counter the gate asserts on stays at zero.
    kwait=0
    while [ "$kwait" -lt "$BOOT_TIMEOUT" ]; do
        if [ -s "$log" ] && grep -qaF '[Kernel] Entering main loop' "$log" 2>/dev/null; then
            break
        fi
        sleep 1
        kwait=$(( kwait + 1 ))
    done
    mon_send "$MON_MAIN" "sendkey shift" "@sleep:1" "sendkey shift"

    # Move the emulated mouse so the HID device has something to report. A
    # HID endpoint NAKs until something changes, so without this the `hid`
    # command below would correctly find nothing and the milestone would be
    # asserting on the harness rather than on the driver. Several moves,
    # because the shell command feed runs on its own clock and only needs one
    # of them to land before it.
    # Capture the framebuffer once the boot log has been rendered onto it.
    # A screenshot is the only way to tell a console that drew the log from
    # one that drew nothing: both leave the serial output identical.
    sleep 8
    mon_send "$MON_MAIN" "screendump $SHOT"

    # Keep the mouse moving until the shell's `hid` command has reported, or
    # the feed has had time to finish.
    #
    # Six moves in the first six seconds used to be enough, because `hid` was
    # near the front of the command list. It is now near the back — the list
    # has grown from around thirty commands to eighty-odd — so by the time the
    # shell polled, the last move was minutes old and the endpoint correctly
    # had nothing to report. Moving until the report appears makes this
    # independent of how long the command list gets.
    moves=0
    while [ "$moves" -lt 200 ]; do
        if grep -qaF '[HID] mouse report:' "$log" 2>/dev/null; then break; fi
        mon_send "$MON_MAIN" "mouse_move 24 16"
        sleep 2
        moves=$(( moves + 1 ))
    done
) &
keypress_pid=$!

# The client half of the server test: once the kernel says it is listening,
# connect in through QEMU's port forward, send the pattern, and read the echo
# back. Run as a watcher rather than on a timer, because the kernel only
# starts listening when the shell reaches the `nets` command.
(
    nwait=0
    # The guest reaches `nets` at the very end of boot-commands.txt, so this
    # has to outlast the whole feed — BOOT_TIMEOUT is what one boot takes, not
    # what the command list takes, and with it this loop gave up while the
    # kernel still had sixty commands to go and then dialled a port nothing
    # was listening on.
    while [ "$nwait" -lt "$FEED_TIMEOUT" ]; do
        if [ -s "$log" ] && grep -qaF '[NET] listening on 7002' "$log" 2>/dev/null; then
            break
        fi
        sleep 1
        nwait=$(( nwait + 1 ))
    done
    python3 - "$ECHO_FWD_PORT" "$FEED_TIMEOUT" > "$workdir/echo-client.log" 2>&1 <<'ECHOCLI'
import socket, sys, time
# The same pattern the kernel builds: 'A' + (i * 7) % 26, 32 bytes.
payload = bytes((65 + (i * 7) % 26) for i in range(32))
# How long to keep trying, handed in rather than guessed. Sixty seconds was
# generous when the command list was thirty commands long; it is now a
# hundred-odd at two seconds each, and the client was giving up long before
# the guest reached the command that listens. The echo server above already
# carries the same lesson in its own comment.
deadline = time.time() + float(sys.argv[2])
while time.time() < deadline:
    try:
        c = socket.create_connection(("127.0.0.1", int(sys.argv[1])), timeout=5)
    except OSError:
        time.sleep(1)
        continue
    try:
        c.settimeout(20)
        c.sendall(payload)
        got = b""
        while len(got) < len(payload):
            chunk = c.recv(len(payload) - len(got))
            if not chunk:
                break
            got += chunk
        if got == payload:
            print("echo-client: %d bytes returned unchanged" % len(got))
        else:
            print("echo-client: mismatch, got %r" % got)
        break
    except OSError as exc:
        print("echo-client: %s" % exc)
        break
    finally:
        c.close()
ECHOCLI
) &
echo_client_pid=$!
# Stop as soon as the final milestone appears, rather than always waiting out
# the deadline. "Final" means the last real entry — taking the file's last
# line would pick up a blank or a comment, and grep for an empty string
# matches immediately, which ends the run before the kernel has done anything.
last_milestone="$(grep -vE '^[[:space:]]*(#|$)' "$MILESTONES" | tail -n 1 | sed 's/^ *//; s/ *$//')"
[ -n "$last_milestone" ] || { echo "error: $MILESTONES has no entries" >&2; exit 2; }

deadline=$(( $(date +%s) + $FEED_TIMEOUT ))
cut_short=1
while kill -0 "$qemu_pid" 2>/dev/null && [ "$(date +%s)" -lt "$deadline" ]; do
    if [ -s "$log" ] && grep -qaF -e "$last_milestone" "$log" 2>/dev/null; then
        cut_short=0
        break
    fi
    sleep 1
done
if [ "$cut_short" = 1 ]; then
    # Say this before any check runs. Every failure that follows is a
    # consequence of the run ending early, and reading them as defects in what
    # they name has cost this gate two separate debugging sessions.
    echo "boot-gate: the run hit its ${FEED_TIMEOUT}s deadline without reaching the last milestone." >&2
    echo "boot-gate: every failure below may be a command that never ran. Raise FEED_TIMEOUT and re-run before believing any of them." >&2
fi
# Give the echo client a brief moment to flush its log if it just completed, then
# reap every main-phase background process cleanly before starting later phases.
if [ -n "${echo_client_pid:-}" ] && kill -0 "$echo_client_pid" 2>/dev/null; then
    sleep 0.2
fi
reap_pid "$qemu_pid"; qemu_pid=""
reap_pid "$feeder_pid"; feeder_pid=""
reap_pid "$keypress_pid"; keypress_pid=""
reap_pid "$echo_client_pid"; echo_client_pid=""
reap_pid "$echo_srv_pid"; echo_srv_pid=""

[ -f "$log" ] || { echo "boot-gate: no serial output at all" >&2; exit 1; }

if [ "$VERBOSE" = 1 ]; then
    echo "--- serial output ---"
    cat "$log"
    echo "---------------------"
fi

total=0
reached=0
missing=""
missing_all=""
last_pos=0
while IFS= read -r line; do
    line="$(echo "$line" | sed 's/^ *//; s/ *$//')"
    case "$line" in ''|\#*) continue ;; esac
    total=$((total + 1))
    # Milestones must appear in order, so search only past the previous one.
    # -a: the log is a serial capture, so it may legitimately contain any
    # byte. Without it grep answers "Binary file ... matches" instead of an
    # offset, and the arithmetic below then evaluates the word "file" as a
    # variable name and aborts the gate under set -u.
    # -e, not a bare argument: a milestone may begin with a dash, and grep
    # reads that as an option rather than a pattern. `- 26 linktarget.txt`
    # made it error out and report nothing found — which is indistinguishable
    # here from the kernel never printing the line, so a whole class of
    # milestone strings was silently unmatchable and looked like a failing
    # kernel instead of a failing gate.
    pos="$(tail -c +"$((last_pos + 1))" "$log" | grep -abF -m1 -e "$line" 2>/dev/null | head -1 | cut -d: -f1)"
    if [ -n "$pos" ]; then
        reached=$((reached + 1))
        last_pos=$((last_pos + pos + ${#line}))
    else
        [ -z "$missing" ] && missing="$line"
        # Every one, not just the first. A run once reported 184/186 without
        # naming either, which left nothing to act on: an intermittent gate
        # that cannot say what it lost is indistinguishable from one hiding a
        # regression.
        missing_all="${missing_all}${line}"$'\n'
    fi
done < "$MILESTONES"

# The framebuffer must actually have been drawn on. A PPM of a single colour
# is what an uninitialised or unmapped framebuffer produces, and it is
# indistinguishable from a working one by serial output alone.
if [ -s "$SHOT" ]; then
    distinct="$(python3 - "$SHOT" 2>/dev/null <<'PPMCHECK'
import sys
data = open(sys.argv[1], "rb").read()
# Parse binary P6 PPM header: magic, width, height, maxval (skipping whitespace & # comments)
i, n, tokens = 0, len(data), []
while len(tokens) < 4 and i < n:
    while i < n and data[i] in b" \t\r\n":
        i += 1
    if i < n and data[i:i+1] == b"#":
        while i < n and data[i:i+1] != b"\n":
            i += 1
        continue
    start = i
    while i < n and data[i] not in b" \t\r\n#":
        i += 1
    if i > start:
        tokens.append(data[start:i])
# Skip the single whitespace byte separating maxval from raster payload
if i < n and data[i] in b" \t\r\n":
    i += 1
body = data[i:] if len(tokens) == 4 and tokens[0] == b"P6" else b""
print(len(set(body)))
PPMCHECK
)"
    if [ "${distinct:-0}" -lt 2 ]; then
        echo "" >&2
        echo "RATCHET BROKEN: the framebuffer screenshot is a single flat colour." >&2
        echo "The console reported drawing but nothing reached the display." >&2
        exit 1
    fi
    echo "boot-gate: framebuffer $(wc -c < "$SHOT" | tr -d ' ') bytes, $distinct distinct byte values"
else
    echo "" >&2
    echo "RATCHET BROKEN: no framebuffer screenshot was captured." >&2
    exit 1
fi

# Check the image with the independent implementation in tools/mkext2.py.
# The kernel grading its own filesystem work is not a check.
if ! python3 "$REPO_ROOT/tools/mkext2.py" check "$disk" \
        --expect 'hello.txt=ext2 read path works
' --expect 'written.txt=kernel wrote this
' > "$workdir/fsck.out" 2>&1; then
    echo "" >&2
    echo "RATCHET BROKEN: the disk image did not survive the run." >&2
    cat "$workdir/fsck.out" >&2
    exit 1
fi
sed 's/^/boot-gate: fsck /' "$workdir/fsck.out"

# And the USB write reached the media, not just the device. The kernel reads
# its own block back, which proves the device accepted it; only the image on
# the host says it was written. Hence cache=writethrough on that drive — with
# QEMU's default host page cache the bytes can sit in memory and the image
# below still show the block the harness laid down.
if ! python3 - "$usbdisk" > "$workdir/usbcheck.out" 2>&1 <<'USBCHECK'
import sys
want = b"HOMEOS-USB-WRITE1"
with open(sys.argv[1], "rb") as f:
    f.seek(512)
    block = f.read(512)
if not block.startswith(want):
    print("usb: LBA 1 does not hold the kernel's write: %r" % block[:24])
    sys.exit(1)
# The pattern past the tag varies per byte, so a block of repeated filler
# that happened to start with the tag does not pass.
for i in range(len(want), 64):
    if block[i] != (i * 5 + 3) & 0xFF:
        print("usb: LBA 1 byte %d is %d, expected %d" % (i, block[i], (i * 5 + 3) & 0xFF))
        sys.exit(1)
print("usb: LBA 1 holds the kernel's write, 64 bytes verified")
USBCHECK
then
    echo "" >&2
    echo "RATCHET BROKEN: the USB write did not reach the disk image." >&2
    cat "$workdir/usbcheck.out" >&2
    exit 1
fi
sed 's/^/boot-gate: /' "$workdir/usbcheck.out"

# A second run, with a USB keyboard in place of the mouse.
#
# The two cannot share a run: attaching a usb-kbd routes keystrokes to it and
# the PS/2 controller sees none, so the `[IRQ] keyboard line live` milestone
# above goes quiet — measured, not assumed. Rather than weaken that
# assertion, the keyboard path gets its own boot. It is short: the kernel is
# already built, only `hid` is fed, and the run ends as soon as the report
# appears.
#
# The boot-protocol keyboard report layout is decoded by the same driver the
# mouse uses, and this is the only test that reaches that branch.
kbdlog="$workdir/serial-kbd.log"
kbd_fifo="$workdir/kbd.fifo"
mkfifo "$kbd_fifo"
(
    kwait=0
    while [ "$kwait" -lt "$BOOT_TIMEOUT" ]; do
        if [ -s "$kbdlog" ] && grep -qaF '[Kernel] Entering main loop' "$kbdlog" 2>/dev/null; then
            break
        fi
        sleep 1
        kwait=$(( kwait + 1 ))
    done
    sleep 1
    tries=0
    while [ "$tries" -lt 12 ]; do
        mon_send "$MON_KBD" "sendkey a" "@sleep:1" "sendkey b"
        printf 'hid\n'
        sleep 2
        if grep -qaF '[HID] keyboard report:' "$kbdlog" 2>/dev/null; then break; fi
        tries=$(( tries + 1 ))
    done
    sleep 3
) > "$kbd_fifo" &
kbd_feeder_pid=$!

"$QEMU" -kernel "$workdir/boot-gate.bin" -initrd "$initrd" \
    -drive file="$disk",format=raw,if=ide,index=0 \
    -serial stdio \
    -device qemu-xhci,id=xhci \
    -device usb-kbd,bus=xhci.0 \
    -monitor "unix:$MON_KBD,server,nowait" \
    -display none -vga std -no-reboot -m 256M < "$kbd_fifo" > "$kbdlog" 2>&1 &
kbd_pid=$!

kbd_deadline=$(( $(date +%s) + BOOT_TIMEOUT ))
while kill -0 "$kbd_pid" 2>/dev/null && [ "$(date +%s)" -lt "$kbd_deadline" ]; do
    if [ -s "$kbdlog" ] && grep -qaF '[HID] keyboard report:' "$kbdlog" 2>/dev/null; then
        break
    fi
    sleep 1
done
reap_pid "$kbd_pid"; kbd_pid=""
reap_pid "$kbd_feeder_pid"; kbd_feeder_pid=""

kbd_report="$(grep -aF '[HID] keyboard report:' "$kbdlog" 2>/dev/null | head -1)"
if [ -z "$kbd_report" ]; then
    echo "" >&2
    echo "RATCHET BROKEN: the USB keyboard reported nothing." >&2
    echo "Last 15 lines of that run's serial output:" >&2
    tail -15 "$kbdlog" >&2
    exit 1
fi
# A report of key 0 is the device saying no key is down, which is what an
# unpressed keyboard reports and what a driver that read the wrong offset
# would also report.
kbd_key="$(printf '%s\n' "$kbd_report" | sed 's/.* key //')"
if [ "${kbd_key:-0}" = "0" ]; then
    echo "" >&2
    echo "RATCHET BROKEN: the USB keyboard reported no key down." >&2
    echo "  $kbd_report" >&2
    exit 1
fi
echo "boot-gate: usb keyboard reported keycode $kbd_key"

# Another run: does pressing a key on the machine's own keyboard reach the
# shell?
#
# Its own boot, and no usb-kbd on the bus, because a usb-kbd takes keystrokes
# away from the PS/2 controller — the same reason the run above needs one of
# its own. And no command feed, because the point is that the *keyboard* is
# the input: keys sent while a script is being fed would interleave with it,
# and a gate that depends on which lands first is asserting on a race.
#
# The keys spell `uname -a`, which den answers with a line nothing else in
# this run prints — and `-a` is the half that matters: bare `uname` prints
# `home-os`, which is also the prompt's first word, so a gate asserting on it
# would pass on a shell that never saw a key. Asserting a scancode arrived
# would only prove the controller works; asserting the shell answered proves
# the whole path — interrupt, decode, buffer, console, command.
ps2log="$workdir/ps2.log"
ps2_fifo="$workdir/ps2.fifo"
mkfifo "$ps2_fifo"
(
    kwait=0
    while [ "$kwait" -lt "$BOOT_TIMEOUT" ]; do
        if [ -s "$ps2log" ] && grep -qaF '[Kernel] Entering main loop' "$ps2log" 2>/dev/null; then
            break
        fi
        sleep 1
        kwait=$(( kwait + 1 ))
    done
    sleep 2
    for k in u n a m e spc minus a ret; do
        mon_send "$MON_PS2" "sendkey $k"
        sleep 1
    done
    sleep 3
) > "$ps2_fifo" &
ps2_feeder_pid=$!

"$QEMU" -kernel "$workdir/boot-gate.bin" -initrd "$initrd" \
    -drive file="$disk",format=raw,if=ide,index=0 \
    -serial stdio \
    -monitor "unix:$MON_PS2,server,nowait" \
    -display none -vga std -no-reboot -m 256M < "$ps2_fifo" > "$ps2log" 2>&1 &
ps2_pid=$!

ps2_deadline=$(( $(date +%s) + BOOT_TIMEOUT ))
while kill -0 "$ps2_pid" 2>/dev/null && [ "$(date +%s)" -lt "$ps2_deadline" ]; do
    if [ -s "$ps2log" ] && grep -qaF 'home-os home-os x86_64' "$ps2log" 2>/dev/null; then
        break
    fi
    sleep 1
done
reap_pid "$ps2_pid"; ps2_pid=""
reap_pid "$ps2_feeder_pid"; ps2_feeder_pid=""

if ! grep -qaF 'home-os home-os x86_64' "$ps2log" 2>/dev/null; then
    echo "" >&2
    echo "RATCHET BROKEN: keys typed on the PS/2 keyboard did not reach the shell." >&2
    echo "Last 15 lines of that run's serial output:" >&2
    tail -15 "$ps2log" >&2
    exit 1
fi
echo "boot-gate: ps2 keyboard typed a command and the shell ran it"

# A third run: suspend to RAM and come back.
#
# Its own boot, because suspending ends a run — which is exactly why the main
# gate cannot test this. The sequence is: let the kernel boot, tell it to
# suspend, confirm from *outside* the guest that the machine actually went to
# sleep, wake it, and require the kernel to say it came back.
#
# The outside confirmation matters. A kernel that printed "resumed" without
# ever suspending would pass a serial-only check; QEMU reporting the VM as
# suspended is the part the guest cannot fake.
s3log="$workdir/serial-s3.log"
s3_fifo="$workdir/s3.fifo"
mkfifo "$s3_fifo"
(
    swait=0
    while [ "$swait" -lt "$BOOT_TIMEOUT" ]; do
        if [ -s "$s3log" ] && grep -qaF '[Kernel] Entering main loop' "$s3log" 2>/dev/null; then
            break
        fi
        sleep 1
        swait=$(( swait + 1 ))
    done
    sleep 1
    printf 'suspend\n'
    sleep "$BOOT_TIMEOUT"
) > "$s3_fifo" &
s3_feeder_pid=$!

"$QEMU" -kernel "$workdir/boot-gate.bin" -initrd "$initrd" \
    -drive file="$disk",format=raw,if=ide,index=0 \
    -serial stdio \
    -monitor "unix:$MON_S3,server,nowait" \
    -display none -vga std -no-reboot -m 256M < "$s3_fifo" > "$s3log" 2>&1 &
s3_pid=$!

# Wait for the guest to say it is going down, then for QEMU to agree it has.
s3_suspended=0
s3_deadline=$(( $(date +%s) + BOOT_TIMEOUT ))
while kill -0 "$s3_pid" 2>/dev/null && [ "$(date +%s)" -lt "$s3_deadline" ]; do
    if [ -s "$s3log" ] && grep -qaF '[S3] suspending' "$s3log" 2>/dev/null; then
        s3_status="$(mon_query_status "$MON_S3" || true)"
        case "$s3_status" in
            *suspended*) s3_suspended=1; break ;;
        esac
    fi
    sleep 1
done

if [ "$s3_suspended" = 1 ]; then
    # Wake it, the way a power button or a timer would.
    mon_send "$MON_S3" "system_wakeup" "@sleep:3"
    wake_deadline=$(( $(date +%s) + 30 ))
    while kill -0 "$s3_pid" 2>/dev/null && [ "$(date +%s)" -lt "$wake_deadline" ]; do
        if grep -qaF '[S3] resumed from suspend-to-RAM' "$s3log" 2>/dev/null; then
            break
        fi
        sleep 1
    done
fi
reap_pid "$s3_pid"; s3_pid=""
reap_pid "$s3_feeder_pid"; s3_feeder_pid=""

if [ "$s3_suspended" != 1 ]; then
    echo "" >&2
    echo "RATCHET BROKEN: the machine did not enter S3." >&2
    echo "Last 15 lines of that run's serial output:" >&2
    tail -15 "$s3log" >&2
    exit 1
fi
if ! grep -qaF '[S3] resumed from suspend-to-RAM' "$s3log" 2>/dev/null; then
    echo "" >&2
    echo "RATCHET BROKEN: the machine suspended but did not resume." >&2
    echo "Last 15 lines of that run's serial output:" >&2
    tail -15 "$s3log" >&2
    exit 1
fi
echo "boot-gate: suspended to RAM and resumed, confirmed suspended by QEMU"

# The net-echo gate, both directions.
#
# The kernel's own lines say it connected out and got its bytes back, and that
# it accepted a connection and echoed. This checks the *other* end of each:
# the host client saw its payload returned unchanged, which is the half the
# guest cannot assert about itself.
if ! grep -qF 'echo-client: 32 bytes returned unchanged' "$workdir/echo-client.log" 2>/dev/null; then
    echo "" >&2
    echo "RATCHET BROKEN: the host client did not get its bytes back from the guest." >&2
    echo "--- echo client ---" >&2
    cat "$workdir/echo-client.log" >&2 2>/dev/null
    echo "--- guest, last 15 lines ---" >&2
    tail -15 "$log" >&2
    exit 1
fi
echo "boot-gate: net-echo both ways, host client got 32 bytes back"

echo "boot-gate: $reached/$total milestones reached"

if [ "$reached" -lt "$total" ]; then
    # On stdout as well as stderr. A caller redirecting only stdout — which is
    # the ordinary way to capture a run — otherwise gets a count with no
    # explanation of it.
    echo ""
    echo "boot-gate: milestones not reached ($(( total - reached ))):"
    printf '%s' "$missing_all" | sed 's/^/  - /'
    echo "" >&2
    echo "RATCHET BROKEN: the boot stopped short." >&2
    echo "First milestone not reached: $missing" >&2
    echo "" >&2
    echo "Last 15 lines of serial output:" >&2
    tail -15 "$log" >&2
    exit 1
fi

echo "BOOTED: the kernel reached the end of init."
