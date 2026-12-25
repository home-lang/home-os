# Security Policy

## Supported Versions

HomeOS is currently **pre-release (`0.1.0-dev`)**. Security fixes land directly on `main`.

| Branch / Release | Supported | Notes |
| ---------------- | --------- | ----- |
| `main`           | Yes       | Active development; all security fixes land here |
| Older snapshots  | No        | Pre-release; update to `main` |

## Reporting a Vulnerability

**Do not** report security vulnerabilities through public GitHub issues.

Report vulnerabilities privately via GitHub Security Advisories:

- https://github.com/home-lang/home-os/security/advisories/new

Please include:

- Vulnerability class (e.g., buffer overflow, privilege escalation, sandbox escape)
- Affected file path(s) and function name(s)
- Reproduction steps or minimal proof of concept
- Impact assessment and any suggested fix

We aim to acknowledge reports within 48 hours and coordinate disclosure once a fix and regression test are merged on `main`.

## Security Verification & Hardening in Tree

HomeOS enforces security invariants directly through CI gates and static verification:

- **RFC 0002 Static Proof Verification:** `./scripts/verify-kernel.sh --list` (`home verify --kernel` discharges bounds, division-by-zero, and contract obligations across kernel modules)
- **Repository Static Audit:** `home run tools/audit-homeos.ts` (checks pointer/bitmask/OOB/floor invariants)
- **Ring-3 / Kernel Isolation:** x86-64 SMEP/SMAP (`kernel/src/security/smep_smap.home`), ARM64 PAN, syscall filtering (`kernel/src/security/seccomp.home`, `kernel/src/arch/x86_64/usermode.home`), and capability checks (`kernel/src/security/capabilities.home`)
- **Signed Packages:** Cryptographic package verification (`kernel/src/pkg/pantry_local.home`, `userland/bin/pantry.home`) gated by `pantry-local-install` in `scripts/boot-gate.sh`
- **Cryptographic Known-Answer Tests:** RFC 8439 ChaCha20-Poly1305, RFC 7693 BLAKE2s, RFC 7748 Curve25519, Ed25519, SHA-256/512, and SRP (`kernel/src/crypto/crypto_selftest.home`)
