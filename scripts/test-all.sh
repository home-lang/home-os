#!/bin/bash
# HomeOS - Comprehensive Testing Framework
# Tests all 210+ kernel modules

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

# Auto-discover Home compiler if HOME_COMPILER is not already set
HOME_COMPILER="${HOME_COMPILER:-}"
if [ -z "$HOME_COMPILER" ]; then
    for root in "${HOME_REPO:-}" "$PROJECT_ROOT/../home" "$PROJECT_ROOT/../lang"; do
        [ -z "$root" ] && continue
        if [ -x "$root/zig-out/bin/home" ]; then HOME_COMPILER="$root/zig-out/bin/home"; break; fi
    done
fi

TMP_TEST_DIR="$(mktemp -d "${TMPDIR:-/tmp}/homeos-test-all.XXXXXX")"
trap 'rm -rf "$TMP_TEST_DIR"' EXIT INT TERM

# Colors
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'

echo -e "${BLUE}╔════════════════════════════════════════╗${NC}"
echo -e "${BLUE}║      HomeOS Testing Framework          ║${NC}"
echo -e "${BLUE}║      Testing 210+ Kernel Modules        ║${NC}"
echo -e "${BLUE}╚════════════════════════════════════════╝${NC}"
echo ""

TESTS_PASSED=0
TESTS_FAILED=0
TESTS_SKIPPED=0

# Compile a module and require the backend to lower all of it.
#
# This used to print PASS when the file merely existed, which is how
# crypto/sha256 sat here reporting success for as long as it has existed while
# computing wrong digests. Existence is not a test, and a suite that says
# "87/87 passed" when it has run nothing is worse than no suite: it is cited as
# evidence.
#
# Compiling is still a weak check — it catches nothing about behaviour — so it
# is named for what it does. Behavioural checks belong in the boot gate, where
# scripts/boot-milestones.txt drives real inputs through real code and compares
# against published vectors.
test_module() {
    local module=$1
    local test_name=$2
    echo -n "  Compiling ${module} (${test_name})... "

    local src="$PROJECT_ROOT/kernel/src/${module}.home"
    if [ ! -f "$src" ]; then
        echo -e "${YELLOW}SKIP${NC} (file not found)"
        TESTS_SKIPPED=$((TESTS_SKIPPED + 1))
        return
    fi

    if [ -z "${HOME_COMPILER:-}" ] || [ ! -x "${HOME_COMPILER:-}" ]; then
        echo -e "${RED}FAIL${NC} (HOME_COMPILER not found)"
        TESTS_FAILED=$((TESTS_FAILED + 1))
        return
    fi

    local out="$TMP_TEST_DIR/out.s"
    rm -f "$out"
    if "$HOME_COMPILER" build "$src" --kernel -o "$out" >/dev/null 2>&1 &&
       [ -s "$out" ] &&
       ! grep -qE '# (ERROR|unsupported)' "$out"; then
        echo -e "${GREEN}PASS${NC}"
        TESTS_PASSED=$((TESTS_PASSED + 1))
    else
        echo -e "${RED}FAIL${NC}"
        # Name what the backend could not lower, rather than only that it did
        # not work.
        # Unanchored, matching scripts/mvk-compiles.sh. The backend indents
        # some markers, and an anchored pattern reads those as a clean
        # compile — which is the same shape of hole this function replaced.
        grep -m3 -E '# (ERROR|unsupported)' "$out" 2>/dev/null | sed 's/^/      /' || true
        TESTS_FAILED=$((TESTS_FAILED + 1))
    fi
    rm -f "$out"
}

# ============================================================================
# Test Suite 1: Core Kernel
# ============================================================================

echo -e "${YELLOW}=== Test Suite 1: Core Kernel ===${NC}"
test_module "core/foundation" "Foundation initialization"
test_module "core/memory" "Memory allocation/deallocation"
test_module "core/process" "Process creation/termination"
test_module "core/filesystem" "VFS operations"
echo ""

