#!/bin/bash
# Security Audit Script for home-os
# Performs comprehensive security checks on the kernel codebase

set -euo pipefail

REPO_ROOT=$(git rev-parse --show-toplevel)
KERNEL_SRC="$REPO_ROOT/kernel/src"
mkdir -p "$REPO_ROOT/build"
REPORT_FILE="${REPORT_FILE:-$REPO_ROOT/build/security-report.md}"

# Capture comment-stripped kernel lines once using a string-aware stripper that
# preserves string/char literals (e.g. "https://...") while removing both // and
# /* ... */ comments, so all checks scan real code and grep -qE never triggers
# SIGPIPE (141) under `set -o pipefail`.
CODE_LINES_TMP="$(mktemp)"
trap 'rm -f "$CODE_LINES_TMP"' EXIT INT TERM
python3 - "$KERNEL_SRC" "$CODE_LINES_TMP" << 'PYSTRIP'
import os, sys

src_root, out_path = sys.argv[1], sys.argv[2]

def strip_comments(text: str) -> str:
    out = []
    i = 0
    n = len(text)
    in_str = False
    in_char = False
    in_line = False
    in_block = False
    while i < n:
        c = text[i]
        nxt = text[i + 1] if i + 1 < n else ""
        if in_line:
            if c == "\n":
                in_line = False
                out.append(c)
            i += 1
            continue
        if in_block:
            if c == "*" and nxt == "/":
                in_block = False
                i += 2
            else:
                if c == "\n":
                    out.append("\n")
                i += 1
            continue
        if in_str:
            out.append(c)
            if c == "\\" and i + 1 < n:
                out.append(nxt)
                i += 2
                continue
            if c == '"':
                in_str = False
            i += 1
            continue
        if in_char:
            out.append(c)
            if c == "\\" and i + 1 < n:
                out.append(nxt)
                i += 2
                continue
            if c == "'":
                in_char = False
            i += 1
            continue
        if c == "/" and nxt == "/":
            in_line = True
            i += 2
            continue
        if c == "/" and nxt == "*":
            in_block = True
            i += 2
            continue
        if c == '"':
            in_str = True
            out.append(c)
            i += 1
            continue
        if c == "'":
            in_char = True
            out.append(c)
            i += 1
            continue
        out.append(c)
        i += 1
    return "".join(out)

with open(out_path, "w", encoding="utf-8", errors="replace") as out_f:
    for root, _, files in os.walk(src_root):
        for name in sorted(files):
            if name.endswith(".home"):
                path = os.path.join(root, name)
                with open(path, "r", encoding="utf-8", errors="replace") as f:
                    out_f.write(strip_comments(f.read()))
                    out_f.write("\n")
PYSTRIP

echo "=========================================="
echo "home-os Security Audit"
echo "=========================================="
echo ""

# Initialize report
AUDIT_TIMESTAMP="$(date -u +"%Y-%m-%d %H:%M:%S UTC")"
cat > "$REPORT_FILE" << EOF
# home-os Security Audit Report

Generated: $AUDIT_TIMESTAMP

## Executive Summary

This report provides a comprehensive security analysis of the home-os kernel.

EOF

# Function to add section to report
add_section() {
  echo "" >> "$REPORT_FILE"
  echo "## $1" >> "$REPORT_FILE"
  echo "" >> "$REPORT_FILE"
}

# Function to add finding
add_finding() {
  local severity=$1
  local title=$2
  local description=$3

  case $severity in
    CRITICAL) icon="🔴" ;;
    HIGH)     icon="🟠" ;;
    MEDIUM)   icon="🟡" ;;
    LOW)      icon="🟢" ;;
    INFO)     icon="ℹ️" ;;
    *)        icon="•" ;;
  esac

  echo "$icon **[$severity]** $title" >> "$REPORT_FILE"
  echo "" >> "$REPORT_FILE"
  echo "$description" >> "$REPORT_FILE"
  echo "" >> "$REPORT_FILE"
}

# Check 1: Unsafe code usage
echo "[1/10] Checking for unsafe code patterns..."
add_section "Unsafe Code Analysis"

UNSAFE_COUNT=$(grep -c "unsafe" "$CODE_LINES_TMP" || true)

