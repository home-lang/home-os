#!/bin/bash
# Load trusted rig defaults without executing arbitrary shell code or exporting power credentials.
set -euo pipefail
umask 077
reader="$(cd "$(dirname "$0")" && pwd)/serial_capture.py"
env_file="$HOME/.config/homeos/pi.env"

if [[ -e "$env_file" ]]; then
    if [[ -L "$env_file" || ! -f "$env_file" ]]; then
        echo "error: refusing symlink or non-regular file: $env_file" >&2
        exit 1
    fi
    # Reject files owned by another user or writable by group/others
    file_uid="$(stat -c '%u' "$env_file" 2>/dev/null || stat -f '%u' "$env_file")"
    file_perm="$(stat -c '%a' "$env_file" 2>/dev/null || stat -f '%Lp' "$env_file")"
    if [[ "$file_uid" != "$(id -u)" ]] || (( (8#${file_perm} & 022) != 0 )); then
        echo "error: insecure ownership or permissions ($file_perm) on $env_file" >&2
        exit 1
    fi

    # Parse ONLY whitelisted KEY=VALUE pairs without sourcing/executing the file
    while IFS= read -r line || [[ -n "$line" ]]; do
        line="${line%$'\r'}"
        [[ -z "$line" || "$line" =~ ^[[:space:]]*# ]] && continue
        if [[ "$line" =~ ^[[:space:]]*(export[[:space:]]+)?(PI_SERIAL_DEV|PI_SERIAL_BAUD|PI_ARTIFACT_DIR)=(.*)$ ]]; then
            k="${BASH_REMATCH[2]}"
            v="${BASH_REMATCH[3]}"
            # Strip optional matching single or double quotes
            if [[ "$v" =~ ^\"(.*)\"$ || "$v" =~ ^\'(.*)\'$ ]]; then
                v="${BASH_REMATCH[1]}"
            fi
            # Safely expand leading ~/ or $HOME/${HOME} in PI_ARTIFACT_DIR without eval
            if [[ "$k" == "PI_ARTIFACT_DIR" ]]; then
                case "$v" in
                    "~")          v="$HOME" ;;
                    "~/"*)        v="$HOME/${v#\~/}" ;;
                    '$HOME')      v="$HOME" ;;
                    '$HOME/'*)    v="$HOME/${v#\$HOME/}" ;;
                    '${HOME}')    v="$HOME" ;;
                    '${HOME}/'*)  v="$HOME/${v#\${HOME\}/}" ;;
                esac
            fi
            # Respect caller-supplied environment overrides
            if [[ -z "${!k+x}" ]]; then
                printf -v "$k" '%s' "$v"
            fi
        fi
    done < "$env_file"
fi

[[ -n "${PI_SERIAL_DEV:-}" ]] && export PI_SERIAL_DEV
[[ -n "${PI_SERIAL_BAUD:-}" ]] && export PI_SERIAL_BAUD
[[ -n "${PI_ARTIFACT_DIR:-}" ]] && export PI_ARTIFACT_DIR
exec python3 "$reader" "$@"
