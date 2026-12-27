#!/bin/bash
# QEMU Boot Test Script for home-os
# Tests that the kernel boots successfully in QEMU

set -euo pipefail

# Default values
MACHINE="raspi3b"
KERNEL=""
TIMEOUT=60
QEMU_PID=""
WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/home-os-boot.XXXXXX")"
cleanup() {
  if [ -n "${QEMU_PID:-}" ] && kill -0 "$QEMU_PID" 2>/dev/null; then
    pkill -TERM -P "$QEMU_PID" 2>/dev/null || true
    kill "$QEMU_PID" 2>/dev/null || true
    sleep 0.1
    pkill -KILL -P "$QEMU_PID" 2>/dev/null || true
    kill -9 "$QEMU_PID" 2>/dev/null || true
    wait "$QEMU_PID" 2>/dev/null || true
  fi
  rm -rf "$WORK_DIR"
}
trap cleanup EXIT INT TERM
SERIAL_LOG="$WORK_DIR/home-os-boot.log"

# Parse arguments
while [[ $# -gt 0 ]]; do
  case $1 in
    --machine)
      if [[ $# -lt 2 ]]; then echo "Error: --machine requires an argument" >&2; exit 1; fi
      MACHINE="$2"
      shift 2
      ;;
    --kernel)
      if [[ $# -lt 2 ]]; then echo "Error: --kernel requires an argument" >&2; exit 1; fi
      KERNEL="$2"
      shift 2
      ;;
    --timeout)
      if [[ $# -lt 2 ]]; then echo "Error: --timeout requires an argument" >&2; exit 1; fi
      TIMEOUT="$2"
      shift 2
      ;;
    *)
      echo "Unknown option: $1"
      exit 1
      ;;
  esac
done

if [[ ! "$TIMEOUT" =~ ^[0-9]+$ ]] || (( TIMEOUT <= 0 )); then
  echo "Error: --timeout must be a positive integer (got '$TIMEOUT')" >&2
  exit 1
fi

if [ -z "$KERNEL" ]; then
  echo "Error: --kernel is required"
  exit 1
fi

if [ ! -f "$KERNEL" ]; then
  echo "Error: Kernel file not found: $KERNEL"
  exit 1
fi

# Map machine names to QEMU machine types and required RAM sizes
case $MACHINE in
  raspi3b)
    QEMU_MACHINE="raspi3b"
    QEMU_MEM="1G"
    ;;
  raspi4b)
    QEMU_MACHINE="raspi4b"
    QEMU_MEM="2G"
    ;;
  raspi5)
    echo "Error: QEMU has no raspi5 machine model (BCM2712/RP1 is incompatible with raspi4b)." >&2
    echo "Use ./scripts/boot-gate-aarch64.sh for QEMU virt ARM64 boot testing." >&2
    exit 1
    ;;
  *)
    echo "Error: Unknown machine: $MACHINE"
    exit 1
    ;;
esac

echo "==================================="
echo "home-os QEMU Boot Test"
echo "==================================="
echo "Machine: $MACHINE ($QEMU_MACHINE)"
echo "Kernel: $KERNEL"
echo "Timeout: ${TIMEOUT}s"
echo "Serial log: $SERIAL_LOG"
echo ""

if ! command -v qemu-system-aarch64 >/dev/null 2>&1; then
  echo "Error: qemu-system-aarch64 not found in PATH" >&2
  exit 1
fi

# Clear old log
rm -f "$SERIAL_LOG"

# Create expect script for automated testing inside private mktemp dir
EXPECT_SCRIPT="$WORK_DIR/home-os-boot-expect.sh"
cat > "$EXPECT_SCRIPT" << 'EOF'
#!/usr/bin/expect -f

set timeout [lindex $argv 0]
set serial_log [lindex $argv 1]

log_file -noappend $serial_log

spawn qemu-system-aarch64 \
  -M [lindex $argv 2] \
  -m [lindex $argv 4] \
  -kernel [lindex $argv 3] \
  -nographic \
  -serial mon:stdio

