#!/bin/bash
# HomeOS Raspberry Pi Stress Test
#
# Runs comprehensive stress tests on Pi hardware
#
# Usage: ./pi_stress_test.sh --model=pi4|pi5 [--duration=SECONDS]

set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(dirname "$(dirname "$SCRIPT_DIR")")"
RESULTS_DIR="$PROJECT_ROOT/test-results"

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'

PI_MODEL="pi4"
DURATION=60

while [[ $# -gt 0 ]]; do
    case $1 in
        --model=*) PI_MODEL="${1#*=}"; shift ;;
        --duration=*) DURATION="${1#*=}"; shift ;;
        *) shift ;;
    esac
done

if [[ ! "$DURATION" =~ ^[0-9]+$ ]] || (( DURATION <= 0 )); then
    echo "Error: --duration must be a positive integer (got '$DURATION')" >&2
    exit 1
fi

log_info() { echo -e "${BLUE}[INFO]${NC} $1"; }
log_pass() { echo -e "${GREEN}[PASS]${NC} $1"; }
log_fail() { echo -e "${RED}[FAIL]${NC} $1"; }
log_warn() { echo -e "${YELLOW}[WARN]${NC} $1"; }

mkdir -p "$RESULTS_DIR"
WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/home-os-stress.XXXXXX")"
MONITOR_PID=""
WORKER_PIDS=()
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
cleanup_stress() {
    local p
    reap_pid "${MONITOR_PID:-}"
    for p in "${WORKER_PIDS[@]+"${WORKER_PIDS[@]}"}"; do
        reap_pid "$p"
    done
    WORKER_PIDS=()
    rm -rf "$WORK_DIR"
}
trap cleanup_stress EXIT INT TERM

echo ""
echo -e "${BLUE}========================================${NC}"
echo -e "${BLUE}HomeOS Raspberry Pi Stress Test${NC}"
echo -e "${BLUE}========================================${NC}"
echo ""
echo "Model: $PI_MODEL"
echo "Duration: ${DURATION}s"
echo ""

# ============================================================================
# Monitoring Functions
# ============================================================================

get_temp() {
    if [ -f /sys/class/thermal/thermal_zone0/temp ]; then
        local temp
        temp=$(cat /sys/class/thermal/thermal_zone0/temp)
        echo $((temp / 1000))
    else
        echo "N/A"
    fi
}

get_freq() {
    if [ -f /sys/devices/system/cpu/cpu0/cpufreq/scaling_cur_freq ]; then
        local freq
        freq=$(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_cur_freq)
        echo $((freq / 1000))
    else
        echo "N/A"
    fi
}

get_throttle_status() {
    if command -v vcgencmd &>/dev/null; then
        vcgencmd get_throttled 2>/dev/null | cut -d= -f2
    else
        echo "N/A"
    fi
}

monitor_system() {
    local log_file="$RESULTS_DIR/stress_monitor.log"
    local interval=5

    echo "Time,Temp_C,Freq_MHz,Throttle,Load" > "$log_file"

    local start_time now elapsed temp freq throttle load
    start_time=$(date +%s)
    while true; do
        now=$(date +%s)
        elapsed=$((now - start_time))

        if [ "$elapsed" -ge "$DURATION" ]; then
            break
        fi

        temp=$(get_temp)
        freq=$(get_freq)
        throttle=$(get_throttle_status)
        load=$(awk '{print $1}' /proc/loadavg)

        echo "${elapsed},${temp},${freq},${throttle},${load}" >> "$log_file"
        sleep $interval
    done
}

# ============================================================================
# Stress Tests
# ============================================================================