if [ "$UNSAFE_COUNT" -gt 100 ]; then
  add_finding "HIGH" "Excessive Unsafe Code" \
    "Found $UNSAFE_COUNT instances of unsafe code. Review and minimize unsafe blocks."
elif [ "$UNSAFE_COUNT" -gt 50 ]; then
  add_finding "MEDIUM" "Moderate Unsafe Code" \
    "Found $UNSAFE_COUNT instances of unsafe code. Consider refactoring where possible."
else
  add_finding "LOW" "Minimal Unsafe Code" \
    "Found $UNSAFE_COUNT instances of unsafe code. This is acceptable for kernel development."
fi

# Check 2: Buffer overflow risks
echo "[2/10] Scanning for buffer overflow risks..."
add_section "Buffer Overflow Analysis"

# Check for unbounded string operations
STRCPY_COUNT=$(grep -cE "(str_copy|strcpy|memcpy)\(" "$CODE_LINES_TMP" || true)

if [ "$STRCPY_COUNT" -gt 0 ]; then
  add_finding "MEDIUM" "Unbounded String Operations" \
    "Found $STRCPY_COUNT potentially unbounded string/memory copy operations. Ensure bounds checking."
fi

# Check for fixed-size arrays
ARRAY_COUNT=$(grep -cE "\[[0-9]+\]u8" "$CODE_LINES_TMP" || true)
add_finding "INFO" "Fixed-Size Buffers" \
  "Found $ARRAY_COUNT fixed-size buffer declarations. Verify all have proper bounds checking."

# Check 3: Integer overflow risks
echo "[3/10] Checking for integer overflow vulnerabilities..."
add_section "Integer Overflow Analysis"

# Check for unchecked arithmetic
UNCHECKED_ARITH=$({ grep -E "(\+|\*|-) [0-9]+" "$CODE_LINES_TMP" || true; } | \
  { grep -v "overflow_check" || true; } | wc -l | tr -d ' ')

if [ "$UNCHECKED_ARITH" -gt 500 ]; then
  add_finding "MEDIUM" "Unchecked Arithmetic Operations" \
    "Found $UNCHECKED_ARITH arithmetic operations. Consider overflow checks for user-controlled values."
else
  add_finding "LOW" "Limited Unchecked Arithmetic" \
    "Found $UNCHECKED_ARITH arithmetic operations. Review critical paths for overflow safety."
fi

# Check 4: Null pointer dereferences
echo "[4/10] Scanning for null pointer dereferences..."
add_section "Null Pointer Analysis"

NULL_CHECKS=$(grep -cE "if .* (==|!=) 0 \{" "$CODE_LINES_TMP" || true)
POINTER_DEREFS=$(grep -cE "@as\(\*|\.\*" "$CODE_LINES_TMP" || true)

CHECK_RATIO=$(awk -v n="$NULL_CHECKS" -v p="$POINTER_DEREFS" 'BEGIN { if (p > 0) printf "%.2f", (n * 100.0) / p; else print "0.00" }')
add_finding "INFO" "Null Pointer Checking" \
  "Found $NULL_CHECKS null checks for $POINTER_DEREFS pointer dereferences (${CHECK_RATIO}% check ratio)."

# Check 5: Race conditions
echo "[5/10] Checking for potential race conditions..."
add_section "Race Condition Analysis"

SHARED_STATE=$(grep -cE "(static|var) [a-zA-Z_]+:" "$CODE_LINES_TMP" || true)
MUTEX_COUNT=$(grep -cE "(mutex|spinlock|atomic)" "$CODE_LINES_TMP" || true)

if [ "$SHARED_STATE" -gt "$MUTEX_COUNT" ]; then
  add_finding "MEDIUM" "Potentially Unprotected Shared State" \
    "Found $SHARED_STATE global variables but only $MUTEX_COUNT synchronization primitives. Review for race conditions."
else
  add_finding "LOW" "Adequate Synchronization" \
    "Synchronization primitives ($MUTEX_COUNT) appear sufficient for shared state ($SHARED_STATE)."
fi

# Check 6: Privilege escalation vectors
echo "[6/10] Analyzing privilege escalation vectors..."
add_section "Privilege Escalation Analysis"

