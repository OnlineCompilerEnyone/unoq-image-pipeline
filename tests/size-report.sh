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
    echo "## CardputerZeroQ"
    echo "-- /etc/buildinfo"
    if [ -f "$MNT/etc/buildinfo" ]; then
        grep -E '^(PRODUCT|UPSTREAM_VERSION|CPQ_REPO|CPQ_COMMIT|CPQ_KVERS|CPQ_PATCHES)=' \
            "$MNT/etc/buildinfo" 2>/dev/null | sort || true
    else
        echo "missing /etc/buildinfo"
    fi

    echo "-- modules (extra/ and updates/)"
    find "$MNT/lib/modules" -type f -name '*.ko' \
        \( -path '*/extra/*' -o -path '*/updates/*' \) \
        -printf '%P\n' 2>/dev/null | sort || true

    echo "-- DT overlays"
    find "$MNT/boot/firmware/overlays" -maxdepth 1 -type f -name '*.dtbo' \
        -printf '%f\n' 2>/dev/null | sort || true

    echo "-- userspace files"
    for rel in \
        etc/systemd/system/cpq-audio-gpio.service \
        etc/systemd/system/multi-user.target.wants/cpq-audio-gpio.service \
        etc/udev/rules.d/99-cardputer-zero-keyboard.rules \
        etc/udev/rules.d/99-cardputerzeroq-keyboard.rules \
        etc/wireplumber/wireplumber.conf.d/50-cpq-s16.conf \
        usr/include/linux/m5io-hub-uapi.h \
        usr/local/bin/cpq-audio-gpio.sh \
        usr/local/bin/m5io_hubdev.py \
        usr/local/bin/m5io_hub_ota.py \
        usr/share/alsa/ucm2/Qualcomm/qcm2290/Arduino-Imola-HiFi.conf \
        usr/share/alsa/ucm2/conf.d/qcm2290/Arduino-Imola-1.0.conf \
        usr/share/keymaps/tca8418_keypad_m5stack_keymap.map; do
        if [ -e "$MNT/$rel" ]; then
            size="$(stat -Lc '%s' "$MNT/$rel" 2>/dev/null || echo '?')"
            printf 'present %8s  %s\n' "$size" "$rel"
        else
            printf 'missing %8s  %s\n' '-' "$rel"
        fi
    done | sort -k3 || true

    echo
    echo "## file count"
    find "$MNT" -xdev | wc -l
} >"$report"

echo "size report written to $report"
