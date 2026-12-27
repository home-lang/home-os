#!/bin/bash
# Integration test for boot sequence

set -e

TEST_NAME="Boot Sequence Integration Test"
REPO_ROOT="$(git rev-parse --show-toplevel)"
ARCH="x86_64"
KERNEL_ELF=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --arch=*) ARCH="${1#*=}"; shift ;;
    --arch)
      if [[ $# -lt 2 ]]; then echo "Error: --arch requires a value" >&2; exit 1; fi
      ARCH="$2"; shift 2 ;;
    --kernel=*) KERNEL_ELF="${1#*=}"; shift ;;
    --kernel)
      if [[ $# -lt 2 ]]; then echo "Error: --kernel requires a path" >&2; exit 1; fi
      KERNEL_ELF="$2"; shift 2 ;;
    *) echo "Unknown option: $1" >&2; exit 1 ;;
  esac
done

if [ -z "$KERNEL_ELF" ]; then
  case "$ARCH" in
    aarch64|arm64) KERNEL_ELF="$REPO_ROOT/build/rpi5/bin/home-kernel.elf" ;;
    x86_64|x86-64) KERNEL_ELF="$REPO_ROOT/kernel/build/home-kernel.elf" ;;
    *) echo "Unsupported --arch: $ARCH (expected x86_64 or aarch64)" >&2; exit 1 ;;
  esac
fi

echo "Running $TEST_NAME ($ARCH: $KERNEL_ELF)..."

# Test 1: Kernel binary exists
echo "[1/4] Checking kernel binary..."
if [ ! -f "$KERNEL_ELF" ]; then
  echo "FAIL: Kernel binary not found at $KERNEL_ELF (run build first)"
  exit 1
fi
echo "PASS: Kernel binary exists"

# Test 2: Kernel matches target architecture
echo "[2/4] Verifying architecture ($ARCH)..."
case "$ARCH" in
  aarch64|arm64)
    if ! file "$KERNEL_ELF" | grep -qiE "aarch64|arm64"; then
      echo "FAIL: Kernel is not ARM64"
      exit 1
    fi
    ;;
  x86_64|x86-64)
    if ! file "$KERNEL_ELF" | grep -qiE "x86-64|x86_64"; then
      echo "FAIL: Kernel is not x86-64"
      exit 1
    fi
    ;;
esac
echo "PASS: Kernel architecture matches $ARCH"

# Resolve ELF reader portably (GNU readelf or LLVM llvm-readelf on macOS)
READELF=""
for cand in readelf llvm-readelf /opt/homebrew/opt/llvm/bin/llvm-readelf /usr/local/opt/llvm/bin/llvm-readelf aarch64-linux-gnu-readelf; do
  if command -v "$cand" >/dev/null 2>&1; then
    READELF="$cand"
    break
  fi
done
if [ -z "$READELF" ]; then
  echo "FAIL: readelf or llvm-readelf not found in PATH" >&2
  exit 1
fi

# Test 3: Kernel has required sections
echo "[3/4] Checking ELF sections..."
required_sections=(".text" ".rodata" ".data" ".bss")

for section in "${required_sections[@]}"; do
  if ! "$READELF" -S "$KERNEL_ELF" | grep -qF "$section"; then
    echo "FAIL: Missing section: $section"
    exit 1
  fi
done
echo "PASS: All required sections present"

# Test 4: Kernel entry point is valid
echo "[4/4] Checking entry point..."
entry_point=$("$READELF" -h "$KERNEL_ELF" | awk '/Entry point address:/ {print $4; exit}')

if [ -z "$entry_point" ] || [ "$entry_point" = "0x0" ] || [ "$entry_point" = "0x00000000" ] || [ "$entry_point" = "0x0000000000000000" ]; then
  echo "FAIL: Invalid or missing entry point ('${entry_point:-empty}')"
  exit 1
fi
echo "PASS: Entry point is valid: $entry_point"

echo "All boot integration tests passed!"