# Check for syscall validation
SYSCALL_COUNT=$(grep -c "syscall_" "$CODE_LINES_TMP" || true)
VALIDATION_COUNT=$(grep -cE "(validate|check|verify).*user" "$CODE_LINES_TMP" || true)

if [ "$SYSCALL_COUNT" -gt 0 ] && [ "$VALIDATION_COUNT" -eq 0 ]; then
  add_finding "HIGH" "Missing Syscall Validation" \
    "Found $SYSCALL_COUNT syscall implementations but no user input validation. Add validation."
else
  add_finding "INFO" "Syscall Validation Present" \
    "Found $VALIDATION_COUNT validation checks for $SYSCALL_COUNT syscalls."
fi

# Check 7: Information disclosure
echo "[7/10] Checking for information disclosure risks..."
add_section "Information Disclosure Analysis"

# Check for kernel pointers being exposed
PRINT_PTR=$(grep -cE "(print|serial_write).*0x" "$CODE_LINES_TMP" || true)

if [ "$PRINT_PTR" -gt 20 ]; then
  add_finding "MEDIUM" "Potential Kernel Pointer Leaks" \
    "Found $PRINT_PTR instances of pointer printing. Consider %pK format specifier to avoid KASLR bypass."
else
  add_finding "LOW" "Limited Pointer Printing" \
    "Found $PRINT_PTR instances of pointer printing. Review for production builds."
fi

# Check 8: Stack protection
echo "[8/10] Verifying stack protection..."
add_section "Stack Protection Analysis"

STACK_CANARY=$(grep -cE "stack_canary|stack_guard" "$CODE_LINES_TMP" || true)

if [ "$STACK_CANARY" -eq 0 ]; then
  add_finding "HIGH" "Missing Stack Canaries" \
    "No stack canary implementation found. Add stack protection to prevent buffer overflow exploits."
else
  add_finding "LOW" "Stack Protection Implemented" \
    "Found $STACK_CANARY stack canary references. Stack protection appears implemented."
fi

# Check 9: KASLR and ASLR
echo "[9/10] Checking address space randomization..."
add_section "Address Space Randomization"

KASLR=$(grep -cE "kaslr|randomize.*base" "$CODE_LINES_TMP" || true)

if [ "$KASLR" -eq 0 ]; then
  add_finding "MEDIUM" "KASLR Not Implemented" \
    "Kernel Address Space Layout Randomization (KASLR) not found. Consider implementing for security."
else
  add_finding "LOW" "KASLR Implemented" \
    "Found $KASLR KASLR references. Address randomization appears implemented."
fi

# Check 10: Hardening features
echo "[10/10] Verifying kernel hardening features..."
add_section "Kernel Hardening Features"

HARDENING_FEATURES=0

if grep -qE "(fn|var|const)[[:space:]]+[a-zA-Z0-9_]*stack_canary" "$CODE_LINES_TMP"; then
  echo "- ✅ Stack canaries" >> "$REPORT_FILE"
  HARDENING_FEATURES=$((HARDENING_FEATURES + 1))
else
  echo "- ❌ Stack canaries" >> "$REPORT_FILE"
fi

if grep -qE "(fn|var|const)[[:space:]]+[a-zA-Z0-9_]*kaslr" "$CODE_LINES_TMP"; then
  echo "- ✅ KASLR" >> "$REPORT_FILE"
  HARDENING_FEATURES=$((HARDENING_FEATURES + 1))
else
  echo "- ❌ KASLR" >> "$REPORT_FILE"
fi

if grep -qE "(fn|var|const)[[:space:]]+[a-zA-Z0-9_]*(smep|smap|pxn|pan)" "$CODE_LINES_TMP"; then
  echo "- ✅ Privileged execute protection" >> "$REPORT_FILE"
  HARDENING_FEATURES=$((HARDENING_FEATURES + 1))
else
  echo "- ❌ Privileged execute protection" >> "$REPORT_FILE"
fi

if grep -qE "(fn|var|const)[[:space:]]+[a-zA-Z0-9_]*seccomp" "$CODE_LINES_TMP"; then
  echo "- ✅ Seccomp filtering" >> "$REPORT_FILE"
  HARDENING_FEATURES=$((HARDENING_FEATURES + 1))