# ============================================================================
# Test Suite 2: Memory Management
# ============================================================================

echo -e "${YELLOW}=== Test Suite 2: Memory Management ===${NC}"
test_module "mm/slab" "Slab allocator"
test_module "mm/vmalloc" "Virtual memory allocation"
test_module "mm/swap" "Swap operations"
test_module "mm/oom" "OOM killer logic"
test_module "mm/memcg" "Memory control groups"
test_module "heap" "Heap operations"
test_module "pmm" "Physical memory manager"
test_module "vmm" "Virtual memory manager"
echo ""

# ============================================================================
# Test Suite 3: Process & Scheduling
# ============================================================================

echo -e "${YELLOW}=== Test Suite 3: Process & Scheduling ===${NC}"
test_module "sched/cfs" "CFS scheduler fairness"
test_module "sched/rt" "RT scheduler latency"
test_module "sys/syscall" "System call interface"
test_module "ipc/pipe" "Pipe communication"
test_module "ipc/msgqueue" "Message queue operations"
test_module "ipc/shm" "Shared memory access"
echo ""

# ============================================================================
# Test Suite 4: File Systems
# ============================================================================

echo -e "${YELLOW}=== Test Suite 4: File Systems ===${NC}"
test_module "fs/fat32" "FAT32 read/write"
test_module "fs/ext2" "ext2 operations"
test_module "fs/ntfs" "NTFS compatibility"
test_module "fs/btrfs" "Btrfs features"
test_module "fs/exfat" "exFAT support"
test_module "fs/iso9660" "CD-ROM reading"
test_module "fs/procfs" "procfs entries"
test_module "fs/sysfs" "sysfs hierarchy"
test_module "fs/tmpfs" "tmpfs operations"
test_module "fs/devfs" "Device nodes"
echo ""

# ============================================================================
# Test Suite 5: Networking
# ============================================================================

echo -e "${YELLOW}=== Test Suite 5: Networking ===${NC}"
test_module "net/tcp" "TCP connection handling"
test_module "net/udp" "UDP packet sending"
test_module "net/ipv6" "IPv6 addressing"
test_module "net/icmp" "ICMP ping"
test_module "net/arp" "ARP resolution"
test_module "net/dhcp" "DHCP lease"
test_module "net/dns" "DNS query"
test_module "net/http" "HTTP request/response"
test_module "net/tls" "TLS handshake"
test_module "net/websocket" "WebSocket connection"
test_module "net/smb" "SMB file access"
test_module "net/nfs" "NFS mount"
test_module "net/mqtt" "MQTT publish/subscribe"
test_module "net/coap" "CoAP requests"
test_module "net/nfc" "NFC communication"
test_module "net/qos" "QoS priority"
test_module "net/netfilter" "Firewall rules"
echo ""

# ============================================================================
# Test Suite 6: Hardware Drivers
# ============================================================================

echo -e "${YELLOW}=== Test Suite 6: Hardware Drivers ===${NC}"

# Storage
echo -e "  ${BLUE}Storage Drivers:${NC}"
test_module "drivers/ata" "ATA disk detection"
test_module "drivers/ahci" "AHCI initialization"
test_module "drivers/nvme" "NVMe commands"
test_module "drivers/raid" "RAID rebuild"
test_module "drivers/cdrom" "CD-ROM reading"

# Input
echo -e "  ${BLUE}Input Drivers:${NC}"
test_module "drivers/keyboard" "Keyboard input"
test_module "drivers/mouse" "Mouse movement"
test_module "drivers/touchpad" "Touchpad gestures"
test_module "drivers/gamepad" "Gamepad buttons"

# Network
echo -e "  ${BLUE}Network Drivers:${NC}"
test_module "drivers/e1000" "E1000 packet TX/RX"
test_module "drivers/wifi" "WiFi scanning"
test_module "drivers/bluetooth" "Bluetooth pairing"

# USB
echo -e "  ${BLUE}USB Drivers:${NC}"
test_module "drivers/usb" "USB enumeration"
test_module "drivers/xhci" "XHCI transfers"

