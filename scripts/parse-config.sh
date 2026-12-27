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

    # Target architecture (must be explicitly specified)
    local arch
    arch=$(parse_config "TARGET_ARCH")
    if [ -z "$arch" ]; then
        echo "Error: TARGET_ARCH is required in $CONFIG_FILE" >&2
        exit 1
    fi
    case "$arch" in
        x86-64|x86_64)
            echo "const BUILD_ARCH_X86_64: bool = true"
            echo "const BUILD_ARCH_ARM64: bool = false"
            ;;
        rpi3|rpi4|rpi5|arm64|aarch64)
            echo "const BUILD_ARCH_X86_64: bool = false"
            echo "const BUILD_ARCH_ARM64: bool = true"
            ;;
        *)
            echo "Error: unsupported TARGET_ARCH value: $arch" >&2
            exit 1
            ;;
    esac

    local emitted=" "
    mark_emitted() { emitted="${emitted}$1 "; }
    is_emitted() { case "$emitted" in *" $1 "*) return 0 ;; *) return 1 ;; esac; }

    emit_bool_define() {
        local k="$1" v
        is_emitted "$k" && return 0
        mark_emitted "$k"
        v=$(parse_config "$k")
        if [ "$v" = "yes" ] || [ "$v" = "true" ] || [ "$v" = "1" ]; then
            echo "const ${k}: bool = true"
        else
            echo "const ${k}: bool = false"
        fi
    }

    emit_u32_define() {
        local k="$1" default_val="${2:-}" v
        is_emitted "$k" && return 0
        mark_emitted "$k"
        v=$(parse_config "$k")
        v="${v:-$default_val}"
        if [[ ! "$v" =~ ^[0-9]+$ ]]; then
            echo "Error: ${k} must be an unsigned integer (got '${v}')" >&2
            exit 1
        fi
        echo "const ${k}: u32 = ${v}"
    }

    echo ""
    echo "// Memory Management"
    emit_bool_define FEATURE_MM_ZRAM
    emit_bool_define FEATURE_MM_SLAB
    emit_bool_define FEATURE_MM_SWAP
    emit_bool_define FEATURE_MM_MEMCG
    emit_bool_define FEATURE_MM_HUGEPAGES

    echo ""
    echo "// Security"
    emit_bool_define FEATURE_SEC_CAPABILITIES
    emit_bool_define FEATURE_SEC_SECCOMP
    emit_bool_define FEATURE_SEC_AUDIT
    emit_bool_define FEATURE_SEC_SMEP_SMAP
    emit_bool_define FEATURE_SEC_KASAN

    echo ""
    echo "// Networking"
    emit_bool_define FEATURE_NET_TCP
    emit_bool_define FEATURE_NET_UDP
    emit_bool_define FEATURE_NET_DNS
    emit_bool_define FEATURE_NET_HTTP
    emit_bool_define FEATURE_NET_TLS
    emit_bool_define FEATURE_NET_IPV6

    echo ""
    echo "// File Systems"
    emit_bool_define FEATURE_FS_FAT32
    emit_bool_define FEATURE_FS_EXT2
    emit_bool_define FEATURE_FS_BTRFS
    emit_bool_define FEATURE_FS_NTFS

    echo ""
    echo "// GUI"
    emit_bool_define FEATURE_GUI_CRAFT
    emit_bool_define FEATURE_GUI_COMPOSITOR
    emit_bool_define FEATURE_GUI_VULKAN
    emit_bool_define FEATURE_GUI_OPENGL

    echo ""
    echo "// Build Settings"
    emit_u32_define TARGET_RAM_MB 256
    emit_u32_define TARGET_BOOT_MS 3000

    # Emit all remaining FEATURE_*, MAX_*, and TARGET_* keys defined in CONFIG_FILE
    local extra_header_printed=0 line key
    while IFS= read -r line || [ -n "$line" ]; do
        line="${line%$'\r'}"
        line="${line#"${line%%[![:space:]]*}"}"
        case "$line" in ''|\#*) continue ;; esac
        if [[ "$line" =~ ^((FEATURE|MAX|TARGET)_[A-Za-z0-9_]+)[[:space:]]*= ]]; then
            key="${BASH_REMATCH[1]}"
            [ "$key" = "TARGET_ARCH" ] && continue
            is_emitted "$key" && continue
            if [ "$extra_header_printed" -eq 0 ]; then
                echo ""
                echo "// Additional Features, Limits, and Targets"
                extra_header_printed=1
            fi
            case "$key" in
                FEATURE_*)
                    emit_bool_define "$key"
                    ;;
                MAX_*|TARGET_*)
                    emit_u32_define "$key"
                    ;;
            esac
        fi
    done < "$CONFIG_FILE"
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
