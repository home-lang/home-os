#!/bin/bash
# boot-gate-aarch64.sh — the ARM64 boot ratchet.
#
# Builds the ARM64 kernel through the Home compiler, links it against the
# ARM64 boot assembly, boots it on QEMU's `virt` machine, and asserts every
# line of scripts/boot-milestones-aarch64.txt appears on the serial console in
# order on both direct ELF entry and a raw EL2 boot. The latter checks the
# actual exception level, x0 and stack at kernel_main before its first instruction.
#
# QEMU has no Raspberry Pi 5 machine model — there is no RP1 — so `virt` is
# what can run on every commit. It proves the compiler, the frame layout, the
# MMIO path and the boot handoff. Only the Pi's own peripherals are left for
# the hardware gate (home-lang/home-os#63), which is the honest division: this
# script must never be described as testing a Pi.
#
# Usage: scripts/boot-gate-aarch64.sh [--keep] [--entry FILE]
#   --keep       leave the build directory and serial log in place
#   --entry F    kernel entry .home file (default kernel/src/arm64_poc.home)
#
# Environment:
#   HOME_COMPILER  path to the `home` binary
#   ZIG            path to a zig binary, used only as assembler and linker
#   NM             ELF symbol reader (default llvm-nm or nm)
#   QEMU           path to qemu-system-aarch64
#   BOOT_TIMEOUT   seconds to wait for the milestones (default 30)
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
# shellcheck source=scripts/lib/home-compiler.sh
source "$SCRIPT_DIR/lib/home-compiler.sh"
MILESTONES="$REPO_ROOT/scripts/boot-milestones-aarch64.txt"
ENTRY="$REPO_ROOT/kernel/src/arm64_poc.home"
LINKER="$REPO_ROOT/kernel/linker-virt.ld"
BOOT_S="$REPO_ROOT/kernel/src/arch/arm64/boot.s"
KEEP=0
BOOT_TIMEOUT="${BOOT_TIMEOUT:-30}"

while [ $# -gt 0 ]; do
    case "$1" in
        --keep) KEEP=1; shift ;;
        --entry)
            [ $# -ge 2 ] || { echo "error: --entry requires a file path" >&2; exit 2; }
            ENTRY="$2"; shift 2 ;;
        --entry=*) ENTRY="${1#*=}"; shift ;;
        -h|--help) sed -n '2,25p' "$0"; exit 0 ;;
        *) echo "unknown option: $1" >&2; exit 2 ;;
    esac
done

fail() { echo "error: $*" >&2; exit 2; }

# --- toolchain ---------------------------------------------------------------
resolve_home_compiler "$REPO_ROOT" || fail "home compiler not found (set HOME_COMPILER)"
resolve_zig "$REPO_ROOT" || \
    fail "zig not found (set ZIG); it is the cross-assembler and linker, no kernel logic is written in it"

