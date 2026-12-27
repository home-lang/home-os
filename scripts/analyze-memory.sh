#!/bin/bash
# Memory Analysis Script for home-os
# Analyzes kernel binary size and memory usage

set -e

KERNEL=$1

if [ -z "$KERNEL" ]; then
  echo "Usage: $0 <kernel-elf-file>"
  exit 1
fi

if [ ! -f "$KERNEL" ]; then
  echo "Error: Kernel file not found: $KERNEL"
  exit 1
fi

READELF=""
if command -v readelf >/dev/null 2>&1; then
  READELF="readelf"
elif command -v llvm-readelf >/dev/null 2>&1; then
  READELF="llvm-readelf"
else
  echo "Error: readelf (or llvm-readelf) is required to analyze ELF sections" >&2
  exit 1
fi

echo "=========================================="
echo "home-os Memory Analysis"
echo "=========================================="
echo ""

# Overall size
echo "Binary Size Summary:"
if command -v size >/dev/null 2>&1; then
  size "$KERNEL" || true
fi
echo ""

# Capture section headers up front so readelf failure cannot be masked by process substitution
SECTION_HEADERS="$("$READELF" -SW "$KERNEL")" || {
  echo "Error: $READELF -SW failed on $KERNEL" >&2
  exit 1
}
SYMBOLS_TABLE="$("$READELF" -sW "$KERNEL")" || {
  echo "Error: $READELF -sW failed on $KERNEL" >&2
  exit 1
}

# Section breakdown (portable awk without GNU-only strtonum, using readelf -SW for single-line rows)
# Sum ALL ALLOC ('A' flag) sections so .multiboot, .vectors, .idt, .tdata, .tbss, .stack,
# .page_tables, etc. are included in runtime/disk totals.
echo "Section Details:"
read -r TEXT_SIZE RODATA_SIZE DATA_SIZE BSS_SIZE OTHER_ALLOC_SIZE TOTAL_RUNTIME TOTAL_DISK < <(
  printf '%s\n' "$SECTION_HEADERS" | awk '
    function hex2dec(s,   i, c, v, d) {
      sub(/^0[xX]/, "", s)
      v = 0
      for (i = 1; i <= length(s); i++) {
        c = tolower(substr(s, i, 1))
        d = index("0123456789abcdef", c) - 1
        if (d < 0) return 0
        v = v * 16 + d
      }
      return v
    }
    BEGIN { text=0; rodata=0; data=0; bss=0; other=0; runtime=0; disk=0 }
    /^[[:space:]]*\[[[:space:]]*[0-9]+\]/ {
      sub(/^[[:space:]]*\[[[:space:]]*[0-9]+\][[:space:]]*/, "")
      name = $1
      type = $2
      sz = hex2dec($5)
      flg = $7
      # Flag column contains letters (e.g. A, AX, WA); if empty, $7 is numeric Lk.
      if (flg ~ /A/) {
        runtime += sz
        if (type != "NOBITS") disk += sz
        if (name ~ /^\.text(\.|$)/)        text += sz
        else if (name ~ /^\.rodata(\.|$)/) rodata += sz
        else if (name ~ /^\.data(\.|$)/)   data += sz
        else if (name ~ /^\.bss(\.|$)/)    bss += sz
        else                               other += sz
      }
    }
    END { printf "%d %d %d %d %d %d %d\n", text, rodata, data, bss, other, runtime, disk }
  '
)
TEXT_SIZE=${TEXT_SIZE:-0}
RODATA_SIZE=${RODATA_SIZE:-0}
DATA_SIZE=${DATA_SIZE:-0}
BSS_SIZE=${BSS_SIZE:-0}
OTHER_ALLOC_SIZE=${OTHER_ALLOC_SIZE:-0}
TOTAL_RUNTIME=${TOTAL_RUNTIME:-0}
TOTAL_DISK=${TOTAL_DISK:-0}

printf "  .text   (code):      %10d bytes\n" "$TEXT_SIZE"
printf "  .rodata (read-only): %10d bytes\n" "$RODATA_SIZE"
printf "  .data   (init data): %10d bytes\n" "$DATA_SIZE"
printf "  .bss    (uninit):    %10d bytes\n" "$BSS_SIZE"
printf "  other ALLOC sections:%10d bytes\n" "$OTHER_ALLOC_SIZE"
echo ""

RUNTIME_MB="$(awk -v b="$TOTAL_RUNTIME" 'BEGIN { printf "%.2f", b / 1048576 }')"
DISK_MB="$(awk -v b="$TOTAL_DISK" 'BEGIN { printf "%.2f", b / 1048576 }')"

echo "Memory Footprint:"
printf "  Runtime memory:  %10d bytes (%s MB)\n" "$TOTAL_RUNTIME" "$RUNTIME_MB"
printf "  Disk footprint:  %10d bytes (%s MB)\n" "$TOTAL_DISK" "$DISK_MB"
echo ""