stress_cpu() {
    log_info "Starting CPU stress test..."

    local num_cores
    num_cores=$(nproc 2>/dev/null || sysctl -n hw.ncpu 2>/dev/null || echo 1)
    local has_bc=0
    if command -v bc >/dev/null 2>&1; then
        has_bc=1
    elif ! command -v python3 >/dev/null 2>&1; then
        log_fail "Neither 'bc' nor 'python3' available for CPU stress workload"
        return 1
    fi
    local pids=()
    local i

    # Start CPU stress processes
    for ((i = 1; i <= num_cores; i++)); do
        if [ "$has_bc" -eq 1 ]; then
            (
                end_time=$(($(date +%s) + DURATION))
                while [ "$(date +%s)" -lt "$end_time" ]; do
                    echo "scale=1000; 4*a(1)" | bc -l > /dev/null 2>&1 || exit 1
                done
            ) &
        else
            python3 - "$DURATION" <<'PYCPU' &
import math, sys, time
end = time.monotonic() + float(sys.argv[1])
acc = 0.0
while time.monotonic() < end:
    for k in range(1, 5000):
        acc += math.sqrt(k)
PYCPU
        fi
        local wpid=$!
        pids+=("$wpid")
        WORKER_PIDS+=("$wpid")
    done

    log_info "Running $num_cores CPU stress processes for ${DURATION}s..."

    local failed=0
    for pid in "${pids[@]}"; do
        if ! wait "$pid"; then
            failed=1
        fi
    done

    if [ "$failed" -ne 0 ]; then
        log_fail "CPU stress worker exited with an error"
        return 1
    fi
    log_pass "CPU stress completed"
}

stress_memory() {
    log_info "Starting memory stress test..."

    local mem_total
    mem_total=$(grep MemTotal /proc/meminfo 2>/dev/null | awk '{print $2}' || true)
    mem_total="${mem_total:-262144}"
    local test_size=$((mem_total / 4))  # Use 25% of RAM
    local test_mb=$((test_size / 1024))
    [ "$test_mb" -lt 1 ] && test_mb=1

    log_info "Allocating ${test_mb}MB..."

    local file="$WORK_DIR/stress_mem_$$"
    (
        trap 'kill "$inner_dd" 2>/dev/null || true; rm -f "$file"; exit 0' TERM INT
        dd if=/dev/zero of=/dev/null bs=1048576 count="$test_mb" 2>/dev/null &
        inner_dd=$!
        dd if=/dev/zero of="$file" bs=1048576 count="$test_mb" 2>/dev/null || exit 1
        sync
        dd if="$file" of=/dev/null bs=1048576 2>/dev/null || exit 1
        rm -f "$file"
        kill "$inner_dd" 2>/dev/null || true
        wait "$inner_dd" 2>/dev/null || true
    ) &
    local mem_pid=$!
    WORKER_PIDS+=("$mem_pid")

    local wait_secs=$(( DURATION / 2 ))
    [ "$wait_secs" -lt 1 ] && wait_secs=1
    local elapsed=0
    local mem_rc=0
    local exited_early=0
    while [ "$elapsed" -lt "$wait_secs" ]; do
        if ! kill -0 "$mem_pid" 2>/dev/null; then
            wait "$mem_pid" || mem_rc=$?
            exited_early=1
            break
        fi
        sleep 1
        elapsed=$((elapsed + 1))
    done

    if [ "$exited_early" -eq 0 ]; then
        if kill -0 "$mem_pid" 2>/dev/null; then
            reap_pid "$mem_pid"
        else
            wait "$mem_pid" || mem_rc=$?
        fi
    fi
    rm -f "$file"

    if [ "$mem_rc" -ne 0 ]; then
        log_fail "Memory stress worker failed (rc=$mem_rc)"
        return 1
    fi

    log_pass "Memory stress completed"
}

