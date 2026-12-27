#!/bin/bash
# Shared HomeOS CI gate helpers:
#   - resolve_home_compiler <repo_root> : sets and exports HOME_COMPILER
#   - resolve_zig <repo_root>           : sets and exports ZIG
#   - read_floor_file <path> [default]  : prints the numeric ratchet floor
#   - appendix_a_files <repo_root>      : prints sorted unique Appendix A paths

resolve_home_compiler() {
    local repo_root="${1:?repo_root required}"
    local hc="${HOME_COMPILER:-}"
    if [ -z "$hc" ]; then
        local root cand
        for root in "${HOME_REPO:-}" "$repo_root/../home" "$repo_root/../lang" "$repo_root/../lang-ecosystem"; do
            [ -z "$root" ] && continue
            for cand in "$root/zig-out/bin/home" "$root/lang/zig-out/bin/home"; do
                if [ -f "$cand" ] && [ -x "$cand" ]; then
                    hc="$cand"
                    break 2
                fi
            done
        done
    fi
    if [ -z "$hc" ] && [ -f "${HOME:-}/.cache/home-eco/bc/home" ] && [ -x "${HOME:-}/.cache/home-eco/bc/home" ]; then
        hc="${HOME}/.cache/home-eco/bc/home"
    fi
    if [ -z "$hc" ] && command -v home >/dev/null 2>&1; then
        hc="$(command -v home)"
    fi
    if [ -n "$hc" ] && [ ! -f "$hc" ]; then
        local resolved=""
        if resolved="$(command -v "$hc" 2>/dev/null)"; then
            hc="$resolved"
        fi
    fi
    if [ -z "$hc" ] || [ ! -f "$hc" ] || [ ! -x "$hc" ]; then
        echo "error: home compiler not found (set HOME_COMPILER)" >&2
        return 2
    fi
    HOME_COMPILER="$hc"
    export HOME_COMPILER
}

resolve_zig() {
    local repo_root="${1:?repo_root required}"
    local z="${ZIG:-}"
    if [ -z "$z" ]; then
        if command -v zig >/dev/null 2>&1; then
            z="$(command -v zig)"
        elif [ -x "${HOME:-}/.local/share/pantry/global/bin/zig" ]; then
            z="${HOME}/.local/share/pantry/global/bin/zig"
        else
            local root
            for root in "${HOME_REPO:-}" "$repo_root/../home" "$repo_root/../lang"; do
                [ -z "$root" ] && continue
                if [ -x "$root/pantry/.bin/zig" ]; then
                    z="$root/pantry/.bin/zig"
                    break
                fi
            done
        fi
    fi
    if [ -z "$z" ] || ! command -v "$z" >/dev/null 2>&1; then
        echo "error: zig assembler not found (set ZIG)" >&2
        return 2
    fi
    ZIG="$z"
    export ZIG
}

read_floor_file() {
    local floor_file="${1:?floor_file required}"
    local default_val="${2:-}"
    local val=""
    if [ -f "$floor_file" ]; then
        val="$(awk '{ sub(/#.*/, ""); gsub(/[^0-9]/, ""); if ($0 != "") { print; exit } }' "$floor_file")"
    fi
    if [ -n "$val" ]; then
        printf '%s\n' "$val"
    elif [ -n "$default_val" ]; then
        printf '%s\n' "$default_val"
    fi
}

appendix_a_files() {
    local repo_root="${1:?repo_root required}"
    local plan="$repo_root/docs/MASTER_PLAN.md"
    [ -f "$plan" ] || { echo "error: $plan not found" >&2; return 2; }
    awk '
        /^## Appendix A/ { inapp = 1 }
        inapp && /^- `kernel\/.*\.home`/ {
            match($0, /`[^`]+`/)
            print substr($0, RSTART + 1, RLENGTH - 2)
        }
    ' "$plan" | sort -u
}