# Video
echo -e "  ${BLUE}Video Drivers:${NC}"
test_module "drivers/vga_graphics" "VGA text mode"
test_module "drivers/framebuffer" "Framebuffer drawing"
test_module "drivers/gpu" "GPU acceleration"

# System
echo -e "  ${BLUE}System Drivers:${NC}"
test_module "drivers/pci" "PCI device scan"
test_module "drivers/acpi" "ACPI table parsing"
test_module "drivers/rtc" "RTC read/write"
test_module "drivers/timer" "Timer interrupts"

# Peripherals
echo -e "  ${BLUE}Peripheral Drivers:${NC}"
test_module "drivers/gpio" "GPIO pin control"
test_module "drivers/i2c" "I2C communication"
test_module "drivers/spi" "SPI transfers"
test_module "drivers/audio" "Audio playback"

# Power/Security
echo -e "  ${BLUE}Power & Security:${NC}"
test_module "drivers/battery" "Battery status"
test_module "drivers/tpm" "TPM operations"
test_module "drivers/fingerprint" "Fingerprint scan"

echo ""

# ============================================================================
# Test Suite 7: Advanced Features
# ============================================================================

echo -e "${YELLOW}=== Test Suite 7: Advanced Features ===${NC}"
test_module "crypto/aes" "AES encryption/decryption"
test_module "crypto/rsa" "RSA key operations"
test_module "crypto/sha256" "SHA-256 hashing"
test_module "video/opengl" "OpenGL context"
test_module "video/vulkan" "Vulkan initialization"
test_module "video/compositor" "Window compositing"
test_module "power/pm" "Power state transitions"
test_module "ui/theme_manager" "Theme switching"
test_module "gaming/compatibility" "Game API emulation"
echo ""

# ============================================================================
# Integration Tests
# ============================================================================

echo -e "${YELLOW}=== Integration Tests ===${NC}"
test_module "kernel_main" "Full kernel initialization"
test_module "integration" "Pantry/Den/Craft integration"
echo ""

# ============================================================================
# Platform-Specific Tests
# ============================================================================

echo -e "${YELLOW}=== Platform Tests ===${NC}"
test_module "rpi5_main" "Raspberry Pi 5 boot"
test_module "multiboot2" "Multiboot2 compliance"
test_module "idt" "IDT setup"
echo ""

# ============================================================================
# Results Summary
# ============================================================================

TOTAL_TESTS=$((TESTS_PASSED + TESTS_FAILED + TESTS_SKIPPED))

echo -e "${GREEN}╔════════════════════════════════════════╗${NC}"
echo -e "${GREEN}║        Test Results                    ║${NC}"
echo -e "${GREEN}╚════════════════════════════════════════╝${NC}"
echo ""
echo -e "${BLUE}Total Tests Run: ${TOTAL_TESTS}${NC}"
echo -e "${GREEN}  Passed: ${TESTS_PASSED}${NC}"
if [ $TESTS_FAILED -gt 0 ]; then
    echo -e "${RED}  Failed: ${TESTS_FAILED}${NC}"
else
    echo -e "  Failed: ${TESTS_FAILED}"
fi
if [ $TESTS_SKIPPED -gt 0 ]; then
    echo -e "${YELLOW}  Skipped: ${TESTS_SKIPPED}${NC}"
else
    echo -e "  Skipped: ${TESTS_SKIPPED}"
fi
echo ""

if [ $TESTS_FAILED -eq 0 ] && [ $TESTS_PASSED -gt 0 ]; then
    echo -e "${GREEN}✓ All tests passed!${NC}"
    exit 0
elif [ $TESTS_PASSED -eq 0 ]; then
    echo -e "${RED}✗ No tests passed (passed=0, skipped=${TESTS_SKIPPED})${NC}"
    exit 1
else
    echo -e "${RED}✗ Some tests failed${NC}"
    exit 1
fi
