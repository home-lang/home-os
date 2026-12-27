#!/bin/bash
# home-os Test Runner
# Runs unit, integration, and system tests

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Default values
TEST_SUITE="all"
ARCH="aarch64"
VERBOSE=0
PARALLEL=1
MAX_WORKERS=2
OUTPUT_DIR="$SCRIPT_DIR/results"

# Parse arguments
while [[ $# -gt 0 ]]; do
  case $1 in
    --suite)
      [ $# -ge 2 ] || { echo "Error: --suite requires a value" >&2; exit 2; }
      TEST_SUITE="$2"
      shift 2
      ;;
    --arch)
      [ $# -ge 2 ] || { echo "Error: --arch requires a value" >&2; exit 2; }
      ARCH="$2"
      shift 2
      ;;
    --verbose|-v)
      VERBOSE=1
      shift
      ;;
    --serial)
      PARALLEL=0
      shift
      ;;
    --output)
      [ $# -ge 2 ] || { echo "Error: --output requires a directory" >&2; exit 2; }
      OUTPUT_DIR="$2"
      shift 2
      ;;
    --all)
      TEST_SUITE="all"
      shift
      ;;
    *)
      echo "Unknown option: $1"
      echo "Usage: $0 [--suite unit|integration|system|perf|stress|all] [--arch aarch64] [--verbose] [--serial] [--output DIR]"
      exit 1
      ;;
  esac
done

export ARCH

