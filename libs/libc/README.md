# HomeOS POSIX libc (`libs/libc/`)

## Scope vs `userland/lib/libc.home`

HomeOS has two deliberately scoped C-runtime layers:

1. **`userland/lib/libc.home` (Canonical Ring-3 Freestanding Minilibc)** — Compiled into every ring-3 ELF binary under `userland/bin/` and verified by `scripts/check-userland.sh`. Provides minimal buffered I/O, formatting, string ops, and syscall wrappers over `userland/lib/sys.home`.
2. **`libs/libc/` (Extended POSIX Compatibility Layer)** — Higher-level POSIX surface (`stdlib`, `stdio`, `pthread`, `fcntl`, `setjmp`, `math`, `signal`, `time`, `unistd`, `string`, `socket`, `dlfcn`) targeting future dynamic-linked/hosted POSIX programs. Low-level frameless assembly for `setjmp`/`longjmp` lives under `libs/libc/arch/{x86_64,arm64}/setjmp.s`.

New ring-3 coreutils and system daemons in `userland/bin/` MUST link against `userland/lib/libc.home` + `userland/lib/sys.home`.
