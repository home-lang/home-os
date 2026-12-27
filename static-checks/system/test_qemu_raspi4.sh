#!/bin/bash
# System test: Boot in QEMU Raspberry Pi 4

set -euo pipefail

TEST_NAME="QEMU Raspberry Pi 4 Boot Test"
REPO_ROOT="$(git rev-parse --show-toplevel)"
KERNEL="${KERNEL:-$REPO_ROOT/build/rpi4/bin/home-kernel.elf}"
WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/home-os-raspi4.XXXXXX")"
SERIAL_LOG="$WORK_DIR/serial.log"
QEMU_PID=""
BOOT_TIMEOUT_SECS="${BOOT_TIMEOUT_SECS:-30}"

cleanup() {
  if [ -n "$QEMU_PID" ] && kill -0 "$QEMU_PID" 2>/dev/null; then
    kill "$QEMU_PID" 2>/dev/null || true
    sleep 0.1
    kill -9 "$QEMU_PID" 2>/dev/null || true
    wait "$QEMU_PID" 2>/dev/null || true
  fi
  rm -rf "$WORK_DIR"
}
trap cleanup EXIT INT TERM

echo "Running $TEST_NAME..."

if ! command -v qemu-system-aarch64 >/dev/null 2>&1; then
  echo "FAIL: qemu-system-aarch64 not found in PATH"
  exit 1
fi

if [ ! -f "$KERNEL" ]; then
  echo "FAIL: ARM64 Kernel ELF not found at $KERNEL (override with KERNEL=...)"
  exit 1
fi

if command -v file >/dev/null 2>&1; then
  kernel_info="$(file -b "$KERNEL" 2>/dev/null || true)"
  if ! printf '%s\n' "$kernel_info" | grep -qiE 'aarch64|arm64'; then
    echo "FAIL: $KERNEL is not an ARM64/aarch64 binary ($kernel_info)"
    exit 1
  fi
fi

: > "$SERIAL_LOG"

# Run QEMU directly with a portable deadline loop (no GNU-only `timeout`)
echo "[1/3] Booting kernel in QEMU (raspi4b)..."
qemu-system-aarch64 \
  -M raspi4b \
  -m 2G \
  -kernel "$KERNEL" \
  -nographic \
  -serial file:"$SERIAL_LOG" &

QEMU_PID=$!

# Poll for up to BOOT_TIMEOUT_SECS until boot markers appear (after a minimum warm-up)
deadline=$(( $(date +%s) + BOOT_TIMEOUT_SECS ))
boot_ready=0
elapsed=0
while [ "$(date +%s)" -lt "$deadline" ]; do
  if ! kill -0 "$QEMU_PID" 2>/dev/null; then
    echo "FAIL: QEMU exited prematurely"
    cat "$SERIAL_LOG"
    exit 1
  fi
  if [ "$elapsed" -ge 5 ] && grep -qai "home-os" "$SERIAL_LOG" && grep -qai "kernel" "$SERIAL_LOG"; then
    boot_ready=1
    break
  fi
  sleep 1
  elapsed=$((elapsed + 1))
done

if [ "$boot_ready" -eq 0 ] && ! kill -0 "$QEMU_PID" 2>/dev/null; then
  echo "FAIL: QEMU exited before boot completed"
  cat "$SERIAL_LOG"
  exit 1
fi
echo "PASS: QEMU booted successfully"

# Stop QEMU before inspecting the complete serial log
kill "$QEMU_PID" 2>/dev/null || true
sleep 0.1
kill -9 "$QEMU_PID" 2>/dev/null || true
wait "$QEMU_PID" 2>/dev/null || true
QEMU_PID=""

# Verify boot log
echo "[2/3] Verifying boot log..."

required_messages=(
  "home-os"
  "kernel"
)

for msg in "${required_messages[@]}"; do
  if ! grep -qai "$msg" "$SERIAL_LOG"; then
    echo "FAIL: Missing boot message: $msg"
    echo "--- Serial log ---"
    cat "$SERIAL_LOG"
    exit 1
  fi
done
echo "PASS: Boot messages present"

# Check for panics
echo "[3/3] Checking for kernel panics..."
if grep -qai "panic" "$SERIAL_LOG"; then
  echo "FAIL: Kernel panic detected"
  cat "$SERIAL_LOG"
  exit 1
fi
echo "PASS: No kernel panics"

echo "All QEMU raspi4b tests passed!"
