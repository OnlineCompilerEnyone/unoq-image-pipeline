#!/usr/bin/env bash
#
# 25-cardputerzeroq: build and install the CardputerZeroQ drivers from
# m5stack-linux-dtoverlays (CPQ_REF; default main = latest upstream) into the rootfs.
#
# The rootfs and the ESP (mounted at /boot/efi inside the chroot) are both
# mounted first; the upstream modules/CardputerQ/install.sh entry point then
# builds/installs the drivers and performs the boot/system adjustments
# (merged DTB, systemd-boot entry, video= kernel option, boot-mode helper).
# Keeping the install logic upstream means the same path runs online on a
# booted CardputerQ and offline in this image-build chroot.
#
# Installed into the rootfs:
# Modules are built for the boot kernel (and CPQ_KVERS, if set):
#   - m5io-hub-*.ko (7), tca8418_keypad_m5stack.ko,
#     panel-elida-jd9852a.ko, m5_bq27xxx_battery*.ko,
#     bmi270_core.ko, bmi270_i2c.ko, bmc150_magn.ko,
#     bmc150_magn_bmi270.ko, bmm350.ko, bmm350_i2c.ko, m5pmic.ko
#                                  /lib/modules/<kver>/extra/m5io/
#   - snd-soc-pm4125/wcd-mbhc.ko   /lib/modules/<kver>/updates/cardputerzeroq-audio/
#   - bmi270-init-data.fw          /lib/firmware/
#   - DT overlays (.dtbo)          /boot/firmware/overlays/ (merge inputs)
#   - udev rules, keymap, uapi header, audio UCM/WirePlumber/GPIO service,
#     userspace tools              /usr/local/bin/
#
# Stage 26-efi-boot only verifies the resulting ESP layout and records the EFI
# provenance; it no longer performs any boot configuration writes.
#
set -euo pipefail

# shellcheck source=../../lib/common.sh
source "$REPO_ROOT/lib/common.sh"
# shellcheck source=../../lib/chroot.sh
source "$REPO_ROOT/lib/chroot.sh"
# shellcheck source=../../lib/buildinfo.sh
source "$REPO_ROOT/lib/buildinfo.sh"
source_state "$WORK_DIR/upstream.env"
source_state "$WORK_DIR/image.env"

if [ "${CPQ_ENABLE:-yes}" != "yes" ]; then
    log "CPQ_ENABLE=${CPQ_ENABLE:-}; skipping CardputerZeroQ drivers"
    exit 0
fi

require_cmd git mount umount chroot mountpoint awk install find
[ -n "${CPQ_REPO_URL:-}" ] || die "CPQ_REPO_URL is not set"
CPQ_REF="${CPQ_REF:-main}"
[ -n "${ESP_PARTITION:-}" ] || die "ESP_PARTITION is not set"

SUDO=()
if [ "$(id -u)" -ne 0 ]; then
    SUDO=(sudo)
fi

if [ "$(uname -m)" != "aarch64" ] && [ ! -e /proc/sys/fs/binfmt_misc/qemu-aarch64 ]; then
    die "arm64 binfmt is not registered (needed to build modules in the chroot)"
fi

# info.json names the kernel the image boots, e.g.
# linux-image-7.2.11-arduino1+ -> 7.2.11-arduino1+. It must be installed.
BOOT_KVER="${KERNEL#linux-image-}"
[ -n "$BOOT_KVER" ] || die "cannot derive the kernel version from KERNEL=$KERNEL"

# --- Fetch the driver source on the build host ------------------------------
SRC="$WORK_DIR/cardputerzeroq-src"
SPARSE_DIRS=(
    modules/CardputerQ
    modules/tca8418-1.0
    modules/jd9852a
    modules/bq27220-1.0
    modules/imu-1.0
    modules/m5pmic
)
log "Fetching $CPQ_REPO_URL at $CPQ_REF"
rm -rf "$SRC"
git init -q "$SRC"
git -C "$SRC" remote add origin "$CPQ_REPO_URL"
git -C "$SRC" sparse-checkout set "${SPARSE_DIRS[@]}"
# shellcheck source=../../lib/git-retry.sh
source "$REPO_ROOT/lib/git-retry.sh"
git_retry -C "$SRC" fetch -q --depth 1 --filter=blob:none origin "$CPQ_REF"
# Partial checkouts may fetch missing blobs.
git_retry -C "$SRC" checkout -q FETCH_HEAD
CPQ_COMMIT="$(git -C "$SRC" rev-parse HEAD)"
case "$CPQ_COMMIT" in
    "$CPQ_REF"*) ;;
    *) log "CPQ_REF $CPQ_REF resolved to $CPQ_COMMIT (recorded as CPQ_COMMIT)" ;;
esac
for dir in "${SPARSE_DIRS[@]}"; do
    [ -f "$SRC/$dir/Makefile" ] || die "missing $dir/Makefile in $CPQ_REPO_URL@$CPQ_COMMIT"
done
log "Driver source: $CPQ_COMMIT"

