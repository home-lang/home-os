#!/bin/bash
# Load trusted rig defaults without exporting power credentials to the reader.
set -e
umask 077
reader="$(cd "$(dirname "$0")" && pwd)/serial_capture.py"
if [[ -f "$HOME/.config/homeos/pi.env" ]]; then
    for key in PI_SERIAL_DEV PI_SERIAL_BAUD PI_ARTIFACT_DIR; do
        if [[ ${!key+x} ]]; then
            printf -v "saved_$key" '%s' "${!key}"
        fi
    done
    source "$HOME/.config/homeos/pi.env"
    for key in PI_SERIAL_DEV PI_SERIAL_BAUD PI_ARTIFACT_DIR; do
        saved="saved_$key"
        if [[ ${!saved+x} ]]; then
            printf -v "$key" '%s' "${!saved}"
        fi
    done
fi
export PI_SERIAL_DEV PI_SERIAL_BAUD PI_ARTIFACT_DIR
exec python3 "$reader" "$@"
