#!/bin/bash
# home-os canonical build entry
#
# This is the single, canonical build dispatcher for home-os. It replaces
# the previous family of build-*.sh scripts (build-home, build-home-zig,
# build-home-simple, build-rpi5, build-pi-image, build-pi3-minimal,
# build-legacy-boot, build-standalone, build-initramfs, build-all,
# build-unified). Each old script is now a subcommand of this dispatcher.
#
# Usage:
#   ./scripts/build.sh <subcommand> [options]
#   ./scripts/build.sh --help
#
# Run "./scripts/build.sh help" to see all subcommands and options.
#
# Environment variables (with defaults):
#   KERNEL_DIR     Path to the kernel directory  (default: $REPO_ROOT/kernel)
#   ISO_DIR        Path for ISO staging          (default: $KERNEL_DIR/iso)
#   BUILD_DIR     Path for build artifacts      (default: $KERNEL_DIR/build)
#   HOME_REPO      Path to the Home compiler repo (default: $REPO_ROOT/../home)
#   HOME_COMPILER  Path to the home binary       (default: $HOME_REPO/zig-out/bin/home)
#
# This file is deliberately readable: the dispatcher (case statement) and
# the usage text live near the top; each subcommand is implemented as a
# self-contained cmd_<name> function further down.

set -euo pipefail

# ---------------------------------------------------------------------------
# Portable path resolution (shared with run-qemu.sh)
# ---------------------------------------------------------------------------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
# shellcheck source=scripts/lib/home-compiler.sh
source "$SCRIPT_DIR/lib/home-compiler.sh"

