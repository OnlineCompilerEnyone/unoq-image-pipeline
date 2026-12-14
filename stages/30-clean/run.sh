#!/usr/bin/env bash
#
# 30-clean: remove machine-specific state, make sure sshd can regenerate host
# keys on first boot, fsck the ext4 image, and optionally zero free blocks.
#
# The filesystem UUID must not change: the boot chain and /etc/fstab may refer
# to it.
#
set -euo pipefail

# shellcheck source=../../lib/common.sh
source "$REPO_ROOT/lib/common.sh"
source_state "$WORK_DIR/upstream.env"
source_state "$WORK_DIR/image.env"

require_cmd mount umount e2fsck dumpe2fs

SUDO=()
if [ "$(id -u)" -ne 0 ]; then
    SUDO=(sudo)
fi

MNT="$WORK_DIR/rootfs"
mkdir -p "$MNT"

cleanup() {
    set +e
    "${SUDO[@]}" umount "$MNT" 2>/dev/null
    rmdir "$MNT" 2>/dev/null
}
trap cleanup EXIT

log "Mounting $ROOTFS_IMG on $MNT"
"${SUDO[@]}" mount -o loop "$ROOTFS_IMG" "$MNT"

log "Removing logs, caches and machine-specific state"
"${SUDO[@]}" find "$MNT/var/log" -type f -delete
"${SUDO[@]}" rm -rf "$MNT/var/cache/apt"/*
"${SUDO[@]}" rm -rf "$MNT/var/lib/apt/lists"/*
"${SUDO[@]}" rm -f "$MNT"/root/.bash_history "$MNT"/root/.zsh_history
"${SUDO[@]}" find "$MNT/home" -maxdepth 2 -type f \( -name '.bash_history' -o -name '.zsh_history' \) -delete 2>/dev/null || true
"${SUDO[@]}" rm -rf "$MNT/tmp"/*
"${SUDO[@]}" rm -rf "$MNT/var/tmp"/*
"${SUDO[@]}" rm -f "$MNT/var/lib/systemd/random-seed"
"${SUDO[@]}" tee "$MNT/etc/machine-id" </dev/null >/dev/null
"${SUDO[@]}" rm -f "$MNT/var/lib/dbus/machine-id"

if [ -d "$MNT/etc/ssh" ]; then
    "${SUDO[@]}" find "$MNT/etc/ssh" -maxdepth 1 -type f -name 'ssh_host_*' -delete
fi

# ssh-keygen -A is normally run by openssh-server's postinst only. After we
# remove the host keys, add a unit so first boot regenerates them before sshd.
if [ -x "$MNT/usr/sbin/sshd" ]; then
    log "Installing ssh host key regeneration unit"
    "${SUDO[@]}" install -D -m 0644 "$STAGE_DIR/ssh-hostkeys.service" \
        "$MNT/etc/systemd/system/unoq-ssh-hostkeys.service"
    "${SUDO[@]}" mkdir -p "$MNT/etc/systemd/system/multi-user.target.wants"
    "${SUDO[@]}" ln -sf ../unoq-ssh-hostkeys.service \
        "$MNT/etc/systemd/system/multi-user.target.wants/unoq-ssh-hostkeys.service"
fi

"${SUDO[@]}" sync
log "Unmounting"
"${SUDO[@]}" umount "$MNT"

log "Checking the filesystem"
set +e
"${SUDO[@]}" e2fsck -f -y "$ROOTFS_IMG"
rc=$?
set -e
if [ "$rc" -gt 1 ]; then
    die "e2fsck failed with exit code $rc"
fi

if [ "${ZEROFREE:-no}" = "yes" ]; then
    if command -v zerofree >/dev/null 2>&1; then
        log "Zeroing free blocks (this can take a while)"
        "${SUDO[@]}" zerofree "$ROOTFS_IMG"
    else
        warn "ZEROFREE=yes but zerofree is not installed"
    fi
fi

uuid_now="$(dumpe2fs -h "$ROOTFS_IMG" 2>/dev/null |
    awk -F': *' '/^Filesystem UUID:/ {print $2; exit}')"
if [ "$uuid_now" != "$ROOTFS_UUID" ]; then
    die "filesystem UUID changed from $ROOTFS_UUID to $uuid_now"
fi

free_blocks="$(dumpe2fs -h "$ROOTFS_IMG" 2>/dev/null |
    awk '/^Free blocks:/ {print $3; exit}')"
block_count="$(dumpe2fs -h "$ROOTFS_IMG" 2>/dev/null |
    awk '/^Block count:/ {print $3; exit}')"
free_pct=$((free_blocks * 100 / block_count))
log "Rootfs free space: ${free_pct}%"
if [ "$free_pct" -lt 10 ]; then
    warn "rootfs is more than 90% full; consider trimming content or growing the partition (and the QDL partition definition)"
fi
