# CLAUDE - Critical Development Guidelines for home-os

## 🚨 MOST IMPORTANT RULE 🚨

**ALWAYS USE THE HOME PROGRAMMING LANGUAGE FOR home-os DEVELOPMENT**

This is **HomeOS** - an operating system built with the Home programming language. We are NOT using Zig, Rust, C, or any other language except where absolutely unavoidable (like bootloader assembly).

### Language Policy

1. **Default to Home**: All OS code MUST be written in Home (`.home` files for kernel/drivers/libc/userland; Sound TypeScript via `home compile --pure-native`/`--aot` for host tooling and higher-level userspace apps as `ts_aot` targets HomeOS)
2. **Home Compiler Location**: `~/Code/Home/lang` (fallback sibling `../home`)
3. **Import Statement**: Use `import "path/to/mod.home" as mod`
4. **File Extensions**: `.home` for Home systems/kernel files; `.ts` (under `home.sound`) for host tooling/userspace AOT apps
5. **Verification**: Use `home check --kernel` and RFC 0002 `home verify --kernel` (`requires`/`ensures` contracts) on safety-critical kernel code
6. **Workflow**: Always work in `main` and push small conventional commits

### When to Use Other Languages

Only use non-Home languages in these specific cases:
- **Assembly (`.s` files)**: ONLY for bootloader and low-level CPU initialization that absolutely cannot be done in Home
- **Zig/C/Other**: NEVER - if Home is missing a feature, extend Home first

#### Exception: Home's own standard library (media packages)

The Home standard library is shipped by the Home toolchain, not by this repo. Like the already-blessed kernel support modules (now in this repo under `packages/kernel/`), the media packages `~/Code/Home/lang/packages/{audio,video,image,media}` are **Home standard library** and may be used from HomeOS. This is an exception about *where Home's own runtime lives*, NOT a licence to write Zig for HomeOS.

The exception applies ONLY when all three conditions hold:

1. **Location**: the code lives in the Home compiler repo (`~/Code/Home/lang/packages/{audio,video,image,media}`) - never in this repo.
2. **Interface**: HomeOS consumes it ONLY through Home FFI bindings (`src/bindings/home.zig` / `home_bindings.zig`). No HomeOS file imports Zig directly.
3. **Never vendored**: these packages are NEVER copied, vendored, or forked into home-os. **HomeOS source stays 100 % `.home`** (plus the unavoidable boot assembly above). If it lands in this tree, the exception does not apply and it must be removed.

If any one of those three fails, the normal rule applies: **NEVER** - extend Home first.

This exception does not extend to any other library, and it does not change the philosophy: when a media capability is missing or wrong, fix it in the Home toolchain (extend Home first), then use it here. A port-to-Home track for the media stdlib is tracked under compiler milestone A7 (self-hosting) - Zig stdlib is a stage, not the destination. Hardware decode (e.g. HEVC on VideoCore VII) is NOT covered by this exception: it is a kernel driver written in Home.

See `docs/adr/ADR-MC3-media-stdlib.md` for the full decision and its conditions.

### If Home is Missing Features

When Home doesn't have a feature we need:

1. **STOP** - Don't write Zig code as a workaround
2. **EXTEND HOME** - Add the feature to the Home compiler first
3. **DOCUMENT** - Update this file with what was added
4. **CONTINUE** - Then use the new Home feature in home-os

### Home Compiler Features (Current)

#### ✅ Implemented
- Basic types: `int`, `float`, `string`, `bool`
- Structs with named fields
- Enums
- Arrays and slices
- Functions with return types
- Control flow: `if`, `while`, `for`, `switch`
- Operators: arithmetic, logical, bitwise
- Type aliases
- String interpolation
- Tuples
- Ternary operator
- Null coalescing (`??`)
- Pipe operator (`|>`)
- Safe navigation (`?.`)
- Spread operator (`...`)
- Try-catch error handling
- Do-while loops
- Generics
- Async/await
- Compile-time evaluation (`comptime`)
- Macros
- Reflection
- Cross-platform support
- FFI (Foreign Function Interface)
- Threading support
- Variadic functions
- Custom linker support
- Driver support packages

#### ✅ Kernel Features (ALL IMPLEMENTED!)

**GREAT NEWS:** All kernel development features are already implemented in Home!

📦 **Location:** `packages/kernel/`

**All Features Available:**

1. ✅ **Inline Assembly** - `packages/kernel/src/asm.zig`
   - I/O ports (outb, inb, outw, inw, outl, inl)
   - CPU control registers (cr0, cr2, cr3, cr4)
   - MSR access, CPUID, interrupts (cli, sti, hlt)
   - TLB management, atomic operations, memory barriers

