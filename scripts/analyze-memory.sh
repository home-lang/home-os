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

echo "=========================================="
echo "home-os Memory Analysis"
echo "=========================================="
echo ""

# Overall size
echo "Binary Size Summary:"
size "$KERNEL"
echo ""

# Section breakdown (portable awk without GNU-only strtonum, using readelf -SW for single-line rows)
echo "Section Details:"
read -r TEXT_SIZE RODATA_SIZE DATA_SIZE BSS_SIZE < <(
  readelf -SW "$KERNEL" | awk '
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
    BEGIN { text=0; rodata=0; data=0; bss=0 }
    /^[[:space:]]*\[[[:space:]]*[0-9]+\]/ {
      sub(/^[[:space:]]*\[[[:space:]]*[0-9]+\][[:space:]]*/, "")
      name = $1
      sz = hex2dec($5)
      if (name ~ /^\.text(\.|$)/)   text += sz
      else if (name ~ /^\.rodata(\.|$)/) rodata += sz
      else if (name ~ /^\.data(\.|$)/)   data += sz
      else if (name ~ /^\.bss(\.|$)/)    bss += sz
    }
    END { printf "%d %d %d %d\n", text, rodata, data, bss }
  '
)
TEXT_SIZE=${TEXT_SIZE:-0}
RODATA_SIZE=${RODATA_SIZE:-0}
DATA_SIZE=${DATA_SIZE:-0}
BSS_SIZE=${BSS_SIZE:-0}

printf "  .text   (code):     %10d bytes\n" "$TEXT_SIZE"
printf "  .rodata (read-only): %10d bytes\n" "$RODATA_SIZE"
printf "  .data   (init data): %10d bytes\n" "$DATA_SIZE"
printf "  .bss    (uninit):    %10d bytes\n" "$BSS_SIZE"
echo ""

TOTAL_RUNTIME=$((TEXT_SIZE + RODATA_SIZE + DATA_SIZE + BSS_SIZE))
TOTAL_DISK=$((TEXT_SIZE + RODATA_SIZE + DATA_SIZE))

echo "Memory Footprint:"
printf "  Runtime memory:  %10d bytes (%.2f MB)\n" $TOTAL_RUNTIME $(echo "scale=2; $TOTAL_RUNTIME / 1048576" | bc)
printf "  Disk footprint:  %10d bytes (%.2f MB)\n" $TOTAL_DISK $(echo "scale=2; $TOTAL_DISK / 1048576" | bc)
echo ""

# Budget check
MAX_BUDGET=$((50 * 1024 * 1024))  # 50 MB
PERCENT_USED=$(echo "scale=2; $TOTAL_RUNTIME * 100 / $MAX_BUDGET" | bc)

echo "Budget Analysis:"
printf "  Budget target:   %10d bytes (50.00 MB)\n" $MAX_BUDGET
printf "  Current usage:   %10d bytes (%.2f MB)\n" $TOTAL_RUNTIME $(echo "scale=2; $TOTAL_RUNTIME / 1048576" | bc)
printf "  Budget used:     %10.2f%%\n" $PERCENT_USED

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
readelf -sW "$KERNEL" | \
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
    $1 ~ /^[0-9]+:$/ && $3 != "" && $8 != "" {
      sz = parse_num($3)
      if (sz > 0) printf "%10d  %s\n", sz, $8
    }
  ' | \
  sort -rn | \
  head -20
echo ""

# Section-wise symbol breakdown
echo "Symbol Count by Section:"
readelf -sW "$KERNEL" | \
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
  SYMBOL_COUNT=$(readelf -sW "$KERNEL" | awk '$1 ~ /^[0-9]+:$/ && $4 == "FUNC"' | wc -l | tr -d ' ')
  if [ "$SYMBOL_COUNT" -gt 0 ]; then
    AVG_FUNC_SIZE=$((TEXT_SIZE / SYMBOL_COUNT))
    echo "Code Metrics:"
    printf "  Total functions: %10d\n" "$SYMBOL_COUNT"
    printf "  Avg func size:   %10d bytes\n" "$AVG_FUNC_SIZE"
    echo ""
  fi
fi

# Alignment waste analysis (portable awk without strtonum)
echo "Alignment Analysis:"
ALIGN_WASTE=$(readelf -SW "$KERNEL" | awk '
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
  BEGIN { total_waste = 0 }
  /PROGBITS|NOBITS/ {
    sub(/^[[:space:]]*\[[[:space:]]*[0-9]+\][[:space:]]*/, "")
    addr = hex2dec($3)
    align = $NF + 0
    if (align > 1) {
      waste = (align - (addr % align)) % align
      total_waste += waste
    }
  }
  END { printf "  Alignment waste: %10d bytes\n", total_waste }
')
echo "$ALIGN_WASTE"
echo ""

echo "=========================================="
echo "Analysis Complete"
echo "=========================================="