expect {
  "home-os kernel initialized" {
    send_user "\n✓ Kernel initialized successfully\n"
    exp_continue
  }
  "Init process started" {
    send_user "\n✓ Init process started\n"
    exp_continue
  }
  "home-os> " {
    send_user "\n✓ Shell prompt reached\n"
    send "help\r"
    expect {
      "home-os> " {}
      timeout {
        send_user "\n✗ Timeout waiting for prompt after help\n"
        catch { exec kill -9 [exp_pid] }
        catch { close }
        catch { wait }
        exit 1
      }
      eof {
        send_user "\n✗ Unexpected EOF after help\n"
        catch { wait }
        exit 1
      }
    }
    send "exit\r"
    expect {
      eof {
        exit 0
      }
      timeout {
        send_user "\n✗ Timeout waiting for QEMU exit\n"
        catch { exec kill -9 [exp_pid] }
        catch { close }
        catch { wait }
        exit 1
      }
    }
  }
  -re -nocase {(kernel panic|panic:)} {
    send_user "\n✗ Kernel panic detected\n"
    catch { exec kill -9 [exp_pid] }
    catch { close }
    catch { wait }
    exit 1
  }
  timeout {
    send_user "\n✗ Boot timeout\n"
    catch { exec kill -9 [exp_pid] }
    catch { close }
    catch { wait }
    exit 1
  }
  eof {
    send_user "\n✗ Unexpected EOF\n"
    catch { wait }
    exit 1
  }
}
EOF

chmod +x "$EXPECT_SCRIPT"

# Run the boot test
if command -v expect &> /dev/null; then
  # Use expect for interactive testing (run in background so cleanup() can reap expect + QEMU)
  "$EXPECT_SCRIPT" "$TIMEOUT" "$SERIAL_LOG" "$QEMU_MACHINE" "$KERNEL" "$QEMU_MEM" &
  QEMU_PID=$!
  expect_rc=0
  wait "$QEMU_PID" || expect_rc=$?
  QEMU_PID=""
  if [ "$expect_rc" -eq 0 ]; then
    echo ""
    echo "==================================="
    echo "✓ Boot test PASSED"
    echo "==================================="
    exit 0
  else
    echo ""
    echo "==================================="
    echo "✗ Boot test FAILED"
    echo "==================================="
    exit 1
  fi
else
  # Fallback to direct QEMU process with portable timeout poll loop (works on macOS + Linux)
  echo "Warning: 'expect' not found, using direct QEMU poll loop (timeout=${TIMEOUT}s)"

  qemu-system-aarch64 \
    -M "$QEMU_MACHINE" \
    -m "$QEMU_MEM" \
    -kernel "$KERNEL" \
    -nographic \
    -serial file:"$SERIAL_LOG" >/dev/null 2>&1 &

  QEMU_PID=$!

  deadline=$(( $(date +%s) + TIMEOUT ))
  booted=0
  panicked=0
  while [ "$(date +%s)" -lt "$deadline" ]; do
    if [ -f "$SERIAL_LOG" ]; then
      if grep -qiaE "kernel panic|panic:" "$SERIAL_LOG" 2>/dev/null; then
        panicked=1
        break
      fi
      if grep -qa "home-os kernel initialized" "$SERIAL_LOG" 2>/dev/null; then
        booted=1
        break
      fi
    fi
    if ! kill -0 "$QEMU_PID" 2>/dev/null; then
      break
    fi
    sleep 0.25
  done

  # Reap QEMU directly (no orphaned child behind timeout wrapper)
  if kill -0 "$QEMU_PID" 2>/dev/null; then
    kill "$QEMU_PID" 2>/dev/null || true
    sleep 0.1
    kill -9 "$QEMU_PID" 2>/dev/null || true
  fi
  wait "$QEMU_PID" 2>/dev/null || true
  QEMU_PID=""

  if [ "$panicked" -eq 1 ] || grep -qiaE "kernel panic|panic:" "$SERIAL_LOG" 2>/dev/null; then
    echo "✗ Kernel panic detected"
    exit 1
  fi

  if [ "$booted" -eq 1 ] || grep -qa "home-os kernel initialized" "$SERIAL_LOG" 2>/dev/null; then
    echo "✓ Kernel initialized"
  else
    echo "✗ Kernel initialization not found in log within ${TIMEOUT}s"
    exit 1
  fi

  echo ""
  echo "==================================="
  echo "✓ Boot test PASSED"
  echo "==================================="
  exit 0
fi