else
  echo "- ❌ Seccomp filtering" >> "$REPORT_FILE"
fi

if grep -qE "(fn|var|const)[[:space:]]+[a-zA-Z0-9_]*(kasan|asan)" "$CODE_LINES_TMP"; then
  echo "- ✅ Address sanitizer" >> "$REPORT_FILE"
  HARDENING_FEATURES=$((HARDENING_FEATURES + 1))
else
  echo "- ❌ Address sanitizer" >> "$REPORT_FILE"
fi

if grep -qE "(fn|var|const)[[:space:]]+[a-zA-Z0-9_]*(write_protect|ro_after_init)" "$CODE_LINES_TMP"; then
  echo "- ✅ Write protection" >> "$REPORT_FILE"
  HARDENING_FEATURES=$((HARDENING_FEATURES + 1))
else
  echo "- ❌ Write protection" >> "$REPORT_FILE"
fi

echo "" >> "$REPORT_FILE"
echo "**Hardening Score:** $HARDENING_FEATURES / 6" >> "$REPORT_FILE"

if [ "$HARDENING_FEATURES" -lt 3 ]; then
  add_finding "HIGH" "Insufficient Kernel Hardening" \
    "Only $HARDENING_FEATURES/6 hardening features implemented. Improve security posture."
elif [ "$HARDENING_FEATURES" -lt 5 ]; then
  add_finding "MEDIUM" "Moderate Kernel Hardening" \
    "$HARDENING_FEATURES/6 hardening features implemented. Consider adding more protections."
else
  add_finding "LOW" "Strong Kernel Hardening" \
    "$HARDENING_FEATURES/6 hardening features implemented. Good security posture."
fi

# Summary statistics
add_section "Summary Statistics"

cat >> "$REPORT_FILE" << EOF
| Metric | Count |
|--------|-------|
| Unsafe code blocks | $UNSAFE_COUNT |
| String/memory copies | $STRCPY_COUNT |
| Fixed buffers | $ARRAY_COUNT |
| Null pointer checks | $NULL_CHECKS |
| Synchronization primitives | $MUTEX_COUNT |
| Syscall validations | $VALIDATION_COUNT |
| Hardening features | $HARDENING_FEATURES / 6 |

EOF

# Recommendations
add_section "Recommendations"

cat >> "$REPORT_FILE" << 'EOF'
1. **Minimize Unsafe Code**: Review and refactor unsafe blocks where possible
2. **Add Bounds Checking**: Ensure all buffer operations are bounds-checked
3. **Implement Stack Canaries**: Add stack overflow protection
4. **Enable KASLR**: Implement kernel address randomization
5. **Add Seccomp Filtering**: Restrict syscall surface for userspace
6. **Enable KASAN**: Use address sanitizer during development
7. **Validate User Input**: Add comprehensive syscall parameter validation
8. **Protect Critical Data**: Mark read-only data as immutable
9. **Audit Synchronization**: Review shared state for race conditions
10. **Regular Security Reviews**: Conduct quarterly security audits

EOF

echo ""
echo "=========================================="
echo "Security Audit Complete"
echo "=========================================="
echo ""
echo "Report saved to: $REPORT_FILE"
echo ""

# Display critical/high findings
CRITICAL_COUNT=$(grep -c "🔴 \*\*\[CRITICAL\]" "$REPORT_FILE" || true)
HIGH_COUNT=$(grep -c "🟠 \*\*\[HIGH\]" "$REPORT_FILE" || true)
CRITICAL_COUNT="${CRITICAL_COUNT:-0}"
HIGH_COUNT="${HIGH_COUNT:-0}"

if [ "$CRITICAL_COUNT" -gt 0 ] || [ "$HIGH_COUNT" -gt 0 ]; then
  echo "⚠️  Security Issues Found:"
  echo "   Critical: $CRITICAL_COUNT"
  echo "   High:     $HIGH_COUNT"
  echo ""
  echo "Review $REPORT_FILE for details."
  exit 1
else
  echo "✅ No critical or high-severity issues found"
  exit 0
fi