QEMU="${QEMU:-}"
if [ -z "$QEMU" ]; then
    if command -v qemu-system-aarch64 >/dev/null 2>&1; then
        QEMU="qemu-system-aarch64"
    else
        # The repo's own pantry environment, when one has been installed.
        for cand in "$REPO_ROOT"/pantry/qemu.org/*/bin/qemu-system-aarch64; do
            [ -x "$cand" ] && { QEMU="$cand"; break; }
        done
    fi
fi
[ -n "$QEMU" ] && command -v "$QEMU" >/dev/null 2>&1 || \
    fail "qemu-system-aarch64 not found (set QEMU, or: pantry install qemu)"

[ -f "$ENTRY" ]      || fail "kernel entry $ENTRY not found"
[ -f "$BOOT_S" ]     || fail "boot assembly $BOOT_S not found"
[ -f "$LINKER" ]     || fail "linker script $LINKER not found"
[ -f "$MILESTONES" ] || fail "milestone list $MILESTONES not found"

BUILD="$(mktemp -d "${TMPDIR:-/tmp}/homeos-aarch64-virt.XXXXXX")"
ACTIVE_QPID=""
cleanup_aarch64_boot() {
    if [ -n "${ACTIVE_QPID:-}" ] && kill -0 "$ACTIVE_QPID" 2>/dev/null; then
        kill "$ACTIVE_QPID" 2>/dev/null || true
        sleep 0.1
        kill -9 "$ACTIVE_QPID" 2>/dev/null || true
    fi
    if [ "${KEEP:-0}" != 1 ] && [ -n "${BUILD:-}" ]; then
        rm -rf "$BUILD"
    fi
}
trap cleanup_aarch64_boot EXIT INT TERM

# --- collect the module set ---------------------------------------------------
# An imported module's declarations are registered in the importing file, but
# its function bodies are not emitted there — so every module reached by an
# import needs compiling and linking in its own right, or the link fails on an
# undefined symbol. Walk the import graph from the entry file.
collect_modules() {
    local pending="$1"
    local seen=""
    local current dir imported rel abs
    while [ -n "$pending" ]; do
        current="${pending%%$'\n'*}"
        if [ "$pending" = "$current" ]; then pending=""; else pending="${pending#*$'\n'}"; fi
        [ -z "$current" ] && continue
        case "$seen" in *"|$current|"*) continue ;; esac
        seen="$seen|$current|"
        echo "$current"
        dir="$(cd "$(dirname "$current")" && pwd)"
        # `import "./path.home" as name` — the quoted path is relative to the
        # importing file, which is why this resolves against its directory.
        imported="$(sed -n 's/^[[:space:]]*import[[:space:]]*"\([^"]*\.home\)".*/\1/p' "$current" 2>/dev/null)"
        while IFS= read -r rel; do
            [ -z "$rel" ] && continue
            local resolved_dir
            resolved_dir="$(cd "$dir" 2>/dev/null && cd "$(dirname "$rel")" 2>/dev/null && pwd)" || continue
            abs="$resolved_dir/$(basename "$rel")"
            [ -f "$abs" ] && pending="$pending"$'\n'"$abs"
        done <<< "$imported"
    done
}

MODULES="$(collect_modules "$(cd "$(dirname "$ENTRY")" && pwd)/$(basename "$ENTRY")")"
echo "==> module set:"
echo "$MODULES" | sed "s|^$REPO_ROOT/|    |"