# Local backports on top of the fetched commit (kept small and recorded in
# /etc/buildinfo so the built driver source stays reproducible).
PATCHES=()
for patch in "$STAGE_DIR"/patches/*.patch; do
    [ -f "$patch" ] || continue
    log "Applying $(basename "$patch")"
    git -C "$SRC" apply --check "$patch"
    git -C "$SRC" apply "$patch"
    PATCHES+=("$(basename "$patch")")
done
if [ "${#PATCHES[@]}" -gt 0 ]; then
    PATCH_LIST="${PATCHES[*]}"
else
    PATCH_LIST="none"
fi

# --- Mount rootfs + ESP and install inside the chroot -----------------------
MNT="$WORK_DIR/rootfs"
ESP_IMG="$(dirname "$ROOTFS_IMG")/$ESP_PARTITION"
if [ ! -f "$ESP_IMG" ]; then
    ESP_IMG="$(find "$EXTRACT_DIR" -type f -name "$ESP_PARTITION" -print -quit 2>/dev/null || true)"
fi
[ -n "$ESP_IMG" ] && [ -f "$ESP_IMG" ] || die "ESP image not found: $ESP_PARTITION"
ESP_MNT="$MNT/boot/efi"
cleanup() {
    local rc=0
    set +e
    if mountpoint -q "$ESP_MNT" 2>/dev/null; then
        "${SUDO[@]}" umount "$ESP_MNT" || {
            warn "failed to unmount $ESP_MNT; trying lazy unmount"
            "${SUDO[@]}" umount -l "$ESP_MNT" 2>/dev/null || rc=1
        }
    fi
    chroot_teardown "$MNT"
    local sub
    for sub in "$MNT/dev/pts" "$MNT/dev" "$MNT/proc" "$MNT/sys" "$MNT"; do
        if mountpoint -q "$sub" 2>/dev/null; then
            warn "failed to unmount $sub"
            rc=1
        fi
    done
    return "$rc"
}
trap 'rc=$?; cleanup || true; exit "$rc"' EXIT
chroot_setup "$ROOTFS_IMG" "$MNT"
log "Mounting ESP $ESP_IMG on $ESP_MNT"
"${SUDO[@]}" mkdir -p "$ESP_MNT"
"${SUDO[@]}" mount -o loop "$ESP_IMG" "$ESP_MNT"

# Build for the boot kernel by default. CPQ_KVERS (comma or space separated)
# adds other kernels installed in the image; the boot kernel must be listed.
if [ -n "${CPQ_KVERS:-}" ]; then
    read -r -a kvers <<<"${CPQ_KVERS//,/ }"
else
    kvers=("$BOOT_KVER")
fi
case " ${kvers[*]} " in
    *" $BOOT_KVER "*) ;;
    *) die "boot kernel $BOOT_KVER (from info.json) is not in the build list: ${kvers[*]}" ;;
esac
KVERS="${kvers[*]}"
log "Kernels: $KVERS (boot: $BOOT_KVER)"

BUILD_DIR=/tmp/cardputerzeroq-build
"${SUDO[@]}" rm -rf "$MNT$BUILD_DIR"
"${SUDO[@]}" mkdir -p "$MNT$BUILD_DIR"
"${SUDO[@]}" cp -a "$SRC/modules" "$MNT$BUILD_DIR/"
"${SUDO[@]}" install -m 0755 "$STAGE_DIR/build-in-chroot.sh" "$MNT$BUILD_DIR/build-in-chroot.sh"

log "Building CardputerZeroQ drivers inside the chroot"
chroot_run "$MNT" \
    KVERS="$KVERS" \
    BOOT_KVER="$BOOT_KVER" \
    CPQ_KEEP_BUILD_DEPS="${CPQ_KEEP_BUILD_DEPS:-no}" \
    CPQ_BUILD_PACKAGES="${CPQ_BUILD_PACKAGES:-}" \
    CPQ_EFI_ENTRY="${CPQ_EFI_ENTRY:-cardputerzeroq.conf}" \
    CPQ_EFI_TIMEOUT="${CPQ_EFI_TIMEOUT:-0}" \
    CPQ_EFI_VIDEO="${CPQ_EFI_VIDEO:-}" \
    /bin/bash "$BUILD_DIR/build-in-chroot.sh" "$BUILD_DIR"

"${SUDO[@]}" rm -rf "$MNT$BUILD_DIR"

log "Recording driver provenance in /etc/buildinfo"
# Replace only the keys this stage owns so reruns never append duplicates,
# while preserving CPQ_EFI_* (stage 26) and other stages' keys.
BUILDINFO_TMP="$WORK_DIR/buildinfo.tmp"
buildinfo_compose "$MNT/etc/buildinfo" "$BUILDINFO_CPQ_DRIVER_DROP" \
    "CPQ_REPO=$CPQ_REPO_URL" \
    "CPQ_COMMIT=$CPQ_COMMIT" \
    "CPQ_KVERS=$KVERS" \
    "CPQ_PATCHES=$PATCH_LIST" >"$BUILDINFO_TMP"
"${SUDO[@]}" install -m 0644 "$BUILDINFO_TMP" "$MNT/etc/buildinfo"
rm -f "$BUILDINFO_TMP"

"${SUDO[@]}" sync
cleanup || die "failed to unmount ESP/rootfs"
trap - EXIT
log "CardputerZeroQ drivers installed for: $KVERS (boot configuration applied by upstream installer)"