stress_io() {
    log_info "Starting I/O stress test..."

    local test_dir="$WORK_DIR/io-stress"
    mkdir -p "$test_dir"

    (
        end_time=$(($(date +%s) + DURATION / 2))
        while [ "$(date +%s)" -lt "$end_time" ]; do
            dd if=/dev/zero of="$test_dir/test_$$" bs=1048576 count=10 2>/dev/null || exit 1
            sync
            dd if="$test_dir/test_$$" of=/dev/null bs=1048576 2>/dev/null || exit 1
            rm -f "$test_dir/test_$$"
        done
    ) &
    local io_pid=$!
    WORKER_PIDS+=("$io_pid")

    local rc=0
    wait "$io_pid" || rc=$?
    rm -rf "$test_dir"

    if [ "$rc" -ne 0 ]; then
        log_fail "I/O stress worker failed (rc=$rc)"
        return 1
    fi
    log_pass "I/O stress completed"
}

stress_mixed() {
    log_info "Starting mixed workload stress test..."

    local half_duration=$((DURATION / 2))
    [ "$half_duration" -lt 1 ] && half_duration=1

    local has_bc=0
    command -v bc >/dev/null 2>&1 && has_bc=1

    # CPU stress (background)
    if [ "$has_bc" -eq 1 ]; then
        (
            end_time=$(($(date +%s) + half_duration))
            while [ "$(date +%s)" -lt "$end_time" ]; do
                echo "scale=500; 4*a(1)" | bc -l > /dev/null 2>&1 || exit 1
            done
        ) &
    elif command -v python3 >/dev/null 2>&1; then
        python3 - "$half_duration" <<'PYMIX' &
import math, sys, time
end = time.monotonic() + float(sys.argv[1])
acc = 0.0
while time.monotonic() < end:
    for k in range(1, 5000):
        acc += math.sqrt(k)
PYMIX
    else
        (
            end_time=$(($(date +%s) + half_duration))
            acc=0
            while [ "$(date +%s)" -lt "$end_time" ]; do
                acc=$(( (acc + 1) % 1000003 ))
            done
        ) &
    fi
    local cpu_pid=$!
    WORKER_PIDS+=("$cpu_pid")

    # Memory operations (background)
    (
        for ((i = 1; i <= 10; i++)); do
            dd if=/dev/zero of="$WORK_DIR/mem_test_$i" bs=1048576 count=10 2>/dev/null || exit 1
            sleep 1
        done
        rm -f "$WORK_DIR"/mem_test_* 2>/dev/null
    ) &
    local mem_pid=$!
    WORKER_PIDS+=("$mem_pid")

    # I/O operations (background)
    (
        for ((i = 1; i <= 10; i++)); do
            dd if=/dev/urandom of="$WORK_DIR/io_test" bs=1048576 count=1 2>/dev/null || exit 1
            sync
            cat "$WORK_DIR/io_test" > /dev/null 2>/dev/null || exit 1
            rm -f "$WORK_DIR/io_test" 2>/dev/null
            sleep 1
        done
    ) &
    local io_pid=$!
    WORKER_PIDS+=("$io_pid")

    local failed=0
    wait "$cpu_pid" || failed=1
    wait "$mem_pid" || failed=1
    wait "$io_pid" || failed=1

    if [ "$failed" -ne 0 ]; then
        log_fail "Mixed stress workload encountered worker failure"
        return 1
    fi
    log_pass "Mixed stress completed"
}

# ============================================================================
# Run Tests
# ============================================================================

# Start system monitor in background
monitor_system &
MONITOR_PID=$!

# Initial state
log_info "Initial state:"
log_info "  Temperature: $(get_temp)°C"
log_info "  Frequency: $(get_freq)MHz"
log_info "  Throttle: $(get_throttle_status)"

echo ""

# Run stress tests
TESTS_PASSED=0
TESTS_FAILED=0

if stress_cpu; then
    TESTS_PASSED=$((TESTS_PASSED + 1))
else
    TESTS_FAILED=$((TESTS_FAILED + 1))
fi

# Check for thermal throttling / overheat
TEMP=$(get_temp)
if [[ "$TEMP" =~ ^[0-9]+$ ]] && [ "$TEMP" -gt 85 ]; then
    log_fail "Critical overheat detected after CPU stress: ${TEMP}°C (>85°C)"
    TESTS_FAILED=$((TESTS_FAILED + 1))
    log_info "Cooling down..."
    sleep 30
