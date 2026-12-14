#!/usr/bin/env bash
# Shared helpers. This file is sourced, not executed.

log() {
    printf '[%s] %s\n' "$(date +%H:%M:%S)" "$*"
}

warn() {
    printf '[%s] WARN: %s\n' "$(date +%H:%M:%S)" "$*" >&2
}

die() {
    printf '[%s] ERROR: %s\n' "$(date +%H:%M:%S)" "$*" >&2
    exit 1
}

require_cmd() {
    local cmd
    for cmd in "$@"; do
        command -v "$cmd" >/dev/null 2>&1 || die "required command not found: $cmd"
    done
}

source_state() {
    local file="$1"
    [ -f "$file" ] || die "missing state file: $file (run the earlier stages first)"
    # shellcheck disable=SC1090
    source "$file"
}

# Run a command as root, using sudo when not already root.
as_root() {
    if [ "$(id -u)" -eq 0 ]; then
        "$@"
    else
        sudo -E "$@"
    fi
}
