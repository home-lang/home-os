#!/bin/bash
# HomeOS Build Configuration Parser
# Parses kernel/build.config and generates build flags

set -e

CONFIG_FILE="${1:-kernel/build.config}"

if [ ! -f "$CONFIG_FILE" ]; then
    echo "Error: Config file not found: $CONFIG_FILE"
    exit 1
fi

# Parse configuration file (last value wins, support INI spacing, strip unquoted inline # comments and quotes)
parse_config() {
    local key="$1"
    local raw val
    raw="$(grep -E "^[[:space:]]*${key}[[:space:]]*=" "$CONFIG_FILE" 2>/dev/null | tail -n 1 || true)"
    [ -z "$raw" ] && return 0
    raw="${raw%$'\r'}"
    val="${raw#*=}"
    val="${val#"${val%%[![:space:]]*}"}"
    if [[ "$val" =~ ^\"([^\"]*)\"[[:space:]]*(#.*)?$ ]]; then
        val="${BASH_REMATCH[1]}"
    elif [[ "$val" =~ ^\'([^\']*)\'[[:space:]]*(#.*)?$ ]]; then
        val="${BASH_REMATCH[1]}"
    else
        val="${val%%#*}"
        val="${val%"${val##*[![:space:]]}"}"
    fi
    printf '%s\n' "$val"
}

# Generate Home compiler defines
generate_defines() {
    echo "// Auto-generated build defines"
    echo "// From: $CONFIG_FILE"
    echo ""

    # Profile (validate identifier characters before emitting code)
    local profile
    profile=$(parse_config "PROFILE")
    profile="${profile:-desktop}"
    if [[ ! "$profile" =~ ^[A-Za-z0-9._-]+$ ]]; then
        echo "Error: invalid PROFILE value: $profile" >&2
        exit 1
    fi
    echo "const BUILD_PROFILE: str = \"${profile}\""

    # Target architecture
    local arch
    arch=$(parse_config "TARGET_ARCH")
    case "$arch" in
        x86-64)
            echo "const BUILD_ARCH_X86_64: bool = true"
            echo "const BUILD_ARCH_ARM64: bool = false"
            ;;
        rpi3|rpi4|rpi5|arm64)
            echo "const BUILD_ARCH_X86_64: bool = false"
            echo "const BUILD_ARCH_ARM64: bool = true"
            ;;
        *)
            echo "const BUILD_ARCH_X86_64: bool = true"
            echo "const BUILD_ARCH_ARM64: bool = false"
            ;;
    esac

    echo ""
    echo "// Memory Management"
    [ "$(parse_config FEATURE_MM_ZRAM)" = "yes" ] && echo "const FEATURE_MM_ZRAM: bool = true" || echo "const FEATURE_MM_ZRAM: bool = false"
    [ "$(parse_config FEATURE_MM_SLAB)" = "yes" ] && echo "const FEATURE_MM_SLAB: bool = true" || echo "const FEATURE_MM_SLAB: bool = false"
    [ "$(parse_config FEATURE_MM_SWAP)" = "yes" ] && echo "const FEATURE_MM_SWAP: bool = true" || echo "const FEATURE_MM_SWAP: bool = false"
    [ "$(parse_config FEATURE_MM_MEMCG)" = "yes" ] && echo "const FEATURE_MM_MEMCG: bool = true" || echo "const FEATURE_MM_MEMCG: bool = false"
    [ "$(parse_config FEATURE_MM_HUGEPAGES)" = "yes" ] && echo "const FEATURE_MM_HUGEPAGES: bool = true" || echo "const FEATURE_MM_HUGEPAGES: bool = false"

    echo ""
    echo "// Security"
    [ "$(parse_config FEATURE_SEC_CAPABILITIES)" = "yes" ] && echo "const FEATURE_SEC_CAPABILITIES: bool = true" || echo "const FEATURE_SEC_CAPABILITIES: bool = false"
    [ "$(parse_config FEATURE_SEC_SECCOMP)" = "yes" ] && echo "const FEATURE_SEC_SECCOMP: bool = true" || echo "const FEATURE_SEC_SECCOMP: bool = false"
    [ "$(parse_config FEATURE_SEC_AUDIT)" = "yes" ] && echo "const FEATURE_SEC_AUDIT: bool = true" || echo "const FEATURE_SEC_AUDIT: bool = false"
    [ "$(parse_config FEATURE_SEC_SMEP_SMAP)" = "yes" ] && echo "const FEATURE_SEC_SMEP_SMAP: bool = true" || echo "const FEATURE_SEC_SMEP_SMAP: bool = false"
    [ "$(parse_config FEATURE_SEC_KASAN)" = "yes" ] && echo "const FEATURE_SEC_KASAN: bool = true" || echo "const FEATURE_SEC_KASAN: bool = false"

    echo ""
    echo "// Networking"
    [ "$(parse_config FEATURE_NET_TCP)" = "yes" ] && echo "const FEATURE_NET_TCP: bool = true" || echo "const FEATURE_NET_TCP: bool = false"
    [ "$(parse_config FEATURE_NET_UDP)" = "yes" ] && echo "const FEATURE_NET_UDP: bool = true" || echo "const FEATURE_NET_UDP: bool = false"
    [ "$(parse_config FEATURE_NET_DNS)" = "yes" ] && echo "const FEATURE_NET_DNS: bool = true" || echo "const FEATURE_NET_DNS: bool = false"
    [ "$(parse_config FEATURE_NET_HTTP)" = "yes" ] && echo "const FEATURE_NET_HTTP: bool = true" || echo "const FEATURE_NET_HTTP: bool = false"
    [ "$(parse_config FEATURE_NET_TLS)" = "yes" ] && echo "const FEATURE_NET_TLS: bool = true" || echo "const FEATURE_NET_TLS: bool = false"
    [ "$(parse_config FEATURE_NET_IPV6)" = "yes" ] && echo "const FEATURE_NET_IPV6: bool = true" || echo "const FEATURE_NET_IPV6: bool = false"

    echo ""
    echo "// File Systems"
    [ "$(parse_config FEATURE_FS_FAT32)" = "yes" ] && echo "const FEATURE_FS_FAT32: bool = true" || echo "const FEATURE_FS_FAT32: bool = false"
    [ "$(parse_config FEATURE_FS_EXT2)" = "yes" ] && echo "const FEATURE_FS_EXT2: bool = true" || echo "const FEATURE_FS_EXT2: bool = false"
    [ "$(parse_config FEATURE_FS_BTRFS)" = "yes" ] && echo "const FEATURE_FS_BTRFS: bool = true" || echo "const FEATURE_FS_BTRFS: bool = false"
    [ "$(parse_config FEATURE_FS_NTFS)" = "yes" ] && echo "const FEATURE_FS_NTFS: bool = true" || echo "const FEATURE_FS_NTFS: bool = false"

    echo ""
    echo "// GUI"
    [ "$(parse_config FEATURE_GUI_CRAFT)" = "yes" ] && echo "const FEATURE_GUI_CRAFT: bool = true" || echo "const FEATURE_GUI_CRAFT: bool = false"
    [ "$(parse_config FEATURE_GUI_COMPOSITOR)" = "yes" ] && echo "const FEATURE_GUI_COMPOSITOR: bool = true" || echo "const FEATURE_GUI_COMPOSITOR: bool = false"
    [ "$(parse_config FEATURE_GUI_VULKAN)" = "yes" ] && echo "const FEATURE_GUI_VULKAN: bool = true" || echo "const FEATURE_GUI_VULKAN: bool = false"
    [ "$(parse_config FEATURE_GUI_OPENGL)" = "yes" ] && echo "const FEATURE_GUI_OPENGL: bool = true" || echo "const FEATURE_GUI_OPENGL: bool = false"

    echo ""
    echo "// Build Settings"
    local target_ram target_boot
    target_ram=$(parse_config "TARGET_RAM_MB")
    target_boot=$(parse_config "TARGET_BOOT_MS")
    target_ram="${target_ram:-256}"
    target_boot="${target_boot:-3000}"
    if [[ ! "$target_ram" =~ ^[0-9]+$ ]] || [[ ! "$target_boot" =~ ^[0-9]+$ ]]; then
        echo "Error: TARGET_RAM_MB and TARGET_BOOT_MS must be unsigned integers" >&2
        exit 1
    fi
    echo "const TARGET_RAM_MB: u32 = ${target_ram}"
    echo "const TARGET_BOOT_MS: u32 = ${target_boot}"
}

# Generate summary
print_summary() {
    echo ""
    echo "=== Build Configuration Summary ==="
    echo ""
    echo "Profile:    $(parse_config PROFILE)"
    echo "Target:     $(parse_config TARGET_ARCH)"
    echo "Optimize:   $(parse_config OPTIMIZE)"
    echo ""

    echo "Features enabled:"

    # Count enabled features (strip CR, inline comments, quotes, and whitespace)
    local count=0 key val
    while IFS= read -r line || [ -n "$line" ]; do
        line="${line%$'\r'}"
        line="${line#"${line%%[![:space:]]*}"}"
        case "$line" in ''|\#*) continue ;; esac
        if [[ "$line" =~ ^(FEATURE_[A-Za-z0-9_]+)[[:space:]]*=[[:space:]]*(.*)$ ]]; then
            key="${BASH_REMATCH[1]}"
            val="${BASH_REMATCH[2]}"
            if [[ "$val" =~ ^\"([^\"]*)\"[[:space:]]*(#.*)?$ ]]; then
                val="${BASH_REMATCH[1]}"
            elif [[ "$val" =~ ^\'([^\']*)\'[[:space:]]*(#.*)?$ ]]; then
                val="${BASH_REMATCH[1]}"
            else
                val="${val%%#*}"
                val="${val%"${val##*[![:space:]]}"}"
            fi
            if [ "$val" = "yes" ]; then
                count=$((count + 1))
                echo "  + ${key#FEATURE_}"
            fi
        fi
    done < "$CONFIG_FILE"

    echo ""
    echo "Total features: $count"
    echo ""
}

# Main
case "${2:-}" in
    --defines)
        generate_defines
        ;;
    --summary)
        print_summary
        ;;
    *)
        print_summary
        ;;
esac
