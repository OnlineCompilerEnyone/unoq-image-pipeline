#!/usr/bin/env bash
# Helpers for reading and rewriting /etc/buildinfo. Sourced, not executed.

# Drop patterns shared by the stage scripts and fixture tests. Keep them in
# sync with the keys each stage writes.
# shellcheck disable=SC2034 # consumed by scripts that source this library
BUILDINFO_CPQ_DRIVER_DROP='^CPQ_(REPO|COMMIT|KVERS|PATCHES)='
BUILDINFO_CPQ_EFI_DROP='^CPQ_(EFI_DTB|EFI_ENTRY|EFI_VIDEO|BOOT_TIMEOUT|STOCK_ENTRY)='
BUILDINFO_LAUNCHER_RUNTIME_DROP='^LAUNCHER_(ADBD|ADB_KEYS)_|^LAUNCHER_PLATFORM=|^LAUNCHER_LIGHTDM_'
BUILDINFO_LAUNCHER_HOST_DROP='^LAUNCHER_(PACKAGE|VERSION|SHA256|SOURCE|REPO|COMMIT|USER|KIOSK|MASK_LIGHTDM|FIRSTBOOT|KEYBOARD_GUIDE_VERSION|APPS|APPS_MANIFEST_SHA256|APPS_COMPAT)='

# buildinfo_value FILE KEY
# Print the value of the first KEY= line in FILE (empty when absent).
buildinfo_value() {
    local file="$1" key="$2"
    [ -f "$file" ] || return 0
    awk -F= -v k="$key" '$1 == k { print substr($0, index($0, "=") + 1); exit }' "$file"
}

# buildinfo_duplicate_keys FILE
# Print every KEY= key that occurs more than once in FILE, sorted. Empty output
# means the file has no duplicate keys.
buildinfo_duplicate_keys() {
    local file="$1"
    [ -f "$file" ] || return 0
    awk -F= '
        /^[A-Za-z_][A-Za-z0-9_]*=/ { count[$1]++ }
        END { for (key in count) if (count[key] > 1) print key }
    ' "$file" | LC_ALL=C sort
}

# buildinfo_compose FILE DROP_ERE [NEW_LINE...]
# Print FILE without lines matching DROP_ERE, followed by NEW_LINEs. A missing
# FILE is treated as empty and FILE is never modified. Callers write the
# output to a temporary file and install it, so host-side (sudo) and
# chroot-side callers share the same filtering rules.
buildinfo_compose() {
    local file="$1" drop="$2"
    shift 2
    if [ -f "$file" ]; then
        awk -v pat="$drop" '$0 !~ pat' "$file" || return 1
    fi
    if [ "$#" -gt 0 ]; then
        printf '%s\n' "$@"
    fi
}