# Canonicalize a path to an absolute path even if it does not yet exist.
abspath() {
    case "$1" in
        /*) printf '%s\n' "$1" ;;
        *)  printf '%s/%s\n' "$PWD" "$1" ;;
    esac
}

KERNEL_DIR="$(abspath "${KERNEL_DIR:-$REPO_ROOT/kernel}")"
ISO_DIR="$(abspath "${ISO_DIR:-$KERNEL_DIR/iso}")"
BUILD_DIR="$(abspath "${BUILD_DIR:-$KERNEL_DIR/build}")"
# Home compiler discovery via shared helper (falls back to HOME_REPO/zig-out/bin/home
# so non-compiler subcommands such as `help` or `clean` still run cleanly).
if [ -z "${HOME_REPO:-}" ]; then
    for _cand in "$REPO_ROOT/../home" "$REPO_ROOT/../lang"; do
        if [ -f "$_cand/zig-out/bin/home" ] && [ -x "$_cand/zig-out/bin/home" ]; then HOME_REPO="$_cand"; break; fi
    done
    HOME_REPO="${HOME_REPO:-$REPO_ROOT/../home}"
fi
HOME_REPO="$(abspath "$HOME_REPO")"
if [ -z "${HOME_COMPILER:-}" ]; then
    resolve_home_compiler "$REPO_ROOT" 2>/dev/null || HOME_COMPILER="$HOME_REPO/zig-out/bin/home"
fi

# Minimum Viable Kernel entry point (MASTER_PLAN Appendix A / Phase 0).
MVK_ENTRY="$(abspath "${MVK_ENTRY:-$KERNEL_DIR/src/mvk_poc.home}")"

# Top-level build directory for multi-target builds (rpi5, pi-image, etc.).
# Differs from BUILD_DIR which targets the x86-64 kernel build tree.
PROJECT_BUILD_DIR="$(abspath "${PROJECT_BUILD_DIR:-$REPO_ROOT/build}")"

# Pi firmware staging directory (used by rpi5 subcommand).
RPI5_DIR="$(abspath "${RPI5_DIR:-$REPO_ROOT/rpi5}")"

# Colors (only used when stdout is a tty).
if [ -t 1 ]; then
    C_RED='\033[0;31m'
    C_GREEN='\033[0;32m'
    C_YELLOW='\033[1;33m'
    C_BLUE='\033[0;34m'
    C_RESET='\033[0m'
else
    C_RED=''
    C_GREEN=''
    C_YELLOW=''
    C_BLUE=''
    C_RESET=''
fi

log_info()    { printf '%b[INFO]%b %s\n'    "$C_BLUE"   "$C_RESET" "$*"; }
log_success() { printf '%b[OK]%b %s\n'      "$C_GREEN"  "$C_RESET" "$*"; }
log_warn()    { printf '%b[WARN]%b %s\n'    "$C_YELLOW" "$C_RESET" "$*"; }
log_error()   { printf '%b[ERROR]%b %s\n'   "$C_RED"    "$C_RESET" "$*" >&2; }

# ---------------------------------------------------------------------------
# Usage
# ---------------------------------------------------------------------------
usage() {
    cat <<EOF
home-os build dispatcher

Usage:
  ./scripts/build.sh <subcommand> [options]
  ./scripts/build.sh --help

Subcommands (kernel builds):
  mvk                 Minimum Viable Kernel: compile the MVK entry with the
                      Home compiler, link via kernel/linker.ld into a
                      multiboot2 ELF. Default if no subcommand is given.
                      This is the MASTER_PLAN Phase 0 build target.
  kernel              REMOVED — built a nonexistent src/kernel.zig. Use mvk.
  home                Build the kernel via the Home compiler (Home -> .s,
                      then GNU as + ld). Produces ELF + bootable ISO.
  home-zig            Build the kernel via the Home compiler + Zig as the
                      assembler/linker. Produces ELF + bootable ISO.
  home-simple         Compile the Home kernel_main on top of a Zig-built
                      base kernel. Diagnostic / proof-of-concept build.
  standalone          Auto-detect the .home kernel entry (main.home /
                      kernel_main.home / kernel.home) and build via
                      Home compiler + Zig.

Subcommands (Pi / image builds):
  rpi5 [--profile=serial]  Build Raspberry Pi 5 serial boot files.
  pi-image [opts]     Build Pi 5 serial disk media or stage legacy Pi 3/4 files.
                      Pi 5: --target=rpi5 --profile=serial
                      Legacy: --target={rpi3|rpi4} --size=2G
                               --boot-size=256M --profile=NAME
  pi3-minimal [opts]  Pi 3 B+ minimal image (1GB RAM target).
                      Options: --release --debug --image --dry-run

Subcommands (extras):
  legacy-boot [opts]  Build the legacy BIOS bootloader (MBR + Stage 2)
                      and a bootable disk image.
                      Options: --clean --verbose
  initramfs [opts]    Build an initramfs cpio archive.
                      Options: --profile={minimal|server|desktop|pi}
                               --target={x86-64|rpi3|rpi4|rpi5}
                               --compress={none|gzip|lz4|xz}
                               --no-strip --no-modules
  all [target]        Build the declared target file set.
                      x86_64 (default): Appendix A kernel
                      arm64: Pi 5 serial kernel and boot files
  unified [args]      Run the multi-target unified build (formerly
                      build-unified.sh). Accepts every flag the old
                      script accepted. Run "./scripts/build.sh unified
                      --help" for the full list.

Convenience flags (forwarded to "unified"):
  --target=ARCH       x86-64 | arm64 | rpi3 | rpi4 | rpi5
  --profile=NAME      minimal-headless | server | desktop | pi-optimized | serial
  --release | --debug
  --iso               Create bootable ISO (x86-64).
  --run               Boot the kernel in QEMU after building.

Environment variables:
  KERNEL_DIR         Path to the kernel directory     (default: \$REPO_ROOT/kernel)
  ISO_DIR            Path for ISO staging             (default: \$KERNEL_DIR/iso)
  BUILD_DIR          Path for build artifacts         (default: \$KERNEL_DIR/build)
  PROJECT_BUILD_DIR  Multi-target build root          (default: \$REPO_ROOT/build)
  HOME_REPO          Path to the Home compiler repo   (default: \$REPO_ROOT/../home)
  HOME_COMPILER      Path to the home binary          (default: \$HOME_REPO/zig-out/bin/home)
  RPI5_DIR           Pi 5 firmware staging dir        (default: \$REPO_ROOT/rpi5)

Examples:
  ./scripts/build.sh                           # Minimum Viable Kernel (x86-64)
  ./scripts/build.sh mvk                       # same as above
  ./scripts/build.sh home                      # build via Home compiler
  ./scripts/build.sh rpi5 --profile=serial     # build for Raspberry Pi 5 (serial)
  ./scripts/build.sh pi-image --target=rpi4
  ./scripts/build.sh pi-image --target=rpi5 --profile=serial
  ./scripts/build.sh initramfs --profile=minimal
  ./scripts/build.sh --target=x86-64 --release # forwarded to unified
  ./scripts/build.sh unified all --iso         # build all implemented targets + ISO
EOF
}

# ---------------------------------------------------------------------------
# Helpers shared by multiple subcommands
# ---------------------------------------------------------------------------

# Resolve grub-mkrescue, echoing the binary name to stdout. Returns 1 if
# none of the known names are available on PATH or in the homebrew prefix.
find_grub_mkrescue() {
    if command -v i686-elf-grub-mkrescue >/dev/null 2>&1; then
        echo "i686-elf-grub-mkrescue"
    elif command -v grub-mkrescue >/dev/null 2>&1; then
        echo "grub-mkrescue"
    elif [ -x "/opt/homebrew/bin/i686-elf-grub-mkrescue" ]; then
        echo "/opt/homebrew/bin/i686-elf-grub-mkrescue"
    elif command -v x86_64-elf-grub-mkrescue >/dev/null 2>&1; then
        echo "x86_64-elf-grub-mkrescue"
    else
        return 1
    fi
}

# Resolve a zig binary into $ZIG. Zig is used only as an assembler/linker
# for freestanding targets — no kernel logic is written in Zig (CLAUDE.md).
# Order: $ZIG, PATH, the Home repo's pinned pantry toolchain.
require_zig() {
    if [ -n "${ZIG:-}" ] && command -v "$ZIG" >/dev/null 2>&1; then
        return 0
    fi
    if command -v zig >/dev/null 2>&1; then
        ZIG="zig"
        return 0
    fi
    if [ -x "$HOME_REPO/pantry/.bin/zig" ]; then
        ZIG="$HOME_REPO/pantry/.bin/zig"
        log_info "Using Zig from the Home toolchain: $ZIG"
        return 0
    fi
    log_error "Zig compiler not found (assembler/linker for freestanding targets)!"
    echo "  Install it, or set ZIG=/path/to/zig." >&2
    exit 1
}

require_home_compiler() {
    if ! resolve_home_compiler "$REPO_ROOT"; then
        log_error "Home compiler not found"
        echo "  Build the Home compiler first:" >&2
        echo "    cd \"$HOME_REPO\" && zig build" >&2
        echo "  Or set HOME_COMPILER / HOME_REPO env vars to point at an existing build." >&2
        exit 1
    fi
}

require_tool() {
    local tool="$1"
    if ! command -v "$tool" >/dev/null 2>&1; then
        log_error "$tool not found. Please install it."
        exit 1
    fi
}

# Fail loudly when a required source file is missing. Replaces the old
# silent-fallback behavior (MASTER_PLAN Phase 0 / stub register S1).
require_file() {
    local file="$1"
    if [ ! -f "$file" ]; then
        log_error "Required file not found: $file"
        exit 1
    fi
}

# Make ISO from $ISO_DIR -> $BUILD_DIR/home-os.iso. Echoes the resolved
# grub-mkrescue binary on success.
make_iso() {
    local grub
    if ! grub="$(find_grub_mkrescue)"; then
        log_error "grub-mkrescue not found. Install with:"
        echo "  macOS: brew install i686-elf-grub xorriso" >&2
        echo "  Linux: sudo apt install grub-pc-bin xorriso" >&2
        exit 1
    fi
    log_info "Using: $grub"
    local iso_log
    iso_log="$(mktemp)"
    if ! "$grub" -o "$BUILD_DIR/home-os.iso" "$ISO_DIR" >"$iso_log" 2>&1; then
        grep -v "warning:" "$iso_log" >&2 || cat "$iso_log" >&2
        rm -f "$iso_log"
        log_error "grub-mkrescue failed to create ISO"
        exit 1
    fi
    grep -v "warning:" "$iso_log" || true
    rm -f "$iso_log"
    if [ ! -s "$BUILD_DIR/home-os.iso" ]; then
        log_error "ISO file was not created or is empty: $BUILD_DIR/home-os.iso"
        exit 1
    fi
}

# ---------------------------------------------------------------------------
# Subcommand: kernel (generic x86-64 build via Zig)
# Replaces: scripts/build.sh (old)
# ---------------------------------------------------------------------------
cmd_mvk() {
    echo "=== Building HomeOS Minimum Viable Kernel ==="
    # MASTER_PLAN Phase 0 (#26). Pipeline:
    #   mvk entry .home --(home --kernel)--> x86-64 asm
    #   --> assemble + link with boot.s via linker.ld --> multiboot2 ELF
    # The proof-of-life string "HomeOS v0.1: kernel_main reached" must appear
    # on serial when this ELF boots in QEMU (scripts/boot-test.sh).
    require_home_compiler
    require_zig
    require_file "$MVK_ENTRY"
    require_file "$KERNEL_DIR/src/boot.s"
    require_file "$KERNEL_DIR/linker.ld"

    mkdir -p "$BUILD_DIR"

    log_info "[1/2] Compiling $MVK_ENTRY -> x86-64 assembly..."
    "$HOME_COMPILER" build "$MVK_ENTRY" --kernel -o "$BUILD_DIR/mvk.s"
    require_file "$BUILD_DIR/mvk.s"
    if grep -qE '# (ERROR|unsupported)' "$BUILD_DIR/mvk.s"; then
        log_error "Home compiler emitted unlowered markers in $BUILD_DIR/mvk.s:"
        grep -m5 -E '# (ERROR|unsupported)' "$BUILD_DIR/mvk.s" >&2
        exit 1
    fi

    log_info "[2/2] Assembling + linking multiboot2 ELF..."
    cd "$KERNEL_DIR"
    "$ZIG" build-exe \
        src/boot.s \
        "$BUILD_DIR/mvk.s" \
        -target x86_64-freestanding \
        -O ReleaseSafe \
        -T linker.ld \
        --name home-kernel \
        -femit-bin="$BUILD_DIR/home-kernel.elf"

    require_file "$BUILD_DIR/home-kernel.elf"

    # Flat image for QEMU's -kernel loader. QEMU only implements Multiboot1
    # and its ELF path rejects 64-bit images, so boot.s carries an a.out-kludge
    # header and QEMU is handed this raw copy instead. GRUB boots the ELF.
    log_info "Emitting flat binary for QEMU -kernel..."
    "$ZIG" objcopy -O binary "$BUILD_DIR/home-kernel.elf" "$BUILD_DIR/home-kernel.bin"
    require_file "$BUILD_DIR/home-kernel.bin"

    log_success "MVK built:"
    ls -lh "$BUILD_DIR/home-kernel.elf" "$BUILD_DIR/home-kernel.bin"
    echo ""
    echo "Boot it:  ./scripts/boot-test.sh"
}

cmd_kernel() {
    echo "=== Building home-os kernel ==="
    # The legacy Zig kernel entry (src/kernel.zig) never existed and has been
    # removed (MASTER_PLAN Phase 0, stub register S1). Kernel builds go
    # through the Home compiler.
    log_error "The 'kernel' subcommand built a nonexistent src/kernel.zig and has been removed."
    log_error "Use the Home-compiler build path instead:"
    log_error "  ./scripts/build.sh home        # Home compiler -> GNU as/ld"
    log_error "  ./scripts/build.sh standalone  # auto-detect .home entry + Zig"
    exit 1
}

# ---------------------------------------------------------------------------
# Subcommand: home (Home compiler -> GNU as + ld)
# Replaces: scripts/build-home.sh
# ---------------------------------------------------------------------------
cmd_home() {
    echo "=== Building home-os kernel with Home Compiler ==="
    require_home_compiler
    require_file "$KERNEL_DIR/src/kernel_simple.home"
    require_tool as
    require_tool ld
    log_info "Using Home compiler: $HOME_COMPILER"

    mkdir -p "$BUILD_DIR" "$ISO_DIR/boot/grub"

    cd "$KERNEL_DIR"
    log_info "Step 1: Compiling kernel_simple.home to assembly..."
    "$HOME_COMPILER" build src/kernel_simple.home --kernel -o "$BUILD_DIR/kernel_main.s"
    require_file "$BUILD_DIR/kernel_main.s"
    if grep -qE '# (ERROR|unsupported)' "$BUILD_DIR/kernel_main.s"; then
        log_error "Home compiler emitted unlowered markers in $BUILD_DIR/kernel_main.s:"
        grep -m5 -E '# (ERROR|unsupported)' "$BUILD_DIR/kernel_main.s" >&2
        exit 1
    fi

    log_info "Step 2: Assembling boot.s..."
    as -o "$BUILD_DIR/boot.o" src/boot.s

    log_info "Step 3: Assembling kernel_main.s..."
    as -o "$BUILD_DIR/kernel_main.o" "$BUILD_DIR/kernel_main.s"

    log_info "Step 4: Linking kernel..."
    ld -n -o "$BUILD_DIR/home-kernel.elf" \
        -T linker.ld \
        "$BUILD_DIR/boot.o" \
        "$BUILD_DIR/kernel_main.o"
    ls -lh "$BUILD_DIR/home-kernel.elf"

    cp "$BUILD_DIR/home-kernel.elf" "$ISO_DIR/boot/"

    log_info "Step 5: Creating bootable ISO..."
    make_iso
    log_success "ISO created: $BUILD_DIR/home-os.iso"
    ls -lh "$BUILD_DIR/home-os.iso"

    echo ""
    echo "=== Build complete! ==="
    echo "Run in QEMU: cd \"$REPO_ROOT\" && ./scripts/run-qemu.sh"
}

# ---------------------------------------------------------------------------
# Subcommand: home-zig (Home compiler + Zig assembler/linker)
# Replaces: scripts/build-home-zig.sh
# ---------------------------------------------------------------------------
cmd_home_zig() {
    echo "=== Building home-os kernel with Home compiler (Zig assembler/linker) ==="
    require_home_compiler
    require_zig
    require_file "$KERNEL_DIR/src/kernel_simple.home"

    mkdir -p "$BUILD_DIR" "$ISO_DIR/boot/grub"
    cd "$KERNEL_DIR"

    log_info "Step 1: Compiling kernel_simple.home with Home compiler..."
    "$HOME_COMPILER" build src/kernel_simple.home --kernel -o "$BUILD_DIR/kernel_main.s"
    if grep -qE '# (ERROR|unsupported)' "$BUILD_DIR/kernel_main.s"; then
        log_error "Home compiler emitted unlowered markers in $BUILD_DIR/kernel_main.s"
        exit 1
    fi

    log_info "Step 2: Assembling + linking with Zig..."
    "$ZIG" build-exe \
        src/boot.s \
        "$BUILD_DIR/kernel_main.s" \
        -target x86_64-freestanding \
        -O ReleaseSafe \
        -T linker.ld \
        --name home-kernel \
        -femit-bin="$BUILD_DIR/home-kernel.elf"
    ls -lh "$BUILD_DIR/home-kernel.elf"

    cp "$BUILD_DIR/home-kernel.elf" "$ISO_DIR/boot/"

    log_info "Step 3: Creating bootable ISO..."
    make_iso
    log_success "ISO created: $BUILD_DIR/home-os.iso"
    ls -lh "$BUILD_DIR/home-os.iso"

    echo ""
    echo "=== Build complete! ==="
    echo "Run in QEMU: cd \"$REPO_ROOT\" && ./scripts/run-qemu.sh"
}

# ---------------------------------------------------------------------------
# Subcommand: home-simple (Home kernel_main on top of Zig-built base)
# Replaces: scripts/build-home-simple.sh
# ---------------------------------------------------------------------------
cmd_home_simple() {
    echo "=== Building Home-Compiled Kernel (Simple Method) ==="
    require_home_compiler
    require_file "$KERNEL_DIR/src/kernel_simple.home"

    mkdir -p "$BUILD_DIR"
    cd "$KERNEL_DIR"
    log_info "Compiling Home kernel_main..."
    "$HOME_COMPILER" build src/kernel_simple.home --kernel -o "$BUILD_DIR/home_kernel_main.s"

    log_success "Home code compiled to assembly!"
    echo ""
    echo "Generated assembly from Home compiler:"
    cat "$BUILD_DIR/home_kernel_main.s"
    echo ""
    echo "=== Next Steps ==="
    echo "The Home compiler successfully generated kernel assembly!"
    echo "Integration into full kernel build requires:"
    echo "  1. Assembler that supports AT&T syntax (GNU as)"
    echo "  2. Or convert boot.s to Intel syntax"
    echo "  3. Or use Zig's assembler for the linker step"
}

# ---------------------------------------------------------------------------
# Subcommand: standalone (auto-detect entry, Home + Zig)
# Replaces: scripts/build-standalone.sh
# ---------------------------------------------------------------------------
cmd_standalone() {
    echo "=== Building home-os Kernel (auto-detect entry) ==="
    require_home_compiler
    require_zig

    local kernel_entry=""
    if [ -f "$KERNEL_DIR/src/main.home" ]; then
        kernel_entry="src/main.home"
    elif [ -f "$KERNEL_DIR/src/kernel_main.home" ]; then
        kernel_entry="src/kernel_main.home"
    elif [ -f "$KERNEL_DIR/src/kernel.home" ]; then
        kernel_entry="src/kernel.home"
    else
        log_error "No kernel entry point found (main.home, kernel_main.home, or kernel.home)"
        exit 1
    fi

    mkdir -p "$BUILD_DIR" "$ISO_DIR/boot/grub"
    cd "$KERNEL_DIR"

    local opt_flag="${OPT_FLAG:--O ReleaseSafe}"

    log_info "Step 1: Compiling $kernel_entry with Home compiler..."
    "$HOME_COMPILER" build "$kernel_entry" --kernel -o "$BUILD_DIR/kernel_main.s"
    if grep -qE '# (ERROR|unsupported)' "$BUILD_DIR/kernel_main.s"; then
        log_error "Home compiler emitted unlowered markers in $BUILD_DIR/kernel_main.s"
        exit 1
    fi
    log_success "Home compilation complete"

    echo "Generated assembly (first 50 lines):"
    head -n 50 "$BUILD_DIR/kernel_main.s"
    echo "..."
    echo ""

    log_info "Step 2: Assembling + linking with Zig ($opt_flag)..."
    local asm_inputs=("src/boot.s")
    if [ -f "src/idt_stubs.s" ]; then
        asm_inputs+=("src/idt_stubs.s")
    fi
    if [ -f "src/arch/x86_64/s3.s" ]; then
        asm_inputs+=("src/arch/x86_64/s3.s")
    fi
    # Compile additional Appendix A modules alongside entry when present
    local extra_s=()
    if [ "$kernel_entry" = "src/main.home" ]; then
        mkdir -p "$BUILD_DIR/mods"
        local mod mod_name mod_s
        while IFS= read -r mod; do
            case "$mod" in ''|\#*) continue ;; esac
            [ "$mod" = "kernel/src/main.home" ] && continue
            [ -f "$REPO_ROOT/$mod" ] || continue
            mod_name="$(echo "$mod" | sed 's|/|_|g; s|\.home$||')"
            mod_s="$BUILD_DIR/mods/${mod_name}.s"
            "$HOME_COMPILER" build "$REPO_ROOT/$mod" --kernel -o "$mod_s"
            if grep -qE '# (ERROR|unsupported)' "$mod_s"; then
                log_error "Home compiler emitted unlowered markers in $mod ($mod_s):"
                grep -m5 -E '# (ERROR|unsupported)' "$mod_s" >&2
                exit 1
            fi
            extra_s+=("$mod_s")
        done < <(appendix_a_files "$REPO_ROOT")
    fi

    # shellcheck disable=SC2086
    "$ZIG" build-exe \
        "${asm_inputs[@]}" \
        "$BUILD_DIR/kernel_main.s" \
        ${extra_s[@]+"${extra_s[@]}"} \
        -target x86_64-freestanding \
        $opt_flag \
        -T linker.ld \
        --name home-kernel \
        -femit-bin="$BUILD_DIR/home-kernel.elf"
    ls -lh "$BUILD_DIR/home-kernel.elf"

    "$ZIG" objcopy -O binary "$BUILD_DIR/home-kernel.elf" "$BUILD_DIR/home-kernel.bin"
    require_file "$BUILD_DIR/home-kernel.bin"

    cp "$BUILD_DIR/home-kernel.elf" "$ISO_DIR/boot/"

    if [ ! -f "$ISO_DIR/boot/grub/grub.cfg" ]; then
        cat > "$ISO_DIR/boot/grub/grub.cfg" <<'GRUBCFG'
set timeout=3
set default=0

menuentry "HomeOS" {
    multiboot2 /boot/home-kernel.elf
    boot
}
GRUBCFG
    fi

    log_info "Step 3: Creating bootable ISO..."
    if grub_bin="$(find_grub_mkrescue)"; then
        log_info "Using: $grub_bin"
        if ! "$grub_bin" -o "$BUILD_DIR/home-os.iso" "$ISO_DIR"; then
            log_error "grub-mkrescue failed to create $BUILD_DIR/home-os.iso"
            exit 1
        fi
        if [ ! -s "$BUILD_DIR/home-os.iso" ]; then
            log_error "grub-mkrescue produced an empty ISO: $BUILD_DIR/home-os.iso"
            exit 1
        fi
        log_success "ISO created: $BUILD_DIR/home-os.iso"
        ls -lh "$BUILD_DIR/home-os.iso"
    else
        log_warn "grub-mkrescue not found, skipping ISO creation"
        log_info "Kernel ELF available at: $BUILD_DIR/home-kernel.elf"
    fi

    echo ""
    echo "=== Build complete! ==="
    echo "Run in QEMU: cd \"$REPO_ROOT\" && ./scripts/run-qemu.sh"
}

# ---------------------------------------------------------------------------
# Subcommand: rpi5 (Raspberry Pi 5 build)
# Replaces: scripts/build-rpi5.sh
# ---------------------------------------------------------------------------
cmd_rpi5() (
    case "$#:${1:-}" in
        0:|1:--profile=serial) ;;
        *)
            log_error "Usage: ./scripts/build.sh rpi5 [--profile=serial]"
            exit 2
            ;;
    esac

    require_home_compiler
    if [[ -n ${ZIG:-} ]]; then require_tool "$ZIG"; else require_zig; fi
    require_tool curl
    require_tool shasum

    local target="$PROJECT_BUILD_DIR/rpi5"
    local stage="" module name lock="$PROJECT_BUILD_DIR/.rpi5.lock"
    local objects=()
    mkdir -p "$PROJECT_BUILD_DIR"
    if ! mkdir "$lock"; then
        log_error "Cannot acquire $lock for the Pi 5 build"
        exit 1
    fi
    trap 'if [[ -n $stage ]]; then rm -rf "$stage"; fi; rmdir "$lock"' EXIT
    require_fresh_target() {
        if [[ -e $target || -L $target ]]; then
            log_error "Refusing to replace $target. Set PROJECT_BUILD_DIR to a fresh directory."
            exit 1
        fi
    }
    require_fresh_target
    stage="$(mktemp -d "$PROJECT_BUILD_DIR/.serial.XXXXXXXX")"
    mkdir -p "$stage/bundle/boot" "$stage/bundle/bin"

    while IFS= read -r module || [ -n "$module" ]; do
        module="${module%$'\r'}"
        case "$module" in ''|\#*) continue ;; esac
        name="$(printf '%s' "$module" | sed 's|/|_|g; s|\.home$||')"
        log_info "Compiling $module for aarch64-freestanding"
        "$HOME_COMPILER" build "$REPO_ROOT/$module" --kernel --target=aarch64-freestanding \
            -o "$stage/$name.s"
        if grep -nE '# (ERROR|unsupported)' "$stage/$name.s" >&2; then
            log_error "The Home compiler could not lower $module"
            exit 1
        fi
        "$ZIG" cc -c -x assembler -target aarch64-freestanding "$stage/$name.s" \
            -o "$stage/$name.o"
        objects+=("$stage/$name.o")
    done < "$SCRIPT_DIR/pi5-file-set.txt"

    "$ZIG" cc -c -x assembler -target aarch64-freestanding \
        "$KERNEL_DIR/src/arch/arm64/boot.s" -o "$stage/boot.o"
    "$ZIG" ld.lld -T "$KERNEL_DIR/linker-rpi5.ld" -o "$stage/home-kernel.elf" \
        "$stage/boot.o" "${objects[@]}"
    "$ZIG" objcopy -O binary "$stage/home-kernel.elf" "$stage/bundle/boot/kernel_2712.img"
    test -s "$stage/bundle/boot/kernel_2712.img"
    mv "$stage/home-kernel.elf" "$stage/bundle/bin/"
    cp "$RPI5_DIR/config.txt" "$stage/bundle/boot/"
    if ! awk '
        /^[[:space:]]*kernel[[:space:]]*=/ { names++; if ($0 != "kernel=kernel_2712.img") exit 1 }
        /^[[:space:]]*kernel_address[[:space:]]*=/ { addresses++; if ($0 != "kernel_address=0x80000") exit 1 }
        END { if (names != 1 || addresses != 1) exit 1 }
    ' "$stage/bundle/boot/config.txt"; then
        log_error "Pi 5 configuration does not match the linked kernel"
        exit 1
    fi
    bash "$SCRIPT_DIR/pi/fetch-firmware-dtb.sh" "$stage/bundle/boot"

    # Publish all files together on the same filesystem.
    require_fresh_target
    mv "$stage/bundle" "$target"
    log_success "Pi 5 serial bring-up files staged in $target/boot/"
)

# ---------------------------------------------------------------------------
# Subcommand: pi-image (Pi 5 serial disk image or legacy Pi 3/4 staging)
# Replaces: scripts/build-pi-image.sh
# ---------------------------------------------------------------------------
cmd_pi_image() {
    local target="rpi4"
    local image_size="2G"
    local boot_size="256M"
    local profile="pi-optimized"
    local target_set=0 profile_set=0 custom_size=0

    while [ $# -gt 0 ]; do
        case "$1" in
            --target=*)
                if (( target_set )); then log_error "Duplicate image target"; return 2; fi
                target_set=1
                target="${1#*=}" ;;
            --size=*)
                custom_size=1
                image_size="${1#*=}"
                if [[ ! "$image_size" =~ ^[1-9][0-9]*[GM]$ ]]; then
                    log_error "Invalid --size value '$image_size' (expected e.g. 2G or 512M)"
                    return 2
                fi
                ;;
            --boot-size=*)
                custom_size=1
                boot_size="${1#*=}"
                if [[ ! "$boot_size" =~ ^[1-9][0-9]*[GM]$ ]]; then
                    log_error "Invalid --boot-size value '$boot_size' (expected e.g. 256M or 1G)"
                    return 2
                fi
                ;;
            --profile=*)
                if (( profile_set )); then log_error "Duplicate image profile"; return 2; fi
                profile_set=1
                profile="${1#*=}" ;;
            --help|-h)
                echo "Usage: ./scripts/build.sh pi-image [options]"
                echo "  --target=TARGET    Pi target (rpi3 | rpi4 | rpi5)"
                echo "  --size=SIZE        Image size (e.g., 2G, 4G)"
                echo "  --boot-size=SIZE   Boot partition size (e.g., 256M)"
                echo "  --profile=NAME     Pi 5 requires serial and fixed sizes"
                return 0
                ;;
            *)
                log_error "Unknown pi-image option: $1"
                return 2
                ;;
        esac
        shift
    done

    if [ "$target" = rpi5 ]; then
        if [[ $profile != serial || $custom_size != 0 ]]; then
            log_error "Use pi-image --target=rpi5 --profile=serial without size overrides. TV is pending under #108."
            return 2
        fi
        require_tool python3
        if [[ -n ${ZIG:-} ]]; then require_tool "$ZIG"; else require_zig; fi
        cmd_rpi5 --profile=serial
        ZIG="$ZIG" python3 -B "$SCRIPT_DIR/pi/serial_image.py" "$PROJECT_BUILD_DIR/rpi5"
        return
    fi
    if [[ $profile == serial ]]; then
        log_error "The serial image requires --target=rpi5"
        return 2
    fi
    local image_dir="$PROJECT_BUILD_DIR/pi-image"

    echo ""
    echo "======================================================"
    echo "  HomeOS Raspberry Pi Image Builder"
    echo "======================================================"
    echo ""
    log_info "Target: $target"
    log_info "Image size: $image_size"
    log_info "Boot partition: $boot_size"
    log_info "Profile: $profile"
    echo ""

    rm -rf "$image_dir"
    mkdir -p "$image_dir"/{boot,root}

    log_info "Creating boot partition contents..."
    case "$target" in
        rpi3)
            cat > "$image_dir/boot/config.txt" <<'EOF'
# HomeOS Raspberry Pi 3 Configuration

# 64-bit mode
arm_64bit=1

# Kernel
kernel=home-kernel.img

# Serial console
enable_uart=1

# GPU memory (minimal for headless)
gpu_mem=16

# CPU settings
arm_freq=1200
core_freq=250

# Disable splash
disable_splash=1

# Fast boot
boot_delay=0
EOF
            ;;
        rpi4)
            cat > "$image_dir/boot/config.txt" <<'EOF'
# HomeOS Raspberry Pi 4 Configuration

# 64-bit mode
arm_64bit=1

# Kernel
kernel=home-kernel.img

# Serial console
enable_uart=1
uart_2ndstage=1

# GPU memory
gpu_mem=64

# CPU settings (Pi 4 can go to 1.5GHz)
arm_freq=1500
over_voltage=2

# USB boot support
[pi4]
max_usb_current=1

# PCIe/USB3 settings
dtoverlay=pcie-32bit-dma

# Disable splash
disable_splash=1

# Fast boot
boot_delay=0
EOF
            ;;
        *)
            log_error "Unknown target: $target (expected rpi3 or rpi4)"
            exit 1
            ;;
    esac

    cat > "$image_dir/boot/cmdline.txt" <<'EOF'
console=serial0,115200 console=tty1 root=/dev/mmcblk0p2 rootfstype=ext4 elevator=noop fsck.repair=yes rootwait quiet init=/sbin/init
EOF

    local kernel_elf=""
    if [ -f "$PROJECT_BUILD_DIR/$target/home-kernel.elf" ]; then
        kernel_elf="$PROJECT_BUILD_DIR/$target/home-kernel.elf"
    elif [ -f "$PROJECT_BUILD_DIR/arm64/home-kernel.elf" ]; then
        kernel_elf="$PROJECT_BUILD_DIR/arm64/home-kernel.elf"
    else
        log_error "Kernel ELF not found in $PROJECT_BUILD_DIR/$target or $PROJECT_BUILD_DIR/arm64; build the kernel first."
        exit 1
    fi

    log_info "Converting kernel ELF to flat binary image..."
    if command -v aarch64-linux-gnu-objcopy >/dev/null 2>&1; then
        aarch64-linux-gnu-objcopy -O binary "$kernel_elf" "$image_dir/boot/home-kernel.img"
    elif command -v llvm-objcopy >/dev/null 2>&1; then
        llvm-objcopy -O binary "$kernel_elf" "$image_dir/boot/home-kernel.img"
    elif command -v objcopy >/dev/null 2>&1; then
        objcopy -O binary "$kernel_elf" "$image_dir/boot/home-kernel.img"
    elif command -v zig >/dev/null 2>&1; then
        zig objcopy -O binary "$kernel_elf" "$image_dir/boot/home-kernel.img"
    else
        log_error "No objcopy tool found to convert $kernel_elf to flat binary"
        exit 1
    fi

    if [ -f "$PROJECT_BUILD_DIR/initramfs.img" ]; then
        log_info "Copying initramfs..."
        cp "$PROJECT_BUILD_DIR/initramfs.img" "$image_dir/boot/"
    fi

    log_info "Creating root partition contents..."
    mkdir -p "$image_dir/root"/{bin,sbin,lib,lib64,usr/{bin,sbin,lib},etc,var/{log,run,tmp},home,root,tmp,proc,sys,dev,mnt}

    cat > "$image_dir/root/sbin/init" <<'EOF'
#!/bin/sh
# HomeOS init

# Mount essential filesystems
mount -t proc none /proc
mount -t sysfs none /sys
mount -t devtmpfs none /dev 2>/dev/null || true

# Set hostname
hostname home-os

# Print boot message
clear
echo ""
echo "  _   _                       ___  ____  "
echo " | | | | ___  _ __ ___   ___ / _ \/ ___| "
echo " | |_| |/ _ \| '_ \` _ \ / _ \ | | \___ \ "
echo " |  _  | (_) | | | | | |  __/ |_| |___) |"
echo " |_| |_|\___/|_| |_| |_|\___|\___/|____/ "
echo ""
echo "Welcome to HomeOS on Raspberry Pi"
echo ""

# Start shell
exec /bin/sh
EOF
    chmod +x "$image_dir/root/sbin/init"

    cat > "$image_dir/root/etc/passwd" <<'EOF'
root:x:0:0:root:/root:/bin/sh
EOF
    cat > "$image_dir/root/etc/group" <<'EOF'
root:x:0:
EOF
    cat > "$image_dir/root/etc/hostname" <<'EOF'
home-os
EOF
    cat > "$image_dir/root/etc/fstab" <<'EOF'
# HomeOS fstab
/dev/mmcblk0p1  /boot   vfat    defaults,noatime    0   2
/dev/mmcblk0p2  /       ext4    defaults,noatime    0   1
proc            /proc   proc    defaults            0   0
sysfs           /sys    sysfs   defaults            0   0
devtmpfs        /dev    devtmpfs defaults           0   0
tmpfs           /tmp    tmpfs   defaults,size=64M   0   0
EOF

    log_info "Calculating sizes..."
    local boot_kb root_kb
    boot_kb=$(du -sk "$image_dir/boot" | cut -f1)
    root_kb=$(du -sk "$image_dir/root" | cut -f1)
    echo "  Boot partition contents: ${boot_kb} KB"
    echo "  Root partition contents: ${root_kb} KB"

    local image_file="$PROJECT_BUILD_DIR/home-os-${target}.img"

    if command -v dd >/dev/null 2>&1 \
        && command -v sfdisk >/dev/null 2>&1 \
        && command -v mkfs.vfat >/dev/null 2>&1 \
        && command -v mcopy >/dev/null 2>&1 \
        && command -v mke2fs >/dev/null 2>&1; then
        log_info "Creating partitioned FAT32 + ext4 disk image..."
        local image_mb boot_mb root_mb
        case "$image_size" in
            *G) image_mb=$(( ${image_size%G} * 1024 )) ;;
            *M) image_mb=${image_size%M} ;;
            *)  image_mb=2048 ;;
        esac
        case "$boot_size" in
            *G) boot_mb=$(( ${boot_size%G} * 1024 )) ;;
            *M) boot_mb=${boot_size%M} ;;
            *)  boot_mb=256 ;;
        esac
        local start_mb=4
        root_mb=$(( image_mb - boot_mb - start_mb ))
        if [ "$root_mb" -lt 64 ]; then
            log_error "Image size ($image_size) too small for boot partition ($boot_size)"
            exit 1
        fi

        local boot_img="$image_dir/boot.fat32"
        local root_img="$image_dir/root.ext4"

        dd if=/dev/zero of="$boot_img" bs=1M count="$boot_mb" status=none
        mkfs.vfat -F 32 -n HOMEBOOT "$boot_img" >/dev/null
        mcopy -s -i "$boot_img" "$image_dir/boot/"* ::/

        dd if=/dev/zero of="$root_img" bs=1M count="$root_mb" status=none
        mke2fs -q -t ext4 -L HOMEROOT -d "$image_dir/root" "$root_img"

        dd if=/dev/zero of="$image_file" bs=1M count="$image_mb" status=none
        sfdisk --quiet "$image_file" <<SFEOF
label: dos
unit: sectors
start=$(( start_mb * 2048 )), size=$(( boot_mb * 2048 )), type=c, bootable
start=$(( (start_mb + boot_mb) * 2048 )), size=$(( root_mb * 2048 )), type=83
SFEOF
        dd if="$boot_img" of="$image_file" bs=1M seek="$start_mb" conv=notrunc status=none
        dd if="$root_img" of="$image_file" bs=1M seek=$(( start_mb + boot_mb )) conv=notrunc status=none
        rm -f "$boot_img" "$root_img"

        log_success "Created partitioned disk image: $image_file"
        log_info "Image size: $image_size"
        echo ""
        log_info "To write to SD card:"
        echo "  sudo dd if=$image_file of=/dev/sdX bs=4M status=progress conv=fsync"
        echo ""
        log_warn "Replace /dev/sdX with your actual SD card device!"
    else
        log_warn "Partitioned disk image tools (sfdisk, mkfs.vfat, mcopy, mke2fs) not available; skipping raw .img generation"
        log_info "Use the boot/root tarballs below to populate a FAT32 + ext4 SD card."
    fi

    log_info "Creating filesystem tarballs..."
    ( cd "$image_dir" && tar -czf "$PROJECT_BUILD_DIR/home-os-${target}-boot.tar.gz" -C boot . )
    ( cd "$image_dir" && tar -czf "$PROJECT_BUILD_DIR/home-os-${target}-root.tar.gz" -C root . )

    local boot_tar root_tar
    boot_tar=$(ls -lh "$PROJECT_BUILD_DIR/home-os-${target}-boot.tar.gz" | awk '{print $5}')
    root_tar=$(ls -lh "$PROJECT_BUILD_DIR/home-os-${target}-root.tar.gz" | awk '{print $5}')

    echo ""
    log_success "Created tarballs:"
    echo "  Boot: $PROJECT_BUILD_DIR/home-os-${target}-boot.tar.gz ($boot_tar)"
    echo "  Root: $PROJECT_BUILD_DIR/home-os-${target}-root.tar.gz ($root_tar)"

    echo ""
    echo "======================================================"
    echo "  Pi Image Build Complete!"
    echo "======================================================"
    echo ""
    echo "Target: $target"
    echo "Profile: $profile"
}

# ---------------------------------------------------------------------------
# Subcommand: pi3-minimal
# Replaces: scripts/build-pi3-minimal.sh
# ---------------------------------------------------------------------------
cmd_pi3_minimal() {
    local build_type="release"
    local create_image=0
    local dry_run=0

    while [ $# -gt 0 ]; do
        case "$1" in
            --release) build_type="release" ;;
            --debug)   build_type="debug" ;;
            --image)   create_image=1 ;;
            --dry-run) dry_run=1 ;;
            --help|-h)
                echo "Usage: ./scripts/build.sh pi3-minimal [options]"
                echo "  --release    Release build (default)"
                echo "  --debug      Debug build"
                echo "  --image      Create SD card image"
                echo "  --dry-run    Show what would be done"
                return 0
                ;;
            *)
                log_error "Unknown option: $1"
                exit 1
                ;;
        esac
        shift
    done

    local build_dir="$PROJECT_BUILD_DIR/pi3-minimal"
    local profile_file="$REPO_ROOT/kernel/profiles/pi3-minimal.config"

    local kernel_budget_mb=64
    local total_budget_mb=96

    echo "╔══════════════════════════════════════════════════════════════╗"
    echo "║     home-os Pi 3 B+ Minimal Image Builder                    ║"
    echo "║     Target: 1GB RAM, <64MB kernel, <5s boot                  ║"
    echo "╚══════════════════════════════════════════════════════════════╝"
    echo ""
    echo "Build type:   $build_type"
    [ $create_image -eq 1 ] && echo "Create image: yes" || echo "Create image: no"
    echo "Profile:      $profile_file"
    echo ""

    log_info "[1/7] Validating build profile..."
    if [ ! -f "$profile_file" ]; then
        log_error "Profile not found: $profile_file"
        exit 1
    fi

    check_profile_setting() {
        local setting="$1"
        local expected="$2"
        if grep -q "^$setting = $expected" "$profile_file" 2>/dev/null; then
            log_success "$setting = $expected"
        else
            log_warn "$setting not set to $expected"
        fi
    }

    check_profile_setting "enable_gui_apps" "false"
    check_profile_setting "enable_tls" "false"
    check_profile_setting "enable_gpu" "false"
    check_profile_setting "enable_smp" "true"
    check_profile_setting "max_processes" "64"

    log_info "[2/7] Calculating minimal module set..."
    local driver_count
    driver_count=$(grep -c "^enable_.*= true" "$profile_file" 2>/dev/null || true)
    driver_count="${driver_count:-0}"
    echo "  Enabled drivers: $driver_count"
    echo "  Estimated kernel size: ~2MB (placeholder)"

    log_info "[3/7] Setting up build directory..."
    if [ $dry_run -eq 0 ]; then
        mkdir -p "$build_dir"/{boot,root,modules}
        log_success "Created: $build_dir"
    else
        log_warn "[dry-run] Would create: $build_dir"
    fi

    log_info "[4/7] Generating minimal kernel configuration..."
    local kernel_config="$build_dir/kernel.config"
    if [ $dry_run -eq 0 ]; then
        cat > "$kernel_config" <<'EOF'
# home-os Pi 3 B+ Minimal Kernel Configuration
# Auto-generated from pi3-minimal.config

# Core
CONFIG_ARM64=y
CONFIG_BCM2837=y
CONFIG_SMP=y
CONFIG_NR_CPUS=4

# Memory
CONFIG_MEMORY_BUDGET_MB=64
CONFIG_HEAP_SIZE_MB=8
CONFIG_PAGE_CACHE_MB=24
CONFIG_MAX_PROCESSES=64
CONFIG_STACK_SIZE_KB=256

# Filesystem
CONFIG_VFS=y
CONFIG_HOMEFS=y
CONFIG_DEVFS=y
CONFIG_PROCFS=y
CONFIG_SYSFS=y
CONFIG_BUFFER_CACHE_ENTRIES=256

# Networking (minimal)
CONFIG_NET=y
CONFIG_TCP=y
CONFIG_UDP=y
CONFIG_ICMP=y
CONFIG_DHCP=y
CONFIG_DNS=y
CONFIG_HTTP=y
# CONFIG_TLS is not set
# CONFIG_WEBSOCKET is not set
# CONFIG_NFS is not set
# CONFIG_SMB is not set
CONFIG_MAX_SOCKETS=64

# Drivers
CONFIG_SERIAL=y
CONFIG_GPIO=y
CONFIG_I2C=y
CONFIG_SPI=y
CONFIG_PWM=y
CONFIG_SDMMC=y
CONFIG_BCM_EMMC=y
CONFIG_FRAMEBUFFER=y
CONFIG_FB_CONSOLE=y
CONFIG_USB=y
CONFIG_EHCI=y
CONFIG_USB_HUB=y
CONFIG_ETHERNET=y
CONFIG_WIFI=y
CONFIG_CYW43455=y
CONFIG_BLUETOOTH=y
CONFIG_HWMON=y
CONFIG_THERMAL=y
CONFIG_KEYBOARD=y
CONFIG_MOUSE=y
# CONFIG_GPU is not set
# CONFIG_AUDIO is not set
# CONFIG_CAMERA is not set
# CONFIG_NVME is not set

# Security
CONFIG_CAPABILITIES=y
CONFIG_SECCOMP=y
CONFIG_ASLR=y
CONFIG_WX_ENFORCEMENT=y
# CONFIG_AUDIT is not set

# Boot
CONFIG_PARALLEL_INIT=y
CONFIG_LAZY_MODULES=y
CONFIG_BOOT_PROFILE=headless

# Debug (minimal)
CONFIG_SERIAL_CONSOLE=y
CONFIG_PANIC_DEBUG=y
# CONFIG_KERNEL_SYMBOLS is not set
# CONFIG_GDB_STUB is not set
# CONFIG_PROFILER is not set

# GUI (disabled)
# CONFIG_CRAFT is not set
# CONFIG_COMPOSITOR is not set

# Build
CONFIG_OPTIMIZE_SIZE=y
CONFIG_STRIP=y
CONFIG_COMPRESS_LZ4=y
EOF
        log_success "Generated: $kernel_config"
    else
        log_warn "[dry-run] Would generate: $kernel_config"
    fi

    log_info "[5/7] Creating minimal initramfs..."
    local initramfs_dir="$build_dir/initramfs"
    if [ $dry_run -eq 0 ]; then
        mkdir -p "$initramfs_dir"/{bin,sbin,etc,dev,proc,sys,tmp,var,home,root}
        cat > "$initramfs_dir/init" <<'INIT'
#!/bin/sh
# home-os Pi 3 Minimal Init

echo "home-os Pi 3 Minimal starting..."

# Mount essential filesystems
mount -t proc proc /proc
mount -t sysfs sysfs /sys
mount -t devtmpfs devtmpfs /dev

# Set hostname
hostname pi3-homeos

# Setup network (minimal)
ifconfig lo up
ifconfig eth0 up
udhcpc -i eth0 -s /etc/udhcpc.script -q &

# Start shell
echo "Minimal boot complete."
exec /bin/sh
INIT
        chmod +x "$initramfs_dir/init"

        cat > "$initramfs_dir/etc/udhcpc.script" <<'DHCP'
#!/bin/sh
case "$1" in
    bound|renew)
        ifconfig "$interface" "$ip" netmask "$subnet"
        if [ -n "$router" ]; then
            for gw in $router; do
                route add default gw "$gw"
                break
            done
        fi
        if [ -n "$dns" ]; then
            : > /etc/resolv.conf
            for ns in $dns; do
                printf 'nameserver %s\n' "$ns" >> /etc/resolv.conf
            done
        fi
        ;;
esac
DHCP
        chmod +x "$initramfs_dir/etc/udhcpc.script"

        log_success "Created initramfs in: $initramfs_dir"
    else
        log_warn "[dry-run] Would create initramfs in: $initramfs_dir"
    fi

    log_info "[6/7] Generating Pi 3 boot configuration..."
    local boot_dir="$build_dir/boot"
    if [ $dry_run -eq 0 ]; then
        cat > "$boot_dir/config.txt" <<'CONFIG'
# home-os Pi 3 B+ Minimal Boot Configuration

# Hardware
arm_64bit=1
kernel=home-kernel.img
kernel_address=0x80000

# Memory (minimize GPU allocation)
gpu_mem=16
disable_overscan=1

# Boot optimization
boot_delay=0
disable_splash=1
force_turbo=0

# UART console (essential for debugging)
enable_uart=1
dtparam=uart0=on

# Disable unused hardware
dtparam=audio=off
camera_auto_detect=0
display_auto_detect=0

# Network (onboard WiFi/Ethernet)
dtparam=eth0=on

# GPIO (minimal)
dtparam=i2c_arm=on
dtparam=spi=on

# Power optimization
over_voltage=0
arm_freq=1200
CONFIG

        cat > "$boot_dir/cmdline.txt" <<'CMDLINE'
console=serial0,115200 root=/dev/mmcblk0p2 rootfstype=ext4 rootwait quiet loglevel=3 init=/init
CMDLINE

        log_success "Generated: $boot_dir/config.txt"
        log_success "Generated: $boot_dir/cmdline.txt"
    else
        log_warn "[dry-run] Would generate boot configuration"
    fi

    log_info "[7/7] Build summary..."
    echo ""
    echo "═══════════════════════════════════════════════════════════════"
    echo "                    BUILD SUMMARY"
    echo "═══════════════════════════════════════════════════════════════"
    echo ""
    echo "  Target:           Raspberry Pi 3 Model B+ (1GB RAM)"
    echo "  Build Type:       $build_type"
    echo "  Output Dir:       $build_dir"
    echo ""
    echo "  Memory Budget:"
    echo "    Kernel:         <${kernel_budget_mb}MB"
    echo "    Total:          <${total_budget_mb}MB (headless)"
    echo ""
    echo "  Boot Target:      <5 seconds to shell"
    echo ""

    if [ $create_image -eq 1 ]; then
        if [ $dry_run -eq 0 ]; then
            log_error "Pi 3 SD card image creation is not yet implemented (refusing to emit an all-zero unbootable image)."
            log_error "Use './scripts/build.sh rpi5 --profile=serial' for supported Raspberry Pi bring-up."
            exit 1
        else
            log_warn "[dry-run] Pi 3 SD card image creation is not yet implemented (would exit 1 without --dry-run)."
        fi
    fi

    echo ""
    log_success "Pi 3 minimal configuration generated in: $build_dir"
    echo ""
    echo "Next steps:"
    echo "  - For supported ARM64 / Pi bring-up: ./scripts/build.sh rpi5 --profile=serial"
    echo "  - For QEMU ARM64 verification:       ./scripts/boot-gate-aarch64.sh"
}

# ---------------------------------------------------------------------------
# Subcommand: legacy-boot (MBR + Stage 2 BIOS bootloader)
# Replaces: scripts/build-legacy-boot.sh
# ---------------------------------------------------------------------------
cmd_legacy_boot() {
    local clean=0
    local verbose=0

    while [ $# -gt 0 ]; do
        case "$1" in
            --clean)        clean=1 ;;
            --verbose|-v)   verbose=1 ;;
            --help|-h)
                echo "Usage: ./scripts/build.sh legacy-boot [--clean] [--verbose]"
                return 0
                ;;
            *)
                log_error "Unknown option: $1"
                exit 1
                ;;
        esac
        shift
    done

    local boot_dir="$REPO_ROOT/kernel/src/boot"
    local build_dir="$PROJECT_BUILD_DIR/legacy-boot"
    local kernel_bin="$PROJECT_BUILD_DIR/kernel.bin"

    if [ $clean -eq 1 ]; then
        log_info "Cleaning build directory..."
        rm -rf "$build_dir"
    fi

    mkdir -p "$build_dir"

    echo "========================================"
    echo "home-os Legacy BIOS Bootloader Build"
    echo "========================================"
    echo ""

    log_info "Checking build tools..."
    require_tool as
    require_tool ld
    require_tool dd
    require_tool objcopy
    require_tool xxd
    log_success "Build tools available"

    log_info "Building MBR boot sector..."
    if [ $verbose -eq 1 ]; then
        as --32 -o "$build_dir/mbr.o" "$boot_dir/mbr.s"
    else
        as --32 -o "$build_dir/mbr.o" "$boot_dir/mbr.s" 2>/dev/null
    fi
    ld -m elf_i386 -T "$boot_dir/mbr.ld" -o "$build_dir/mbr.elf" "$build_dir/mbr.o"
    objcopy -O binary "$build_dir/mbr.elf" "$build_dir/mbr.bin"

    local mbr_size
    mbr_size=$(wc -c < "$build_dir/mbr.bin")
    if [ "$mbr_size" -ne 512 ]; then
        log_error "MBR is $mbr_size bytes (expected 512)"
        exit 1
    fi

    local signature
    signature=$(xxd -s 510 -l 2 -p "$build_dir/mbr.bin")
    if [ "$signature" != "55aa" ]; then
        log_error "Invalid boot signature: $signature (expected 55aa)"
        exit 1
    fi
    log_success "MBR built (512 bytes)"

    log_info "Building Stage 2 bootloader..."
    if [ $verbose -eq 1 ]; then
        as --32 -o "$build_dir/stage2.o" "$boot_dir/stage2.s"
    else
        as --32 -o "$build_dir/stage2.o" "$boot_dir/stage2.s" 2>/dev/null
    fi
    ld -m elf_i386 -T "$boot_dir/stage2.ld" -o "$build_dir/stage2.elf" "$build_dir/stage2.o"
    objcopy -O binary "$build_dir/stage2.elf" "$build_dir/stage2.bin"

    local stage2_size stage2_sectors stage2_padded
    stage2_size=$(wc -c < "$build_dir/stage2.bin")
    log_success "Stage 2 built ($stage2_size bytes)"

    stage2_sectors=$(( (stage2_size + 511) / 512 ))
    stage2_padded=$(( stage2_sectors * 512 ))

    dd if=/dev/zero of="$build_dir/stage2_padded.bin" bs=512 count="$stage2_sectors" 2>/dev/null
    dd if="$build_dir/stage2.bin" of="$build_dir/stage2_padded.bin" conv=notrunc 2>/dev/null

    log_info "Stage 2 padded to $stage2_sectors sectors ($stage2_padded bytes)"

    log_info "Creating bootable disk image..."

    local kernel_size=0
    if [ -f "$kernel_bin" ]; then
        kernel_size=$(wc -c < "$kernel_bin")
        log_info "Found kernel: $kernel_size bytes"
    fi

    local required_size image_size
    required_size=$(( 512 + stage2_padded + kernel_size ))
    image_size=$(( ((required_size / 1048576) + 1) * 1048576 ))
    if [ $image_size -lt 1474560 ]; then
        image_size=1474560
    fi

    log_info "Image size: $image_size bytes"

    if command -v truncate >/dev/null 2>&1; then
        rm -f "$build_dir/home-os-legacy.img"
        truncate -s "$image_size" "$build_dir/home-os-legacy.img"
    else
        dd if=/dev/zero of="$build_dir/home-os-legacy.img" bs=512 count="$(( image_size / 512 ))" 2>/dev/null
    fi
    dd if="$build_dir/mbr.bin" of="$build_dir/home-os-legacy.img" bs=512 conv=notrunc 2>/dev/null
    dd if="$build_dir/stage2_padded.bin" of="$build_dir/home-os-legacy.img" bs=512 seek=1 conv=notrunc 2>/dev/null

    local kernel_sector
    kernel_sector=$(( 1 + stage2_sectors ))
    if [ -f "$kernel_bin" ]; then
        dd if="$kernel_bin" of="$build_dir/home-os-legacy.img" bs=512 seek=$kernel_sector conv=notrunc 2>/dev/null
        log_success "Kernel written at sector $kernel_sector"
    else
        log_info "No kernel found at $kernel_bin - creating bootloader-only image"
    fi

    log_success "Disk image created: $build_dir/home-os-legacy.img"

    ln -sf "$build_dir/home-os-legacy.img" "$PROJECT_BUILD_DIR/home-os-legacy.img"

    echo ""
    echo "========================================"
    echo "Build Complete!"
    echo "========================================"
    echo ""
    echo "Output files:"
    echo "  MBR:        $build_dir/mbr.bin (512 bytes)"
    echo "  Stage 2:    $build_dir/stage2.bin ($stage2_size bytes)"
    echo "  Disk image: $build_dir/home-os-legacy.img"
    echo ""
    echo "To test with QEMU:"
    echo "  qemu-system-x86_64 -drive file=$build_dir/home-os-legacy.img,format=raw"
    echo ""
    echo "To write to USB drive (DANGEROUS - double-check device!):"
    echo "  sudo dd if=$build_dir/home-os-legacy.img of=/dev/sdX bs=4M status=progress"
}

# ---------------------------------------------------------------------------
# Subcommand: initramfs (cpio archive for fast boot)
# Replaces: scripts/build-initramfs.sh
# ---------------------------------------------------------------------------
cmd_initramfs() {
    local profile="desktop"
    local target="x86-64"
    local compress="lz4"
    local strip_symbols=true
    local include_modules=true

    while [ $# -gt 0 ]; do
        case "$1" in
            --profile=*)   profile="${1#*=}" ;;
            --target=*)    target="${1#*=}" ;;
            --compress=*)  compress="${1#*=}" ;;
            --no-strip)    strip_symbols=false ;;
            --no-modules)  include_modules=false ;;
            --help|-h)
                echo "Usage: ./scripts/build.sh initramfs [options]"
                echo "  --profile=NAME   minimal | server | desktop | pi"
                echo "  --target=ARCH    x86-64 | rpi3 | rpi4 | rpi5"
                echo "  --compress=TYPE  none | gzip | lz4 | xz"
                echo "  --no-strip       Don't strip debug symbols"
                echo "  --no-modules     Don't include kernel modules"
                return 0
                ;;
            *)
                log_warn "Unknown option: $1"
                ;;
        esac
        shift
    done

    local build_dir="$PROJECT_BUILD_DIR/initramfs"

    echo ""
    echo "======================================================"
    echo "  HomeOS Initramfs Builder"
    echo "======================================================"
    echo ""
    log_info "Profile: $profile"
    log_info "Target: $target"
    log_info "Compression: $compress"
    log_info "Strip symbols: $strip_symbols"
    log_info "Include modules: $include_modules"
    echo ""

    log_info "Creating initramfs structure..."
    rm -rf "$build_dir"
    mkdir -p "$build_dir"/{bin,sbin,lib,dev,proc,sys,etc,tmp,var/run}
    mkdir -p "$build_dir/lib/modules" "$build_dir/lib/firmware"
    # Leave /dev empty for devtmpfs/mknod at boot (never touch regular files under /dev)

    log_info "Creating init script..."
    case "$profile" in
        minimal)
            cat > "$build_dir/init" <<'INITEOF'
#!/bin/sh
# Minimal init - just mount filesystems and exec real init

# Mount essential filesystems
mount -t proc none /proc
mount -t sysfs none /sys
mount -t devtmpfs none /dev 2>/dev/null || true

# Print boot message
echo "HomeOS minimal init"

# Try to find and mount root filesystem
ROOT_DEV=""
for dev in /dev/mmcblk0p2 /dev/sda2 /dev/vda2; do
    if [ -b "$dev" ]; then
        ROOT_DEV="$dev"
        break
    fi
done

if [ -n "$ROOT_DEV" ]; then
    mkdir -p /newroot
    mount -t ext4 "$ROOT_DEV" /newroot

    # Switch root
    exec switch_root /newroot /sbin/init
else
    echo "No root device found, dropping to shell"
    exec /bin/sh
fi
INITEOF
            ;;
        server|desktop)
            cat > "$build_dir/init" <<'INITEOF'
#!/bin/sh
# Standard init - with module loading and device detection

# Mount essential filesystems
mount -t proc none /proc
mount -t sysfs none /sys
mount -t devtmpfs none /dev 2>/dev/null || mknod /dev/console c 5 1

# Set up kernel parameters
echo "0" > /proc/sys/kernel/printk 2>/dev/null || true

# Print boot message
echo ""
echo "HomeOS init starting..."
echo ""

# Load essential modules
if [ -d /lib/modules ]; then
    for mod in /lib/modules/*.ko; do
        if [ -f "$mod" ]; then
            insmod "$mod" 2>/dev/null || true
        fi
    done
fi

# Wait for devices to settle
sleep 1

# Detect root filesystem
ROOT_DEV=""
CMDLINE=$(cat /proc/cmdline)

# Check for root= parameter
for param in $CMDLINE; do
    case "$param" in
        root=*)
            ROOT_DEV="${param#root=}"
            ;;
    esac
done

# Auto-detect if not specified
if [ -z "$ROOT_DEV" ]; then
    for dev in /dev/mmcblk0p2 /dev/sda2 /dev/vda2 /dev/nvme0n1p2; do
        if [ -b "$dev" ]; then
            ROOT_DEV="$dev"
            break
        fi
    done
fi

echo "Root device: $ROOT_DEV"

if [ -n "$ROOT_DEV" ]; then
    mkdir -p /newroot

    # Try different filesystem types
    for fs in ext4 ext2 fat32 btrfs; do
        if mount -t "$fs" "$ROOT_DEV" /newroot 2>/dev/null; then
            echo "Mounted root as $fs"
            break
        fi
    done

    if [ -f /newroot/sbin/init ]; then
        # Unmount initramfs filesystems
        umount /proc 2>/dev/null || true
        umount /sys 2>/dev/null || true

        # Switch to real root
        exec switch_root /newroot /sbin/init
    else
        echo "No init found on root filesystem"
    fi
fi

echo "Failed to boot, dropping to emergency shell"
exec /bin/sh
INITEOF
            ;;
        pi)
            cat > "$build_dir/init" <<'INITEOF'
#!/bin/sh
# Raspberry Pi optimized init

# Mount essential filesystems
mount -t proc none /proc
mount -t sysfs none /sys
mount -t devtmpfs none /dev 2>/dev/null || true

echo "HomeOS Pi init"

# Wait for SD card to be ready
sleep 0.5

# Load Pi-specific modules
for mod in mmc_block sdhci_iproc; do
    modprobe "$mod" 2>/dev/null || true
done

# Mount root (always mmcblk0p2 on Pi)
ROOT_DEV="/dev/mmcblk0p2"
if [ -b "$ROOT_DEV" ]; then
    mkdir -p /newroot
    mount -t ext4 "$ROOT_DEV" /newroot
    exec switch_root /newroot /sbin/init
else
    echo "SD card not found"
    exec /bin/sh
fi
INITEOF
            ;;
        *)
            log_error "Unknown profile: $profile"
            exit 1
            ;;
    esac
    chmod +x "$build_dir/init"

    log_info "Adding utilities..."
    if [ -x "$PROJECT_BUILD_DIR/userland/bin/sh" ]; then
        cp "$PROJECT_BUILD_DIR/userland/bin/sh" "$build_dir/bin/sh"
    elif command -v busybox >/dev/null 2>&1; then
        cp "$(command -v busybox)" "$build_dir/bin/busybox"
        chmod +x "$build_dir/bin/busybox"
        ln -sf busybox "$build_dir/bin/sh"
    else
        log_error "No shell binary found (expected $PROJECT_BUILD_DIR/userland/bin/sh or busybox in PATH)"
        exit 1
    fi

    if [ -x "$build_dir/bin/busybox" ]; then
        ln -sf ../bin/busybox "$build_dir/sbin/switch_root"
    elif command -v switch_root >/dev/null 2>&1; then
        cp "$(command -v switch_root)" "$build_dir/sbin/switch_root"
        chmod +x "$build_dir/sbin/switch_root"
    else
        log_error "No real switch_root binary found (install busybox or util-linux switch_root)"
        exit 1
    fi

    if [ "$include_modules" = true ]; then
        log_info "Including kernel modules..."
        local modules_src="$REPO_ROOT/kernel/modules"
        local modules
        case "$profile" in
            minimal) modules="virtio virtio_blk virtio_net" ;;
            server)  modules="virtio virtio_blk virtio_net ahci nvme e1000" ;;
            desktop) modules="virtio virtio_blk virtio_net ahci nvme e1000 usb_storage hid" ;;
            pi)      modules="mmc_block sdhci bcm2835_sdhost dwc2 usb_storage" ;;
        esac

        local mod
        for mod in $modules; do
            if [ -f "$modules_src/$mod.ko" ]; then
                if [ "$strip_symbols" = true ]; then
                    strip --strip-debug "$modules_src/$mod.ko" -o "$build_dir/lib/modules/$mod.ko"
                else
                    cp "$modules_src/$mod.ko" "$build_dir/lib/modules/"
                fi
            fi
        done
    fi

    log_info "Creating configuration files..."
    cat > "$build_dir/etc/fstab" <<'EOF'
# HomeOS initramfs fstab
proc      /proc     proc    defaults    0 0
sysfs     /sys      sysfs   defaults    0 0
devtmpfs  /dev      devtmpfs defaults   0 0
EOF

    log_info "Creating cpio archive..."
    mkdir -p "$PROJECT_BUILD_DIR"
    ( cd "$build_dir" && find . -print | LC_ALL=C sort | cpio -o -H newc -R 0:0 > "$PROJECT_BUILD_DIR/initramfs.cpio" )

    log_info "Compressing initramfs..."
    case "$compress" in
        none)
            mv "$PROJECT_BUILD_DIR/initramfs.cpio" "$PROJECT_BUILD_DIR/initramfs.img"
            ;;
        gzip)
            gzip -9 -c "$PROJECT_BUILD_DIR/initramfs.cpio" > "$PROJECT_BUILD_DIR/initramfs.img"
            ;;
        lz4)
            if command -v lz4 >/dev/null 2>&1; then
                lz4 -9 -c "$PROJECT_BUILD_DIR/initramfs.cpio" > "$PROJECT_BUILD_DIR/initramfs.img"
            else
                log_warn "lz4 not found, falling back to gzip"
                gzip -9 -c "$PROJECT_BUILD_DIR/initramfs.cpio" > "$PROJECT_BUILD_DIR/initramfs.img"
            fi
            ;;
        xz)
            xz -9 -c "$PROJECT_BUILD_DIR/initramfs.cpio" > "$PROJECT_BUILD_DIR/initramfs.img"
            ;;
        *)
            log_error "Unknown compression: $compress"
            exit 1
            ;;
    esac

    rm -f "$PROJECT_BUILD_DIR/initramfs.cpio"

    local size_bytes size_kb
    size_bytes=$(stat -f%z "$PROJECT_BUILD_DIR/initramfs.img" 2>/dev/null \
        || stat -c%s "$PROJECT_BUILD_DIR/initramfs.img" 2>/dev/null \
        || echo "0")
    size_kb=$(( size_bytes / 1024 ))

    echo ""
    log_success "Initramfs created: $PROJECT_BUILD_DIR/initramfs.img"
    log_success "Size: ${size_kb} KB"
    echo ""

    local target_kb
    case "$profile" in
        minimal) target_kb=512 ;;
        server)  target_kb=2048 ;;
        desktop) target_kb=4096 ;;
        pi)      target_kb=1024 ;;
    esac

    if [ "$size_kb" -le "$target_kb" ]; then
        log_success "Within target size (${target_kb} KB)"
    else
        log_warn "Exceeds target size (${target_kb} KB) by $((size_kb - target_kb)) KB"
    fi
}

# ---------------------------------------------------------------------------
# Subcommand: all (build the target's complete declared module set)
# ---------------------------------------------------------------------------
cmd_all() {
    local target="${1:-x86_64}"
    if [ "$#" -gt 2 ] || { [ "$#" -eq 2 ] && [ "$2" != Release ]; }; then
        log_error "Usage: ./scripts/build.sh all [x86_64|arm64] [Release]. Debug builds are unavailable."
        return 2
    fi
    case "$target" in
        x86_64)
            require_home_compiler
            require_zig
            local output="$PROJECT_BUILD_DIR/all/x86_64"
            mkdir -p "$output"
            HOME_COMPILER="$HOME_COMPILER" ZIG="$ZIG" BUILD_OUT="$output/home-kernel.bin" \
                "$SCRIPT_DIR/boot-gate.sh" --build-only
            ;;
        arm64)
            cmd_rpi5 --profile=serial
            ;;
        *)
            log_error "Unknown all target: $target (expected x86_64 or arm64)"
            return 2
            ;;
    esac
}

# ---------------------------------------------------------------------------
# Subcommand: unified (multi-target unified build with profiles)
# Replaces: scripts/build-unified.sh
# ---------------------------------------------------------------------------

# Auto-detect Home compiler for the unified path; honors HOME_COMPILER if set.
unified_resolve_home_compiler() {
    if resolve_home_compiler "$REPO_ROOT" 2>/dev/null; then
        echo "$HOME_COMPILER"
        return
    fi
    if [ -n "${HOME_COMPILER_PATH:-}" ] && [ -f "$HOME_COMPILER_PATH" ] && [ -x "$HOME_COMPILER_PATH" ]; then
        echo "$HOME_COMPILER_PATH"
        return
    fi
    echo "${HOME_COMPILER:-$HOME_REPO/zig-out/bin/home}"
}

unified_print_usage() {
    cat <<EOF
Usage: ./scripts/build.sh unified [target] [options]

Targets:
  x86-64    Build for x86-64 (default)
  arm64     Build the ARM64 Raspberry Pi 5 serial profile
  rpi3      Build for Raspberry Pi 3
  rpi4      Build for Raspberry Pi 4
  rpi5      Build for Raspberry Pi 5
  all       Build all targets
  clean     Clean build artifacts

Options:
  --release          Build with optimizations
  --debug            Build with debug symbols (default)
  --iso              Create bootable ISO (x86-64 only)
  --run              Run in QEMU after build
  --test             Run tests after build
  --target=TARGET    Same as positional target (alias for compatibility)
  --profile=NAME     Use build profile
  --list-profiles    List available build profiles
  --help             Show this help

Build profiles:
  minimal-headless   32MB kernel, IoT/embedded, no GUI
  server             48MB kernel, full networking, containers, no GUI
  pi-optimized       24MB kernel, optimized for Raspberry Pi with GUI
  desktop            64MB kernel, full desktop experience (default)
  serial             Raspberry Pi 5 debug UART bring-up
EOF
}

cmd_unified() {
    local home_compiler
    home_compiler="$(unified_resolve_home_compiler)"

    local unified_build_dir="$PROJECT_BUILD_DIR"
    local target="x86-64"
    local optimize="Debug"
    local optimize_set=false
    local create_iso=false
    local run_qemu=false
    local run_tests=false
    local profile_option=""
    local profile_dir="$KERNEL_DIR/profiles"

    unified_load_profile() {
        local profile_name="$1"
        if [[ ! "$profile_name" =~ ^[A-Za-z0-9._-]+$ ]]; then
            log_error "Invalid profile name '$profile_name': only [A-Za-z0-9._-] allowed"
            exit 1
        fi
        local profile_file="$profile_dir/${profile_name}.config"
        if [ -f "$profile_file" ]; then
            log_info "Loading profile: $profile_name"
            # Parse KEY=VALUE and INI-style `key = value` safely without executing shell code.
            local raw_line key val
            while IFS= read -r raw_line || [ -n "$raw_line" ]; do
                raw_line="${raw_line%$'\r'}"
                # Trim leading whitespace
                raw_line="${raw_line#"${raw_line%%[![:space:]]*}"}"
                case "$raw_line" in
                    ""|\#*|\[*\]) continue ;;
                esac
                if [[ "$raw_line" =~ ^([A-Za-z][A-Za-z0-9_]*)[[:space:]]*=[[:space:]]*(.*)$ ]]; then
                    key="${BASH_REMATCH[1]}"
                    val="${BASH_REMATCH[2]}"
                    # Handle quoted values (preserving `#` inside quotes) or strip unquoted inline `#.*`
                    if [[ "$val" =~ ^\"([^\"]*)\"[[:space:]]*(#.*)?$ ]]; then
                        val="${BASH_REMATCH[1]}"
                    elif [[ "$val" =~ ^\'([^\']*)\'[[:space:]]*(#.*)?$ ]]; then
                        val="${BASH_REMATCH[1]}"
                    else
                        val="${val%%#*}"
                        val="${val%"${val##*[![:space:]]}"}"
                    fi
                    # Reject shell metacharacters / command substitution
                    if [[ "$val" =~ [\$\`\;\&\|\<\>] ]]; then
                        log_error "Unsafe value for $key in $profile_file"
                        exit 1
                    fi
                    case "$key" in
                        PROFILE|PROFILE_DESCRIPTION|TARGET_ARCH|OPTIMIZE|TARGET_KERNEL_MB|TARGET_SYSTEM_MB|TARGET_RAM_MB|TARGET_BOOT_MS|FEATURE_*)
                            printf -v "$key" '%s' "$val"
                            ;;
                        name)            PROFILE="$val" ;;
                        description)     PROFILE_DESCRIPTION="$val" ;;
                        target)          TARGET_ARCH="$val" ;;
                        total_budget_mb) TARGET_KERNEL_MB="$val" ;;
                    esac
                fi
            done < "$profile_file"
            log_success "Profile loaded: $profile_name"
            [ -n "${PROFILE_DESCRIPTION:-}" ] && echo "  Description: $PROFILE_DESCRIPTION"
            [ -n "${TARGET_KERNEL_MB:-}"   ] && echo "  Target kernel: ${TARGET_KERNEL_MB}MB"
            [ -n "${TARGET_SYSTEM_MB:-}"   ] && echo "  Target system: ${TARGET_SYSTEM_MB}MB"
            echo ""
        else
            log_warn "Profile '$profile_name' not found at $profile_file"
            log_info "Available profiles:"
            local p
            for p in "$profile_dir"/*.config; do
                [ -f "$p" ] && echo "  - $(basename "$p" .config)"
            done
            echo ""
        fi
    }

    unified_check_deps() {
        log_info "Checking build dependencies..."
        local missing=0
        if ! resolve_zig "$REPO_ROOT" >/dev/null 2>&1; then
            log_error "Zig compiler not found (set ZIG or install zig)"
            echo "  Install with: brew install zig (macOS) or apt install zig (Linux)"
            missing=1
        else
            log_success "Zig compiler: $("$ZIG" version)"
        fi
        if [ -f "$home_compiler" ]; then
            log_success "Home compiler: found at $home_compiler"
        else
            log_error "Home compiler not found at $home_compiler (no Zig fallback — S1)"
            missing=1
        fi
        case "$target" in
            x86-64)
                if [ "$create_iso" = true ]; then
                    if find_grub_mkrescue >/dev/null 2>&1; then
                        log_success "GRUB tools available"
                    else
                        log_warn "grub-mkrescue not found (ISO creation will fail)"
                        echo "  Install with: brew install i686-elf-grub xorriso"
                    fi
                fi
                ;;
            rpi5)
                # rpi5 uses the Home compiler + Zig cross-assembler/linker directly (no GNU cross-GCC required)
                ;;
            arm64|rpi*)
                if command -v aarch64-linux-gnu-gcc >/dev/null 2>&1 \
                   || command -v aarch64-elf-gcc >/dev/null 2>&1; then
                    log_success "ARM64 cross-compiler available"
                else
                    log_error "ARM64 cross-compiler not found"
                    echo "  Install with: brew install aarch64-elf-gcc"
                    missing=1
                fi
                ;;
        esac
        [ $missing -eq 1 ] && exit 1
        echo ""
    }

    unified_prep_dir() {
        local td="$unified_build_dir/$target"
        mkdir -p "$td/obj" "$td/iso/boot/grub"
        echo "$td"
    }

    unified_create_iso() {
        local target_dir="$1"
        log_info "Creating bootable ISO..."
        cp "$target_dir/home-kernel.elf" "$target_dir/iso/boot/"
        cat > "$target_dir/iso/boot/grub/grub.cfg" <<'EOF'
set timeout=3
set default=0

menuentry "HomeOS" {
    multiboot2 /boot/home-kernel.elf
    boot
}

menuentry "HomeOS (Debug Mode)" {
    multiboot2 /boot/home-kernel.elf debug
    boot
}

menuentry "HomeOS (Safe Mode)" {
    multiboot2 /boot/home-kernel.elf safe
    boot
}
EOF
        local grub iso_log
        if ! grub="$(find_grub_mkrescue)"; then
            log_error "grub-mkrescue not found"
            return 1
        fi
        iso_log="$(mktemp)"
        if ! "$grub" -o "$target_dir/home-os.iso" "$target_dir/iso" >"$iso_log" 2>&1; then
            grep -v "warning:" "$iso_log" >&2 || cat "$iso_log" >&2
            rm -f "$iso_log"
            log_error "grub-mkrescue failed to create $target_dir/home-os.iso"
            return 1
        fi
        grep -v "warning:" "$iso_log" || true
        rm -f "$iso_log"
        if [ ! -s "$target_dir/home-os.iso" ]; then
            log_error "ISO file was not created or is empty: $target_dir/home-os.iso"
            return 1
        fi
        log_success "ISO created: $target_dir/home-os.iso"
        ls -lh "$target_dir/home-os.iso"
    }

    unified_build_x86() {
        log_info "Building for x86-64..."
        local target_dir
        target_dir=$(unified_prep_dir)
        cd "$KERNEL_DIR"

        local opt_flag="-O Debug"
        [ "$optimize" = "Release" ] && opt_flag="-O ReleaseSafe"

        local home_entry=""
        if [ -f "src/main.home" ]; then
            home_entry="src/main.home"
        elif [ -f "src/kernel_main.home" ]; then
            home_entry="src/kernel_main.home"
        elif [ -f "src/kernel.home" ]; then
            home_entry="src/kernel.home"
        fi

        if [ -n "$home_entry" ] && [ -f "$home_compiler" ]; then
            log_info "Compiling kernel with Home compiler (entry: $home_entry, opt: $opt_flag)..."
            HOME_COMPILER="$home_compiler" OPT_FLAG="$opt_flag" cmd_standalone
            if [ -f "$BUILD_DIR/home-kernel.elf" ]; then
                cp "$BUILD_DIR/home-kernel.elf" "$target_dir/"
            fi
            if [ -f "$BUILD_DIR/home-kernel.bin" ]; then
                cp "$BUILD_DIR/home-kernel.bin" "$target_dir/"
            fi
        elif [ -n "$home_entry" ]; then
            # No silent stub fallback (MASTER_PLAN Phase 0, stub register S1):
            # a missing compiler is a hard error.
            log_error "Home compiler not found at: $home_compiler"
            log_error "Build it first or set HOME_COMPILER / HOME_REPO."
            exit 1
        elif [ -f "src/kernel.zig" ]; then
            log_error "Found src/kernel.zig but the Zig kernel path was removed."
            log_error "Kernel builds go through the Home compiler."
            exit 1
        else
            log_error "No kernel source found"
            exit 1
        fi

        log_success "Kernel compiled: $target_dir/home-kernel.elf"
        if [ "$create_iso" = true ]; then
            unified_create_iso "$target_dir"
        fi
    }

    unified_build_arm64() {
        log_error "unified arm64 build is not implemented; use './scripts/boot-gate-aarch64.sh' or './scripts/build.sh rpi5 --profile=serial'."
        exit 1
    }

    unified_build_rpi3() {
        log_error "unified rpi3 build is not implemented; use './scripts/build.sh pi3-minimal'."
        exit 1
    }

    unified_build_rpi4() {
        log_error "unified rpi4 build is not implemented; use './scripts/build.sh rpi5 --profile=serial' for supported Pi bring-up."
        exit 1
    }

    unified_build_rpi5() {
        log_info "Building for Raspberry Pi 5..."
        cmd_rpi5 "$@"
    }

    unified_build_all() {
        log_info "Building all implemented targets (x86-64, rpi5)..."
        local orig_target="$target"
        target="x86-64"; unified_build_x86
        target="rpi5";   unified_build_rpi5
        target="$orig_target"
        log_success "All implemented targets built successfully"
    }

    unified_run_qemu() {
        log_info "Running in QEMU..."
        case "$target" in
            x86-64)
                if [ "$create_iso" = true ] && [ -s "$unified_build_dir/$target/home-os.iso" ]; then
                    qemu-system-x86_64 -cdrom "$unified_build_dir/$target/home-os.iso" -serial stdio -m 256M
                elif [ -s "$unified_build_dir/$target/home-kernel.bin" ]; then
                    qemu-system-x86_64 -kernel "$unified_build_dir/$target/home-kernel.bin" -serial stdio -m 256M
                elif [ -s "$unified_build_dir/$target/home-kernel.elf" ]; then
                    require_zig
                    "$ZIG" objcopy -O binary "$unified_build_dir/$target/home-kernel.elf" "$unified_build_dir/$target/home-kernel.bin"
                    qemu-system-x86_64 -kernel "$unified_build_dir/$target/home-kernel.bin" -serial stdio -m 256M
                else
                    log_error "No kernel or ISO found to run"
                    exit 1
                fi
                ;;
            arm64|rpi*)
                log_error "QEMU has no supported machine model for '$target' via unified --run."
                log_error "For QEMU ARM64 (virt) boot testing, run: ./scripts/boot-gate-aarch64.sh"
                exit 1
                ;;
        esac
    }

    unified_run_tests() {
        log_info "Running tests..."
        if [ -x "$SCRIPT_DIR/test-all.sh" ]; then
            "$SCRIPT_DIR/test-all.sh"
        else
            log_warn "Test script not found"
        fi
    }

    echo ""
    echo "======================================================"
    echo "  HomeOS Unified Build System"
    echo "======================================================"
    echo ""

    while [ $# -gt 0 ]; do
        case "$1" in
            x86-64|x86_64) target="x86-64" ;;
            arm64)         target="arm64" ;;
            rpi3|pi3)      target="rpi3" ;;
            rpi4|pi4)      target="rpi4" ;;
            rpi5|pi5)      target="rpi5" ;;
            all)           target="all" ;;
            clean)
                log_info "Cleaning build artifacts..."
                rm -rf "$unified_build_dir" "$KERNEL_DIR/build" "$KERNEL_DIR/zig-out" "$KERNEL_DIR/zig-cache"
                log_success "Build directory cleaned"
                return 0
                ;;
            --release)        optimize="Release"; optimize_set=true ;;
            --debug)          optimize="Debug"; optimize_set=true ;;
            --iso)            create_iso=true ;;
            --run)            run_qemu=true ;;
            --test)           run_tests=true ;;
            --target=*)       target="${1#*=}" ;;
            --profile=*)      profile_option="$1" ;;
            --list-profiles)
                echo "Available build profiles:"
                echo ""
                local p name desc tgt
                for p in "$profile_dir"/*.config; do
                    if [ -f "$p" ]; then
                        name=$(basename "$p" .config)
                        desc=$({ grep -E '^(PROFILE_DESCRIPTION=|description[[:space:]]*=)' "$p" || true; } | head -1 | sed -E 's/^[^=]*=[[:space:]]*//; s/^"//; s/"[[:space:]]*(#.*)?$//; s/#.*//; s/[[:space:]]*$//')
                        tgt=$({ grep -E '^(TARGET_KERNEL_MB=|total_budget_mb[[:space:]]*=)' "$p" || true; } | head -1 | sed -E 's/^[^=]*=[[:space:]]*//; s/#.*//; s/[[:space:]]*$//')
                        printf "  %-18s %sMB kernel - %s\n" "$name" "${tgt:-?}" "${desc:-No description}"
                    fi
                done
                echo ""
                return 0
                ;;
            --help|-h)
                unified_print_usage
                return 0
                ;;
            *)
                log_error "Unknown argument: $1"
                unified_print_usage
                exit 1
                ;;
        esac
        shift
    done

    case "$target" in
        arm64|rpi5)
            if [ "$create_iso" = true ] || [ "$run_qemu" = true ] || [ "$run_tests" = true ]; then
                log_error "The Pi 5 serial build accepts no --iso, --run or --test option"
                return 2
            fi
            if [ "$optimize_set" = true ] && [ "$optimize" != "Release" ]; then
                log_error "The Pi 5 serial build only supports release output (cannot use --debug)"
                return 2
            fi
            if [ -n "$profile_option" ] && [ "$profile_option" != "--profile=serial" ]; then
                log_error "The Pi 5 build only supports --profile=serial (got '$profile_option')"
                return 2
            fi
            target="rpi5"
            unified_check_deps
            unified_build_rpi5 "${profile_option:---profile=serial}"
            return
            ;;
    esac

    local profile="${profile_option:---profile=desktop}"
    profile="${profile#--profile=}"
    [ -n "$profile" ] && unified_load_profile "$profile"

    echo "Build configuration:"
    echo "  Target:       $target"
    echo "  Profile:      $profile"
    echo "  Optimization: $optimize"
    echo "  Create ISO:   $create_iso"
    echo "  Run QEMU:     $run_qemu"
    echo "  Run Tests:    $run_tests"
    [ -n "${TARGET_KERNEL_MB:-}" ] && echo "  Kernel Budget: ${TARGET_KERNEL_MB}MB"
    echo ""

    unified_check_deps

    case "$target" in
        x86-64) unified_build_x86 ;;
        rpi3)   unified_build_rpi3 ;;
        rpi4)   unified_build_rpi4 ;;
        all)    unified_build_all ;;
        *)      log_error "Unknown target: $target"; exit 1 ;;
    esac

    [ "$run_tests" = true ] && unified_run_tests
    [ "$run_qemu"  = true ] && unified_run_qemu

    echo ""
    echo "======================================================"
    echo "  Build Complete!"
    echo "======================================================"
    echo ""
    echo "Build output: $unified_build_dir/$target/"
}

