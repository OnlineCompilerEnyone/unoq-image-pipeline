#!/usr/bin/env bash
#
# 20-customize: mount the ext4 rootfs, enter a chroot, install packages from
# packages.list, apply the files/ overlay, then run post-install.sh.
#
# The chroot runs arm64 binaries. On an x86_64 host this requires qemu-user
# binfmt (qemu-user-static + binfmt-support). Pure file-copy tools such as
# libguestfs cannot install packages cross-architecture.
#
set -euo pipefail

# shellcheck source=../../lib/common.sh
source "$REPO_ROOT/lib/common.sh"
source_state "$WORK_DIR/upstream.env"
source_state "$WORK_DIR/image.env"

require_cmd mount umount chroot grep xargs

SUDO=()
if [ "$(id -u)" -ne 0 ]; then
    SUDO=(sudo)
fi

if [ "$(uname -m)" != "aarch64" ] && [ ! -e /proc/sys/fs/binfmt_misc/qemu-aarch64 ]; then
    die "arm64 binfmt is not registered. Install qemu-user-static and binfmt-support, or run a privileged binfmt installer (e.g. tonistiigi/binfmt --install arm64)."
fi

MNT="$WORK_DIR/rootfs"
mkdir -p "$MNT"

cleanup() {
    set +e
    if [ -e "$MNT/etc/resolv.conf.unoq-bak" ]; then
        "${SUDO[@]}" mv -f "$MNT/etc/resolv.conf.unoq-bak" "$MNT/etc/resolv.conf"
    fi
    if [ -e "$MNT/usr/sbin/policy-rc.d.unoq-bak" ]; then
        "${SUDO[@]}" mv -f "$MNT/usr/sbin/policy-rc.d.unoq-bak" "$MNT/usr/sbin/policy-rc.d"
    elif [ -e "$MNT/usr/sbin/policy-rc.d" ]; then
        "${SUDO[@]}" rm -f "$MNT/usr/sbin/policy-rc.d"
    fi
    "${SUDO[@]}" umount "$MNT/dev/pts" 2>/dev/null
    "${SUDO[@]}" umount "$MNT/dev" 2>/dev/null
    "${SUDO[@]}" umount "$MNT/proc" 2>/dev/null
    "${SUDO[@]}" umount "$MNT/sys" 2>/dev/null
    "${SUDO[@]}" umount "$MNT" 2>/dev/null
    rmdir "$MNT" 2>/dev/null
}
trap cleanup EXIT

log "Mounting $ROOTFS_IMG on $MNT"
"${SUDO[@]}" mount -o loop "$ROOTFS_IMG" "$MNT"

log "Preparing chroot mounts"
"${SUDO[@]}" mount --bind /dev "$MNT/dev"
"${SUDO[@]}" mount -t devpts devpts "$MNT/dev/pts"
"${SUDO[@]}" mount -t proc proc "$MNT/proc"
"${SUDO[@]}" mount -t sysfs sysfs "$MNT/sys"

# DNS for apt inside the chroot.
if [ -e "$MNT/etc/resolv.conf" ] && [ ! -e "$MNT/etc/resolv.conf.unoq-bak" ]; then
    "${SUDO[@]}" cp -a "$MNT/etc/resolv.conf" "$MNT/etc/resolv.conf.unoq-bak"
fi
"${SUDO[@]}" cp -L /etc/resolv.conf "$MNT/etc/resolv.conf"

# Do not start services while installing packages.
POLICY="$MNT/usr/sbin/policy-rc.d"
if [ -e "$POLICY" ] && [ ! -e "$POLICY.unoq-bak" ]; then
    "${SUDO[@]}" cp -a "$POLICY" "$POLICY.unoq-bak"
fi
printf '#!/bin/sh\nexit 101\n' | "${SUDO[@]}" tee "$POLICY" >/dev/null
"${SUDO[@]}" chmod 0755 "$POLICY"

# Package list: strip comments and blank lines.
[ -f "$STAGE_DIR/packages.list" ] || die "missing $STAGE_DIR/packages.list"
grep -vE '^[[:space:]]*(#|$)' "$STAGE_DIR/packages.list" >"$WORK_DIR/packages.list" || true
"${SUDO[@]}" cp "$WORK_DIR/packages.list" "$MNT/tmp/unoq-packages.list"
"${SUDO[@]}" cp "$STAGE_DIR/post-install.sh" "$MNT/tmp/unoq-post-install.sh"
"${SUDO[@]}" chmod 0755 "$MNT/tmp/unoq-post-install.sh"

if [ -d "$STAGE_DIR/files" ]; then
    log "Copying overlay from $STAGE_DIR/files"
    "${SUDO[@]}" cp -a "$STAGE_DIR/files/." "$MNT/"
fi

log "Running apt and post-install inside the chroot"
"${SUDO[@]}" chroot "$MNT" /usr/bin/env -i \
    HOME=/root \
    PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    DEBIAN_FRONTEND=noninteractive \
    LC_ALL=C \
    /bin/bash -euc '
        apt-get update
        if [ -s /tmp/unoq-packages.list ]; then
            xargs -r -a /tmp/unoq-packages.list apt-get install -y '"${APT_INSTALL_OPTS:-}"'
        fi
        if [ -x /tmp/unoq-post-install.sh ]; then
            /tmp/unoq-post-install.sh
        fi
    '

log "Writing /etc/buildinfo"
"${SUDO[@]}" tee "$MNT/etc/buildinfo" >/dev/null <<EOF
PRODUCT=${PRODUCT_NAME}
UPSTREAM_VERSION=${VERSION}
UPSTREAM_SHA256=${SHA256}
BUILD_DATE=$(date -u +%Y-%m-%dT%H:%M:%SZ)
PIPELINE=unoq-image-pipeline
EOF

"${SUDO[@]}" rm -f "$MNT/tmp/unoq-packages.list" "$MNT/tmp/unoq-post-install.sh"
"${SUDO[@]}" sync
log "Customization complete"
