#!/usr/bin/env bash
# Chroot helpers for stages that run arm64 commands inside the rootfs image.
# This file is sourced, not executed. Callers set SUDO=() or SUDO=(sudo) and
# must call chroot_teardown from an EXIT trap.

# chroot_setup IMAGE MOUNTPOINT
# Loop-mount the ext4 image, bind the pseudo filesystems, provide DNS and
# block service starts during package installation.
chroot_setup() {
    local img="$1" mnt="$2"
    mkdir -p "$mnt"
    log "Mounting $img on $mnt"
    "${SUDO[@]}" mount -o loop "$img" "$mnt"
    "${SUDO[@]}" mount --bind /dev "$mnt/dev"
    "${SUDO[@]}" mount -t devpts devpts "$mnt/dev/pts"
    "${SUDO[@]}" mount -t proc proc "$mnt/proc"
    "${SUDO[@]}" mount -t sysfs sysfs "$mnt/sys"

    if [ -e "$mnt/etc/resolv.conf" ] || [ -L "$mnt/etc/resolv.conf" ]; then
        "${SUDO[@]}" mv -f "$mnt/etc/resolv.conf" "$mnt/etc/resolv.conf.unoq-bak"
    fi
    "${SUDO[@]}" cp -L /etc/resolv.conf "$mnt/etc/resolv.conf"

    local policy="$mnt/usr/sbin/policy-rc.d"
    if [ -e "$policy" ]; then
        "${SUDO[@]}" mv -f "$policy" "$policy.unoq-bak"
    fi
    printf '#!/bin/sh\nexit 101\n' | "${SUDO[@]}" tee "$policy" >/dev/null
    "${SUDO[@]}" chmod 0755 "$policy"
}

# chroot_teardown MOUNTPOINT
# Restore replaced files and unmount in reverse order. Safe to call twice.
chroot_teardown() {
    local mnt="$1"
    set +e
    if mountpoint -q "$mnt"; then
        "${SUDO[@]}" rm -f "$mnt/etc/resolv.conf"
        if [ -e "$mnt/etc/resolv.conf.unoq-bak" ] || [ -L "$mnt/etc/resolv.conf.unoq-bak" ]; then
            "${SUDO[@]}" mv -f "$mnt/etc/resolv.conf.unoq-bak" "$mnt/etc/resolv.conf"
        fi
        "${SUDO[@]}" rm -f "$mnt/usr/sbin/policy-rc.d"
        if [ -e "$mnt/usr/sbin/policy-rc.d.unoq-bak" ]; then
            "${SUDO[@]}" mv -f "$mnt/usr/sbin/policy-rc.d.unoq-bak" "$mnt/usr/sbin/policy-rc.d"
        fi
    fi
    local sub
    for sub in dev/pts dev proc sys; do
        mountpoint -q "$mnt/$sub" && "${SUDO[@]}" umount "$mnt/$sub"
    done
    mountpoint -q "$mnt" && "${SUDO[@]}" umount "$mnt"
    rmdir "$mnt" 2>/dev/null
    set -e
}

# chroot_run MOUNTPOINT COMMAND...
# Run a command inside the chroot with a clean, non-interactive environment.
chroot_run() {
    local mnt="$1"
    shift
    "${SUDO[@]}" chroot "$mnt" /usr/bin/env -i \
        HOME=/root \
        PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
        DEBIAN_FRONTEND=noninteractive \
        LC_ALL=C \
        "$@"
}
