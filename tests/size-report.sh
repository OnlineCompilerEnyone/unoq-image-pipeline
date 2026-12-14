#!/usr/bin/env bash
#
# Produce a size report for the unpacked rootfs image. Runs on the build host
# (needs root for the read-only loop mount) and is intended for CI.
#
set -euo pipefail

cd "$(dirname "$0")/.."
# shellcheck source=../config/build.conf
source config/build.conf

WORK_DIR="${WORK_DIR:-work}"
DIST_DIR="${DIST_DIR:-dist}"
ROOTFS_PARTITION="${ROOTFS_PARTITION:-disk-sdcard.img2}"

img="$(find "$WORK_DIR/upstream" -type f -name "$ROOTFS_PARTITION" -print -quit 2>/dev/null || true)"
[ -n "$img" ] || {
    echo "rootfs image not found under $WORK_DIR/upstream" >&2
    exit 1
}

MNT="$(mktemp -d)"
cleanup() {
    umount "$MNT" 2>/dev/null || true
    rmdir "$MNT" 2>/dev/null || true
}
trap cleanup EXIT

mount -o loop,ro "$img" "$MNT"
mkdir -p "$DIST_DIR"

report="$DIST_DIR/size-report.txt"
{
    echo "# UNO Q image size report"
    echo "generated: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
    echo "image: $(basename "$img")"
    ls -lh "$img"

    echo
    echo "## ext4"
    dumpe2fs -h "$img" 2>/dev/null |
        grep -E '^(Filesystem volume name|Filesystem UUID|Block count|Free blocks|Block size|Inode count|Filesystem features):'
    df -h "$MNT" | tail -1

    echo
    echo "## top-level directories (du -xhd1)"
    du -xhd1 "$MNT" 2>/dev/null | sort -h

    echo
    echo "## largest files (du -xah, top 60)"
    du -xah "$MNT" 2>/dev/null | sort -h | tail -60

    echo
    echo "## selected subtrees"
    for dir in var/lib/docker var/lib/containerd opt/arduino usr/lib/modules usr/share/doc var/cache; do
        if [ -d "$MNT/$dir" ]; then
            du -sh "$MNT/$dir" 2>/dev/null
        fi
    done

    echo
    echo "## largest installed packages (Installed-Size KB)"
    if chroot "$MNT" /usr/bin/dpkg-query -Wf '${Installed-Size}\t${Package}\n' 2>/dev/null |
        sort -n | tail -50; then
        :
    else
        echo "dpkg-query unavailable; parsing /var/lib/dpkg/status"
        awk '
            /^Package:/ {pkg=$2}
            /^Installed-Size:/ {print $2 "\t" pkg}
        ' "$MNT/var/lib/dpkg/status" | sort -n | tail -50
    fi

    echo
    echo "## file count"
    find "$MNT" -xdev | wc -l
} >"$report"

echo "size report written to $report"