# Create output directory and clear stale artifacts from previous runs
mkdir -p "$OUTPUT_DIR"
rm -f "$OUTPUT_DIR"/*.status "$OUTPUT_DIR"/*.log "$OUTPUT_DIR/junit-report.xml"

# Color output
if [ -t 1 ]; then
  RED='\033[0;31m'
  GREEN='\033[0;32m'
  YELLOW='\033[1;33m'
  BLUE='\033[0;34m'
  NC='\033[0m' # No Color
else
  RED=''
  GREEN=''
  YELLOW=''
  BLUE=''
  NC=''
fi

# Logging functions
log_info() {
  echo -e "${BLUE}[INFO]${NC} $1"
}

log_success() {
  echo -e "${GREEN}[PASS]${NC} $1"
}

log_error() {
  echo -e "${RED}[FAIL]${NC} $1"
}

log_warning() {
  echo -e "${YELLOW}[WARN]${NC} $1"
}

# Test statistics
TOTAL_TESTS=0
PASSED_TESTS=0
FAILED_TESTS=0
SKIPPED_TESTS=0

START_TIME=$(date +%s)

# Function to run a test
run_test() {
  local test_name=$1
  local test_script=$2

  TOTAL_TESTS=$((TOTAL_TESTS + 1))

  if [ $VERBOSE -eq 1 ]; then
    log_info "Running: $test_name"
  fi

  local output_file="$OUTPUT_DIR/${test_name}.log"
  local status_file="$OUTPUT_DIR/${test_name}.status"
  local rc=0

  # Run test in its own process group with a 300s hard timeout and full-group SIGKILL reap
  python3 - "$test_script" "$output_file" 300 <<'PYRUN' || rc=$?
import os, signal, subprocess, sys
script, out_path, secs = sys.argv[1], sys.argv[2], int(sys.argv[3])
proc = None
def _reap_child_group():
    if proc is not None and proc.poll() is None:
        try:
            os.killpg(proc.pid, signal.SIGKILL)
        except (ProcessLookupError, PermissionError, OSError):
            pass

def _handle_sig(signum, _frame):
    _reap_child_group()
    if proc is not None:
        try:
            proc.wait(timeout=2)
        except Exception:
            pass
    sys.exit(128 + signum)

signal.signal(signal.SIGTERM, _handle_sig)
signal.signal(signal.SIGINT, _handle_sig)

with open(out_path, "wb") as out:
    proc = subprocess.Popen(
        ["bash", script],
        stdin=subprocess.DEVNULL,
        stdout=out,
        stderr=subprocess.STDOUT,
        start_new_session=True,
    )
    try:
        rc = proc.wait(timeout=secs)
    except subprocess.TimeoutExpired:
        _reap_child_group()
        proc.wait()
        rc = 124
    finally:
        _reap_child_group()
sys.exit(rc)
PYRUN

  if [ "$rc" -eq 0 ]; then
    echo "PASS" > "$status_file"
    PASSED_TESTS=$((PASSED_TESTS + 1))
    log_success "$test_name"
    return 0
  else
    echo "FAIL" > "$status_file"
    FAILED_TESTS=$((FAILED_TESTS + 1))
    log_error "$test_name"
    if [ $VERBOSE -eq 1 ]; then
      echo "--- Test output ---"
      cat "$output_file"
      echo "-------------------"
    fi
    return 1
  fi
}

# Tally status files written by parallel subshells
recount_results() {
  local pass=0 fail=0 f
  for f in "$OUTPUT_DIR"/*.status; do
    [ -f "$f" ] || continue
    if [ "$(cat "$f")" = "PASS" ]; then
      pass=$((pass + 1))
    else
      fail=$((fail + 1))
    fi
  done
  PASSED_TESTS=$pass
  FAILED_TESTS=$fail
  TOTAL_TESTS=$((pass + fail + SKIPPED_TESTS))
}

# Function to skip a test
skip_test() {
  local test_name=$1
  local reason=$2

  TOTAL_TESTS=$((TOTAL_TESTS + 1))
  SKIPPED_TESTS=$((SKIPPED_TESTS + 1))
  log_warning "$test_name (skipped: $reason)"
}

# Print header
echo "=========================================="
echo "home-os Test Suite"
echo "=========================================="
echo "Suite:        $TEST_SUITE"
echo "Architecture: $ARCH"
echo "Parallel:     $([ $PARALLEL -eq 1 ] && echo 'yes' || echo 'no')"
echo "Output:       $OUTPUT_DIR"
echo "=========================================="
echo ""

# Bounded parallel launcher (caps concurrency at MAX_WORKERS to prevent OOM)
ACTIVE_PIDS=()
cleanup_workers() {
  local p
  for p in "${ACTIVE_PIDS[@]+"${ACTIVE_PIDS[@]}"}"; do
    if [ -n "$p" ]; then
      # Send SIGTERM first so PYRUN's signal handler reaps its child process group
      pkill -TERM -P "$p" 2>/dev/null || true
      kill -TERM -- "-$p" 2>/dev/null || kill -TERM "$p" 2>/dev/null || true
    fi
  done
  if [ "${#ACTIVE_PIDS[@]}" -gt 0 ]; then
    sleep 0.2
  fi
  for p in "${ACTIVE_PIDS[@]+"${ACTIVE_PIDS[@]}"}"; do
    if [ -n "$p" ]; then
      pkill -KILL -P "$p" 2>/dev/null || true
      kill -KILL -- "-$p" 2>/dev/null || kill -KILL "$p" 2>/dev/null || true
    fi
  done
}
trap cleanup_workers EXIT INT TERM
wait_for_slot() {
  while [ "${#ACTIVE_PIDS[@]}" -ge "$MAX_WORKERS" ]; do
    local next_pids=() p
    for p in "${ACTIVE_PIDS[@]}"; do
      if kill -0 "$p" 2>/dev/null; then
        next_pids+=("$p")
      else
        wait "$p" 2>/dev/null || true
      fi
    done
    ACTIVE_PIDS=("${next_pids[@]+"${next_pids[@]}"}")
    [ "${#ACTIVE_PIDS[@]}" -ge "$MAX_WORKERS" ] && sleep 0.2
  done
}
drain_workers() {
  local p
  for p in "${ACTIVE_PIDS[@]+"${ACTIVE_PIDS[@]}"}"; do
    wait "$p" 2>/dev/null || true
  done
  ACTIVE_PIDS=()
}

# Run unit tests
if [ "$TEST_SUITE" == "all" ] || [ "$TEST_SUITE" == "unit" ]; then
  log_info "Running unit tests..."

  for test in "$SCRIPT_DIR"/unit/*.sh; do
    if [ -f "$test" ]; then
      test_name=$(basename "$test" .sh)
      if [ $PARALLEL -eq 0 ]; then
        run_test "unit-$test_name" "$test" || true
      else
        wait_for_slot
        run_test "unit-$test_name" "$test" &
        ACTIVE_PIDS+=($!)
      fi
    fi
  done
  drain_workers
fi

# Run integration tests
if [ "$TEST_SUITE" == "all" ] || [ "$TEST_SUITE" == "integration" ]; then
  log_info "Running integration tests..."

  for test in "$SCRIPT_DIR"/integration/*.sh; do
    if [ -f "$test" ]; then
      test_name=$(basename "$test" .sh)
      if [ $PARALLEL -eq 0 ]; then
        run_test "integration-$test_name" "$test" || true
      else
        wait_for_slot
        run_test "integration-$test_name" "$test" &
        ACTIVE_PIDS+=($!)
      fi
    fi
  done
  drain_workers
fi

# Run system tests
if [ "$TEST_SUITE" == "all" ] || [ "$TEST_SUITE" == "system" ]; then
  log_info "Running system tests..."

  for test in "$SCRIPT_DIR"/system/*.sh; do
    if [ -f "$test" ]; then
      test_name=$(basename "$test" .sh)
      # System tests run serially due to QEMU resource usage
      run_test "system-$test_name" "$test" || true
    fi
  done
fi

# Run performance tests
if [ "$TEST_SUITE" == "all" ] || [ "$TEST_SUITE" == "perf" ]; then
  log_info "Running performance tests..."

  for test in "$SCRIPT_DIR"/perf/*.sh; do
    if [ -f "$test" ]; then
      test_name=$(basename "$test" .sh)
      if [ $PARALLEL -eq 0 ]; then
        run_test "perf-$test_name" "$test" || true
      else
        wait_for_slot
        run_test "perf-$test_name" "$test" &
        ACTIVE_PIDS+=($!)
      fi
    fi
  done
  drain_workers
fi

# Run stress tests
if [ "$TEST_SUITE" == "all" ] || [ "$TEST_SUITE" == "stress" ]; then
  log_info "Running stress tests..."

  for test in "$SCRIPT_DIR"/stress/*.sh; do
    if [ -f "$test" ]; then
      test_name=$(basename "$test" .sh)
      # Stress tests run serially to avoid resource contention
      run_test "stress-$test_name" "$test" || true
    fi
  done
fi

# Tally parallel subshell results before reporting
recount_results

# Calculate duration
END_TIME=$(date +%s)
DURATION=$((END_TIME - START_TIME))

# XML-escape attribute values
xml_escape_attr() {
  printf '%s' "$1" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g' -e 's/"/\&quot;/g' -e "s/'/\&apos;/g"
}

# Generate JUnit XML report
generate_junit_report() {
  local xml_file="$OUTPUT_DIR/junit-report.xml"
  local esc_suite
  esc_suite="$(xml_escape_attr "$TEST_SUITE")"

  cat > "$xml_file" << EOF
<?xml version="1.0" encoding="UTF-8"?>
<testsuites name="home-os" tests="$TOTAL_TESTS" failures="$FAILED_TESTS" skipped="$SKIPPED_TESTS" time="$DURATION">
  <testsuite name="$esc_suite" tests="$TOTAL_TESTS" failures="$FAILED_TESTS" skipped="$SKIPPED_TESTS" time="$DURATION">
EOF

  for status_file in "$OUTPUT_DIR"/*.status; do
    if [ -f "$status_file" ]; then
      local test_name esc_name
      test_name=$(basename "$status_file" .status)
      esc_name="$(xml_escape_attr "$test_name")"
      local log_file="$OUTPUT_DIR/${test_name}.log"
      local status_val
      status_val="$(cat "$status_file")"

      if [ "$status_val" != "PASS" ]; then
        echo "    <testcase name=\"$esc_name\" time=\"0\">" >> "$xml_file"
        echo "      <failure message=\"Test failed\">" >> "$xml_file"
        if [ -f "$log_file" ]; then
          # Strip ANSI escape sequences and non-XML 1.0 control chars before XML escaping
          sed -E $'s/\x1b\\[[0-9;]*[A-Za-z]//g' "$log_file" \
            | LC_ALL=C tr -d '\000-\010\013\014\016-\037' \
            | sed 's/&/\&amp;/g; s/</\&lt;/g; s/>/\&gt;/g' >> "$xml_file"
        fi
        echo "      </failure>" >> "$xml_file"
        echo "    </testcase>" >> "$xml_file"
      else
        echo "    <testcase name=\"$esc_name\" time=\"0\"/>" >> "$xml_file"
      fi
    fi
  done

  cat >> "$xml_file" << EOF
  </testsuite>
</testsuites>
EOF

  log_info "JUnit report: $xml_file"
}

generate_junit_report

# Print summary
echo ""
echo "=========================================="
echo "Test Summary"
echo "=========================================="
echo "Total:   $TOTAL_TESTS"
echo -e "Passed:  ${GREEN}$PASSED_TESTS${NC}"
echo -e "Failed:  ${RED}$FAILED_TESTS${NC}"
echo -e "Skipped: ${YELLOW}$SKIPPED_TESTS${NC}"
echo "Duration: ${DURATION}s"
echo "=========================================="

# Exit with appropriate code
if [ $FAILED_TESTS -gt 0 ]; then
  exit 1
else
  exit 0
fi