# ---------------------------------------------------------------------------
# Main dispatcher
# ---------------------------------------------------------------------------

# If invoked with zero args, build the Minimum Viable Kernel — the
# MASTER_PLAN Phase 0 target and the only end-to-end Home build path.
if [ $# -eq 0 ]; then
    cmd_mvk
    exit 0
fi

cmd="$1"
shift || true

case "$cmd" in
    -h|--help|help)
        usage
        ;;
    mvk)
        cmd_mvk "$@"
        ;;
    kernel)
        cmd_kernel "$@"
        ;;
    home)
        cmd_home "$@"
        ;;
    home-zig)
        cmd_home_zig "$@"
        ;;
    home-simple)
        cmd_home_simple "$@"
        ;;
    standalone)
        cmd_standalone "$@"
        ;;
    rpi5)
        cmd_rpi5 "$@"
        ;;
    pi-image)
        cmd_pi_image "$@"
        ;;
    pi3-minimal)
        cmd_pi3_minimal "$@"
        ;;
    legacy-boot)
        cmd_legacy_boot "$@"
        ;;
    initramfs)
        cmd_initramfs "$@"
        ;;
    all)
        cmd_all "$@"
        ;;
    unified)
        cmd_unified "$@"
        ;;
    # Convenience: forward the issue's proposed flags to the unified path
    # so that "./scripts/build.sh --target=rpi5 --release" works.
    --target=*|--profile=*|--release|--debug|--iso|--run|--test|--list-profiles)
        cmd_unified "$cmd" "$@"
        ;;
    *)
        log_error "Unknown subcommand: $cmd"
        echo "" >&2
        usage >&2
        exit 1
        ;;
esac