2. ✅ **Packed Structs** - Built into Home
   - Syntax: `packed struct(u128) { ... }`
   - No padding, exact bit layout
   - Compile-time size validation

3. ✅ **IDT/Interrupts** - `packages/kernel/src/interrupts.zig`
   - Complete IDT entry structures
   - Interrupt/trap gate creation
   - LIDT instruction wrapper
   - Exception and IRQ definitions

4. ✅ **GDT** - `packages/kernel/src/gdt.zig`
   - GDT entry structures
   - Segment descriptors
   - TSS support, LGDT wrapper

5. ✅ **Memory Management**
   - Page tables (`paging.zig`)
   - Virtual memory (`vmm.zig`)
   - Physical allocator (`pmm.zig`)
   - Heap allocator (`kheap.zig`)

6. ✅ **Volatile Pointers** - Built into Home
   - `*volatile T` type
   - MMIO support

7. ✅ **Alignment Control** - Built into Home
   - `align(N)` for variables/fields
   - Page-aligned structures

8. ✅ **Export/Extern** - Built into Home
   - `export fn` for linker visibility
   - `extern fn` for external functions
   - Calling conventions supported

9. ✅ **Raw Pointers** - Built into Home
   - Pointer arithmetic
   - `@intFromPtr(ptr)`, `@ptrFromInt(addr)`
   - Null pointers, pointer casting

10. ✅ **Bit Manipulation** - Built into Home
    - `@truncate(value)`, `@bitCast()`
    - Bit fields in packed structs
    - Shift/bitwise operators

**Plus 60+ additional kernel modules** including APIC, ACPI, KASAN, security features, networking, debugging, and multi-arch support (x86_64, ARM64, RISC-V)!

📖 **See:** `IMPLEMENTATION_STATUS.md` (auto-generated by `scripts/generate_status.py`) for the verified feature/boot audit. The former `HOME_KERNEL_FEATURES.md` never existed in-tree and has been folded into the status page.

### Home Kernel Modules

Home provides these built-in kernel support modules:

- `kernel/multiboot2` - Multiboot2 bootloader support
- `ffi` - Foreign Function Interface
- `threading` - Threading primitives
- `driver` - Driver development support

### Project Structure

```
home-os/
├── kernel/
│   ├── src/
│   │   ├── *.home          # All kernel code in Home
│   │   └── *.s             # Assembly only for boot/low-level
│   ├── build.home          # Home build configuration
│   └── linker.ld           # Linker script
├── CLAUDE.md               # This file - READ THIS FIRST!
└── TODO.md                 # 78-week development roadmap
```

### Development Workflow

1. Check if feature exists in Home compiler (`~/Code/home/`)
2. If missing, add it to Home first
3. Write home-os code using Home language
4. Build with Home compiler
5. Test in QEMU
6. Iterate

### Build System

- **Build Tool**: Home's native build system
- **Build File**: `kernel/build.home`
- **Build Command**: `home build` (once Home compiler supports it)
- **Temporary**: Using `zig` to compile until Home self-hosts

### Examples of Home Syntax

Based on the actual Home compiler source at `~/Code/home/`:

```home
// Hello World
fn main() {
  print("Hello, Home!")
}

// Functions with parameters and return types
fn add(a: int, b: int): int {
  return a + b
}

fn greet(name: string) {
  print("Hello")
  print(name)
}

// Variables
let result = add(10, 32)
let msg = "hello"

// Loops
loop {
  // infinite loop
}

// Conditionals
if condition {
  // do something
}

// Import statements (Zig-style for now since Home is Zig-based)
import basics/os/serial  // Home-style path
const serial = @import("os/serial.zig")  // Current Zig implementation

// Export functions (for kernel entry points)
export fn kernel_main(magic: u32, info: u32): never {
  // never return type for functions that don't return
  loop {
    cpu.hlt()
  }
}
```

**Key Differences from Zig:**
- `let` for variable declarations (not `const` or `var`)
- `loop` for infinite loops (not `while (true)`)
- `:` for return types with space before colon (TypeScript-style, not `->`)
- No semicolons needed in many cases
- `import` statements use `/` path separators
- `never` type for non-returning functions

### Current Development Status

See [IMPLEMENTATION_STATUS.md](IMPLEMENTATION_STATUS.md) (auto-generated by `scripts/generate_status.py`) and [docs/MASTER_PLAN.md](docs/MASTER_PLAN.md) for measured gate status.