# --- build --------------------------------------------------------------------
OBJECTS=()
while IFS= read -r module; do
    [ -z "$module" ] && continue
    name="$(echo "${module#$REPO_ROOT/}" | sed 's|/|_|g; s|\.home$||')"
    echo "==> compiling $(basename "$module") for aarch64"
    if ! "$HOME_COMPILER" build "$module" --kernel --target=aarch64-freestanding \
            -o "$BUILD/$name.s" >"$BUILD/$name.log" 2>&1; then
        echo "--- compiler output:" >&2
        cat "$BUILD/$name.log" >&2
        fail "the Home compiler could not lower $module for aarch64"
    fi
    # The kernel backend emits a marker comment and carries on when it meets
    # something it cannot lower, so exit status 0 does not mean it compiled.
    if grep -qE '# (ERROR|unsupported)' "$BUILD/$name.s"; then
        echo "--- unlowered constructs:" >&2
        grep -E '# (ERROR|unsupported)' "$BUILD/$name.s" | head -20 >&2
        fail "$module contains constructs the aarch64 backend cannot lower"
    fi
    "$ZIG" cc -c -x assembler -target aarch64-freestanding "$BUILD/$name.s" \
        -o "$BUILD/$name.o" || fail "assembler rejected the code generated from $module"
    OBJECTS+=("$BUILD/$name.o")
done <<< "$MODULES"

echo "==> assembling boot code and linking"
"$ZIG" cc -c -x assembler -target aarch64-freestanding "$BOOT_S" \
    -o "$BUILD/boot.o" || fail "assembler rejected $BOOT_S"
# boot.o first: the linker script keeps .text.boot at the start of the image,
# and an ELF loader honours the entry symbol but a raw binary is jumped to at
# its first byte.
"$ZIG" ld.lld -T "$LINKER" -o "$BUILD/kernel.elf" "$BUILD/boot.o" "${OBJECTS[@]}" \
    || fail "link failed"

# --- boot --------------------------------------------------------------------
boot() {
    local LOG="$1" QPID deadline last_needed rc pos missing line found
    shift
    echo "==> booting on qemu virt (cortex-a76, timeout ${BOOT_TIMEOUT}s, $(basename "$LOG"))"
    "$QEMU" -cpu cortex-a76 -m 512M -nographic -serial mon:stdio "$@" >"$LOG" 2>&1 &
    QPID=$!
    ACTIVE_QPID="$QPID"

    # Poll rather than sleeping the whole timeout: a passing run should finish in
    # well under a second, and a CI job should not pay 30s for it.
    deadline=$(( $(date +%s) + BOOT_TIMEOUT ))
    last_needed="$(grep -vE '^[[:space:]]*(#|$)' "$MILESTONES" | tail -1 | tr -d '\r' | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')"
    while [ "$(date +%s)" -lt "$deadline" ]; do
        if [ -n "$last_needed" ] && grep -qaF -e "$last_needed" "$LOG" 2>/dev/null; then
            break
        fi
        kill -0 "$QPID" 2>/dev/null || break
        sleep 0.2
    done
    kill "$QPID" 2>/dev/null || true
    sleep 0.1
    kill -9 "$QPID" 2>/dev/null || true
    wait "$QPID" 2>/dev/null || true
    ACTIVE_QPID=""

    # --- assert ------------------------------------------------------------------
    # Order matters: search strictly after the previous milestone's line number so
    # repeated lines cannot trigger false out-of-order errors or match earlier text.
    rc=0
    pos=0
    missing=0
    while IFS= read -r line; do
        line="${line%$'\r'}"
        line="$(printf '%s' "$line" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')"
        case "$line" in ''|\#*) continue ;; esac
        rel_found="$(tail -n +"$((pos + 1))" "$LOG" 2>/dev/null | grep -anF -m1 -e "$line" | cut -d: -f1)"
        if [ -n "$rel_found" ]; then
            pos=$((pos + rel_found))
            echo "ok  $line"
        else
            earlier="$(grep -anF -m1 -e "$line" "$LOG" 2>/dev/null | cut -d: -f1)"
            if [ -n "$earlier" ]; then
                echo "OUT OF ORDER  $line (line $earlier, expected after $pos)" >&2
            else
                echo "MISSING  $line" >&2
                missing=$((missing + 1))
            fi
            rc=1
        fi
    done < "$MILESTONES"

    if [ "$rc" != 0 ]; then
        echo "" >&2
        echo "boot-aarch64: FAIL ($missing milestone(s) missing)" >&2
        echo "--- serial log:" >&2
        cat "$LOG" >&2
        exit 1
    fi
}

# Preserve the original ELF gate. Direct ELF entry does not exercise QEMU's
# raw-image boot stub or its device-tree handoff.
boot "$BUILD/serial.log" -M virt -kernel "$BUILD/kernel.elf"

read_elf64_symbols() {
    local elf="$1" out="$2" cand=""
    if [ -n "${NM:-}" ]; then
        "$NM" "$elf" >"$out" 2>/dev/null && return 0
        fail "cannot read kernel symbols with NM=$NM"
    fi
    for cand in \
        "$(command -v llvm-nm 2>/dev/null || true)" \
        /opt/homebrew/opt/llvm/bin/llvm-nm \
        /usr/local/opt/llvm/bin/llvm-nm \
        "$(command -v aarch64-linux-gnu-nm 2>/dev/null || true)" \
        "$(command -v nm 2>/dev/null || true)"; do
        [ -n "$cand" ] && [ -x "$cand" ] || continue
        if "$cand" "$elf" >"$out" 2>/dev/null && [ -s "$out" ]; then
            return 0
        fi
    done
    # Minimal Python ELF64 .symtab fallback (for hosts where /usr/bin/nm only parses Mach-O)
    python3 - "$elf" >"$out" <<'ELFSYM' || return 1
import struct, sys
data = open(sys.argv[1], "rb").read()
if data[:4] != b"\x7fELF" or data[4] != 2 or data[5] != 1:
    sys.exit(1)
e_shoff = struct.unpack_from("<Q", data, 40)[0]
e_shentsize, e_shnum = struct.unpack_from("<HH", data, 58)
shdrs = [struct.unpack_from("<IIQQQQIIQQ", data, e_shoff + i * e_shentsize) for i in range(e_shnum)]
for sh in shdrs:
    if sh[1] == 2:  # SHT_SYMTAB
        _, _, _, _, off, size, link, _, _, entsize = sh
        str_off, str_sz = shdrs[link][4], shdrs[link][5]
        strtab = data[str_off:str_off + str_sz]
        if entsize == 0:
            continue
        for pos in range(off, off + size, entsize):
            st_name, st_info, _, st_shndx, st_value, _ = struct.unpack_from("<IBBHQQ", data, pos)
            if st_name == 0 or st_shndx == 0:
                continue
            end = strtab.find(b"\x00", st_name)
            if end == -1:
                continue
            name = strtab[st_name:end].decode("utf-8", "replace")
            if name:
                print(f"{st_value:016x} T {name}")
ELFSYM
    [ -s "$out" ]
}
read_elf64_symbols "$BUILD/kernel.elf" "$BUILD/symbols" || fail "cannot read ELF64 kernel symbols (set NM)"
symbol() {
    local address
    address="$(awk -v name="$1" '$3 == name {print tolower($1)}' "$BUILD/symbols")"
    [[ "$address" =~ ^[0-9a-f]{16}$ ]] || return 1
    printf '%s' "$address"
}
start="$(symbol _start)" || fail "missing or ambiguous _start"
entry="$(symbol kernel_main)" || fail "missing or ambiguous kernel_main"
stack="$(symbol __stack_top)" || fail "missing or ambiguous __stack_top"
[ "$start" = 0000000040080000 ] || fail "unexpected virt raw kernel address"
[[ "$stack" =~ ^00000000[45][0-9a-f]{6}0$ ]] || fail "invalid virt stack address"

"$ZIG" objcopy -O binary "$BUILD/kernel.elf" "$BUILD/kernel.img" || fail "cannot extract raw kernel"
[ -s "$BUILD/kernel.img" ] || fail "empty raw kernel"
trace="$BUILD/handoff.log"
: > "$trace" || fail "cannot clear handoff log"
boot "$BUILD/serial-el2.log" -M virt,virtualization=on -kernel "$BUILD/kernel.img" \
    -d cpu -dfilter "0x$start+4,0x$entry+4" -D "$trace"

# Trace only the two entry blocks. Require an aligned DTB pointer in this
# machine's 512 MiB RAM, the same x0 at Home entry, and the linked EL1 stack.
# String comparisons avoid awk converting register values to floating point.
awk -v start="$start" -v entry="$entry" -v stack="$stack" '
    $1 ~ /^PC=/ {
        blocks++
        if (blocks == 1 && $1 == "PC=" start && $2 ~ /^X00=00000000[45][0-9a-f]+[08]$/ && length($2) == 20)
            initial = $2
        if (blocks == 2 && $1 == "PC=" entry && initial && $2 == initial)
            preserved = 1
    }
    blocks == 2 && $3 == "SP=" stack { aligned = 1 }
    /^PSTATE=/ {
        if (blocks == 1 && / EL2h( |$)/) el2 = 1
        if (blocks == 2 && / EL1h( |$)/) el1 = 1
    }
    END {
        if (blocks != 2 || !preserved || !aligned || !el2 || !el1) exit 1
        print "ok  EL2 to EL1, preserved " initial ", SP=" stack
    }
' "$trace" || { cat "$trace" >&2; fail "raw ARM64 entry contract failed"; }

echo "boot-aarch64: PASS"