# Budget check
MAX_BUDGET=$((50 * 1024 * 1024))  # 50 MB
PERCENT_USED="$(awk -v u="$TOTAL_RUNTIME" -v m="$MAX_BUDGET" 'BEGIN { printf "%.2f", (u * 100) / m }')"

echo "Budget Analysis:"
printf "  Budget target:   %10d bytes (50.00 MB)\n" "$MAX_BUDGET"
printf "  Current usage:   %10d bytes (%s MB)\n" "$TOTAL_RUNTIME" "$RUNTIME_MB"
printf "  Budget used:     %10s%%\n" "$PERCENT_USED"

if [ $TOTAL_RUNTIME -gt $MAX_BUDGET ]; then
  printf "  Status:          ❌ OVER BUDGET by %d bytes\n" $((TOTAL_RUNTIME - MAX_BUDGET))
  echo ""
  exit 1
else
  REMAINING=$((MAX_BUDGET - TOTAL_RUNTIME))
  printf "  Status:          ✅ WITHIN BUDGET (%d bytes remaining)\n" $REMAINING
fi
echo ""

# Largest symbols (filter on size column $3, portable hex/decimal conversion)
echo "Largest Symbols (Top 20):"
printf '%s\n' "$SYMBOLS_TABLE" | \
  awk '
    function parse_num(s,   i, c, v, d) {
      if (s ~ /^0[xX]/) {
        sub(/^0[xX]/, "", s)
        v = 0
        for (i = 1; i <= length(s); i++) {
          c = tolower(substr(s, i, 1))
          d = index("0123456789abcdef", c) - 1
          if (d < 0) return 0
          v = v * 16 + d
        }
        return v
      }
      return s + 0
    }
    $1 ~ /^[0-9]+:$/ && $3 != "" && NF >= 8 && $NF != "" {
      sz = parse_num($3)
      if (sz > 0) printf "%10d  %s\n", sz, $NF
    }
  ' | \
  sort -rn | \
  head -20
echo ""

# Section-wise symbol breakdown
echo "Symbol Count by Section:"
printf '%s\n' "$SYMBOLS_TABLE" | \
  awk '$1 ~ /^[0-9]+:$/ && $7 != "" && $7 != "UND" && $7 != "ABS" {
    section[$7]++
  }
  END {
    for (s in section)
      printf "  %-15s: %5d symbols\n", s, section[s]
  }' | \
  sort -t: -k2 -rn
echo ""

# Code density analysis
if [ $TEXT_SIZE -gt 0 ]; then
  SYMBOL_COUNT=$(printf '%s\n' "$SYMBOLS_TABLE" | awk '$1 ~ /^[0-9]+:$/ && $4 == "FUNC"' | wc -l | tr -d ' ')
  if [ "$SYMBOL_COUNT" -gt 0 ]; then
    AVG_FUNC_SIZE=$((TEXT_SIZE / SYMBOL_COUNT))
    echo "Code Metrics:"
    printf "  Total functions: %10d\n" "$SYMBOL_COUNT"
    printf "  Avg func size:   %10d bytes\n" "$AVG_FUNC_SIZE"
    echo ""
  fi
fi

# Inter-section alignment padding analysis (portable awk without strtonum)
echo "Alignment Analysis:"
ALIGN_WASTE=$(printf '%s\n' "$SECTION_HEADERS" | awk '
  function hex2dec(s,   i, c, v, d) {
    sub(/^0[xX]/, "", s)
    v = 0
    for (i = 1; i <= length(s); i++) {
      c = tolower(substr(s, i, 1))
      d = index("0123456789abcdef", c) - 1
      if (d < 0) return 0
      v = v * 16 + d
    }
    return v
  }
  BEGIN {
    vma_pad = 0
    file_pad = 0
    has_prev_vma = 0
    has_prev_off = 0
  }
  /PROGBITS/ {
    sub(/^[[:space:]]*\[[[:space:]]*[0-9]+\][[:space:]]*/, "")
    addr = hex2dec($3)
    off  = hex2dec($4)
    size = hex2dec($5)
    align = $NF + 0
    if (addr > 0) {
      if (has_prev_vma && addr > prev_vma_end && align > 1) {
        gap = addr - prev_vma_end
        if (gap < align) vma_pad += gap
      }
      prev_vma_end = addr + size
      has_prev_vma = 1
    }
    if (off > 0) {
      if (has_prev_off && off > prev_off_end && align > 1) {
        fgap = off - prev_off_end
        if (fgap < align) file_pad += fgap
      }
      prev_off_end = off + size
      has_prev_off = 1
    }
  }
  END {
    printf "  Inter-section VMA padding:  %10d bytes\n", vma_pad
    printf "  Inter-section file padding: %10d bytes\n", file_pad
  }
')
echo "$ALIGN_WASTE"
echo ""

echo "=========================================="
echo "Analysis Complete"
echo "=========================================="