- **Current Phase**: Phases 0–3 gates green (`parse-rate`, `stub-register`, `boot-qemu-x86_64`, `mvk-compiles`, `boot-to-shell`, `storage-roundtrip`, `net-echo`, `fb-boot-log`, `libc-suite`, `shell-suite`, `coreutils-suite`, `pantry-local-install`, `boot-qemu-aarch64`); advancing into Phase 4–6 (`craft-demo`, `wm-layouts`, `iso-install`, `snapshot-rollback`, `agent-cli-suite`) and Raspberry Pi 5 hardware bring-up.
- **Architecture**:
  - `kernel/src/*.home` — Kernel, drivers, filesystems, networking, security, and `den` shell written in Home (`.s` only for boot/trap/S3 assembly).
  - `userland/bin/*.home` & `libs/libc/*.home` — Userspace coreutils, `pantry`, and libc compiled as freestanding ELF64 binaries.
  - `packages/` — Imported kernel/OS reference packages tracked for porting to `.home`.
  - `~/Code/Home/lang` — Home compiler (`home build --kernel`, `home check --kernel`, `home verify --kernel`, `home tsc --home-sound`, `home compile --pure-native`). Extend it first whenever a language or checker feature is missing.
  - `~/Code/pantry` — Canonical Pantry package manager & registry (`pantry.jsonc`, `pantry.lock`, `pantry env`, `pantry service`, `registry.pantry.dev`), integrated deeply into HomeOS for packages, project environments (`den` hooks), services, and `homefs` CoW rollback.

---

*This file is the source of truth for home-os development practices.*

---

## Linting

- Use **pickier** for linting — never use eslint directly
- Run `bunx --bun pickier .` to lint, `bunx --bun pickier . --fix` to auto-fix
- When fixing unused variable warnings, prefer `// eslint-disable-next-line` comments over prefixing with `_`

## Frontend

- Use **stx** for templating — never write vanilla JS (`var`, `document.*`, `window.*`) in stx templates
- Use **crosswind** as the default CSS framework which enables standard Tailwind-like utility classes
- stx `<script>` tags should only contain stx-compatible code (signals, composables, directives)

## Dependencies

- **buddy-bot** handles dependency updates — not renovatebot
- **better-dx** provides shared dev tooling as peer dependencies — do not install its peers (e.g., `typescript`, `pickier`, `bun-plugin-dtsx`) separately if `better-dx` is already in `package.json`
- If `better-dx` is in `package.json`, ensure `bunfig.toml` includes `linker = "hoisted"`

## Build Scripts & Environment

There is **one canonical build entry**: `scripts/build.sh`. It is a dispatcher
that exposes every legacy build path as a subcommand. Run
`./scripts/build.sh --help` to see the full list.

Common invocations:

```bash
./scripts/build.sh mvk                   # Minimum Viable Kernel (default)
./scripts/build.sh rpi5 --profile=serial # Raspberry Pi 5 serial boot bundle
./scripts/build.sh all x86_64            # Appendix A x86-64 kernel image
./scripts/boot-test.sh                   # MVK QEMU proof-of-life gate
./scripts/boot-gate.sh                   # Full kernel + userspace boot gate
./scripts/build.sh --help                # full subcommand reference
```

Subcommands map 1:1 to the old build-*.sh scripts: `kernel`, `home`,
`home-zig`, `home-simple`, `standalone`, `rpi5`, `pi-image`, `pi3-minimal`,
`legacy-boot`, `initramfs`, `all`, `unified`.

Paths are derived from the script's own location, so the build works
regardless of where the repo is checked out. Override these env vars if
your layout differs from the defaults:

- `KERNEL_DIR` — kernel directory (default: `<repo-root>/kernel`)
- `ISO_DIR` — ISO staging directory (default: `$KERNEL_DIR/iso`)
- `BUILD_DIR` — kernel build artifacts (default: `$KERNEL_DIR/build`)
- `PROJECT_BUILD_DIR` — multi-target build root (default: `<repo-root>/build`)
- `HOME_REPO` — Home compiler repo (default: `<repo-root>/../home`)
- `HOME_COMPILER` — `home` binary (default: `$HOME_REPO/zig-out/bin/home`)
- `RPI5_DIR` — Pi 5 firmware staging directory (default: `<repo-root>/rpi5`)

Expected sibling layout:

```
parent/
├── home-os/   # this repo
└── home/      # Home compiler repo (HOME_REPO)
```

If your Home compiler lives elsewhere, export `HOME_REPO` (or `HOME_COMPILER`)
before invoking the build script.