fi

if stress_memory; then
    TESTS_PASSED=$((TESTS_PASSED + 1))
else
    TESTS_FAILED=$((TESTS_FAILED + 1))
fi

if stress_io; then
    TESTS_PASSED=$((TESTS_PASSED + 1))
else
    TESTS_FAILED=$((TESTS_FAILED + 1))
fi

if stress_mixed; then
    TESTS_PASSED=$((TESTS_PASSED + 1))
else
    TESTS_FAILED=$((TESTS_FAILED + 1))
fi

# Stop monitor
reap_pid "$MONITOR_PID"
MONITOR_PID=""

# ============================================================================
# Analysis
# ============================================================================

echo ""
log_info "Analyzing results..."

# Final state
log_info "Final state:"
log_info "  Temperature: $(get_temp)°C"
log_info "  Frequency: $(get_freq)MHz"
log_info "  Throttle: $(get_throttle_status)"

# Check for throttling
THROTTLE=$(get_throttle_status)
if [ "$THROTTLE" != "N/A" ] && [ "$THROTTLE" != "0x0" ] && [ -n "$THROTTLE" ]; then
    log_fail "Hardware throttling detected: $THROTTLE"
    log_warn "  0x1 = Under-voltage"
    log_warn "  0x2 = Arm frequency capped"
    log_warn "  0x4 = Currently throttled"
    log_warn "  0x8 = Soft temperature limit"
    TESTS_FAILED=$((TESTS_FAILED + 1))
fi

# Analyze monitor log
if [ -f "$RESULTS_DIR/stress_monitor.log" ]; then
    max_temp=$(tail -n +2 "$RESULTS_DIR/stress_monitor.log" | cut -d, -f2 | sort -n | tail -1 || true)
    min_freq=$(tail -n +2 "$RESULTS_DIR/stress_monitor.log" | cut -d, -f3 | sort -n | head -1 || true)

    log_info "Peak temperature: ${max_temp}°C"
    log_info "Minimum frequency: ${min_freq}MHz"

    if [[ "$max_temp" =~ ^[0-9]+$ ]] && [ "$max_temp" -lt 80 ]; then
        log_pass "Temperature stayed below 80°C"
    elif [[ "$max_temp" =~ ^[0-9]+$ ]] && [ "$max_temp" -ge 85 ]; then
        log_fail "Peak temperature exceeded critical threshold: ${max_temp}°C (>=85°C)"
        TESTS_FAILED=$((TESTS_FAILED + 1))
    elif [[ "$max_temp" =~ ^[0-9]+$ ]]; then
        log_warn "Temperature exceeded 80°C (${max_temp}°C)"
    fi
fi

# ============================================================================
# Summary
# ============================================================================

echo ""
echo -e "${BLUE}========================================${NC}"
echo -e "${BLUE}Stress Test Summary${NC}"
echo -e "${BLUE}========================================${NC}"
echo ""
echo -e "Passed: ${GREEN}$TESTS_PASSED${NC}"
echo -e "Failed: ${RED}$TESTS_FAILED${NC}"
echo ""

rm -f "$RESULTS_DIR/PASSED" "$RESULTS_DIR/FAILED" "$RESULTS_DIR/stress-PASSED" "$RESULTS_DIR/stress-FAILED"
if [ $TESTS_FAILED -eq 0 ]; then
    touch "$RESULTS_DIR/PASSED" "$RESULTS_DIR/stress-PASSED"
    echo -e "${GREEN}Stress test PASSED${NC}"
    exit 0
else
    touch "$RESULTS_DIR/FAILED" "$RESULTS_DIR/stress-FAILED"
    echo -e "${RED}Stress test FAILED${NC}"
    exit 1
fi
