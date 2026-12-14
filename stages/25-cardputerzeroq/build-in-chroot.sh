#!/usr/bin/env bash
#
# Runs as root inside the arm64 image chroot (called by 25-cardputerzeroq).
# Builds the CardputerZeroQ drivers against linux-headers-<kver> for every
# kernel in $KVERS and installs them into the image. Build-only packages are
# purged again afterwards unless CPQ_KEEP_BUILD_DEPS=yes.
#
# Usage: build-in-chroot.sh BUILD_DIR
# Env:   KVERS (space-separated kernel releases), CPQ_KEEP_BUILD_DEPS,
#        CPQ_BUILD_PACKAGES (extra apt packages for the build)
#
set -euo pipefail

BUILD_DIR="$1"
: "${KVERS:?KVERS is not set}"
: "${BOOT_KVER:?BOOT_KVER is not set}"
cd "$BUILD_DIR/modules"

log() { printf '[chroot] %s\n' "$*"; }
warn() { printf '[chroot] WARN: %s\n' "$*" >&2; }
die() { printf '[chroot] ERROR: %s\n' "$*" >&2; exit 1; }

OVERLAYDIR="/boot/firmware/overlays"
NPROC="$(nproc)"
read -r -a kvers <<<"$KVERS"

# --- Build dependencies -------------------------------------------------------
dpkg-query -W -f='${binary:Package} ${Version}\n' | sort >/tmp/cpq-pkgs-before
apt-get update

# Kernel modules only need gcc, the kernel headers and binutils. gcc merely
# recommends libc6-dev, which --no-install-recommends skips; installing it
# would drag in a newer libc6 and upgrade the vendor glibc package set.
build_pkgs=(gcc make cpp device-tree-compiler kmod)
for kver in "${kvers[@]}"; do
    build_pkgs+=("linux-headers-$kver")
done
# shellcheck disable=SC2206 # intentional word splitting of an optional list
build_pkgs+=(${CPQ_BUILD_PACKAGES:-})
log "Installing build dependencies: ${build_pkgs[*]}"
apt-get install -y --no-install-recommends "${build_pkgs[@]}"
dpkg-query -W -f='${binary:Package} ${Version}\n' | sort >/tmp/cpq-pkgs-after

# Preinstalled packages whose version changed (pulled in as dependencies).
changed="$(join /tmp/cpq-pkgs-before /tmp/cpq-pkgs-after | awk '$2 != $3')"
if [ -n "$changed" ]; then
    printf '[chroot] WARN: build dependencies changed preinstalled packages:\n%s\n' "$changed" >&2
fi
log "Compiler: $(gcc --version | head -1)"

# --- Kernel modules, per kernel -----------------------------------------------
clean_objects() {
    find "$@" \( -name '*.o' -o -name '*.ko' -o -name '*.mod' -o -name '*.mod.c' \
        -o -name '.*.cmd' -o -name 'modules.order' -o -name 'Module.symvers' \) -delete
}

build_for_kernel() {
    local kver="$1"
    local kdir="/usr/src/linux-headers-$kver"
    local extradir="/lib/modules/$kver/extra"

    [ -d "/lib/modules/$kver" ] || die "kernel $kver is not installed in the image"
    [ -f "$kdir/Makefile" ] || die "kernel headers not found: $kdir"
    [ -f "$kdir/include/config/auto.conf" ] || die "kernel headers are not prepared: $kdir"
    log "== kernel $kver ($(grep '^CONFIG_CC_VERSION_TEXT=' "$kdir/include/config/auto.conf" || true))"

    # Pass everything explicitly: inside the chroot `uname -r` is the build
    # host's kernel, which the upstream Makefiles use as their default.
    local mk=(
        ARCH=arm64 CROSS_COMPILE=
        KERNELDIR="$kdir" KVER="$kver"
        ROOTFSPATH= OVERLAYDIR="$OVERLAYDIR"
    )

    # Start from clean trees so a previous kernel's objects are not reused.
    clean_objects CardputerZeroQ tca8418-1.0 jd9852a

    # install-tca8418 also installs the keymap, its udev rule and a
    # tca8418_m5stack.dtbo (a Raspberry Pi overlay, removed below).
    log "M5IO-HUB modules + TCA8418 keyboard"
    make -C CardputerZeroQ "-j$NPROC" "${mk[@]}" module
    make -C CardputerZeroQ "${mk[@]}" EXTRADIR="$extradir/m5io" \
        TCA8418_DIR="$BUILD_DIR/modules/tca8418-1.0" \
        install-module install-tca8418

    log "JD9852A DSI panel"
    make -C jd9852a "-j$NPROC" "${mk[@]}" EXTRADIR="$extradir" install

    log "PM4125 / WCD MBHC audio overrides"
    make -C CardputerZeroQ/audio/kernel "-j$NPROC" "${mk[@]}" \
        UPDATESDIR="/lib/modules/$kver/updates/cardputerzeroq-audio" install

    depmod -a "$kver"
    log "Installed modules for $kver:"
    find "/lib/modules/$kver/extra" "/lib/modules/$kver/updates/cardputerzeroq-audio" \
        -name '*.ko' -printf '  %P\n' | sort
    # Every built module must carry this kernel's vermagic, or modprobe will
    # reject it with "Invalid module format".
    local ko vm
    while IFS= read -r ko; do
        vm="$(modinfo -F vermagic "$ko")"
        case "$vm" in
            "$kver "*) ;;
            *) die "vermagic mismatch in $ko: $vm" ;;
        esac
    done < <(find "/lib/modules/$kver/extra" "/lib/modules/$kver/updates/cardputerzeroq-audio" -name '*.ko')
}

for kver in "${kvers[@]}"; do
    build_for_kernel "$kver"
done

# --- Kernel-independent files -------------------------------------------------
# DT overlays. The QRB2210 boot flow does not load .dtbo files by itself; they
# are installed so a merged DTB can be produced on the device (fdtoverlay).
log "DT overlays -> $OVERLAYDIR"
make -C CardputerZeroQ ARCH=arm64 KERNELDIR="/usr/src/linux-headers-$BOOT_KVER" \
    OVERLAYDIR="$OVERLAYDIR" ROOTFSPATH= install-dtbs
# Built by `make -C jd9852a install`; its Makefile does not install it.
install -D -m 0644 jd9852a/jd9852a.dtbo "$OVERLAYDIR/jd9852a.dtbo"
# install-tca8418 copied a Raspberry Pi overlay (brcm,bcm2837, targets
# &gpio/&m5ioe1); the QRB2210 keypad node lives in cardputerzeroq-overlay.dts,
# so do not ship a .dtbo that cannot be merged into this board's DTB.
rm -f "$OVERLAYDIR/tca8418_m5stack.dtbo"
ls -l "$OVERLAYDIR"

# --- Merged EFI DTB for the boot kernel --------------------------------------
# QRB2210's systemd-boot flow does not dynamically load .dtbo files; merge the
# stock DTB, the video/sound overlay and the CardputerZeroQ overlays into one
# complete DTB that the driver boot entry can point at.
log "Merging EFI DTB for $BOOT_KVER"
for tool in fdtoverlay fdtget; do
    command -v "$tool" >/dev/null 2>&1 ||
        die "missing $tool (device-tree-compiler is required for the EFI DTB merge)"
done
BASE_DIR="/usr/lib/linux-image-$BOOT_KVER/qcom"
BASE_DTB="$BASE_DIR/qrb2210-arduino-imola.dtb"
VIDEO_DTBO="$BASE_DIR/qrb2210-arduino-imola-video_sound-usbc.dtbo"
EFI_OUT="$BUILD_DIR/efi"
MERGED_DTB="$EFI_OUT/qrb2210-arduino-imola-cardputerzeroq.dtb"
[ -f "$BASE_DTB" ] || die "base DTB not found: $BASE_DTB"
[ -f "$VIDEO_DTBO" ] || die "video/sound overlay not found: $VIDEO_DTBO"
install -d "$EFI_OUT"
fdtoverlay -i "$BASE_DTB" -o "$EFI_OUT/merged-video.dtb" "$VIDEO_DTBO"
fdtoverlay -i "$EFI_OUT/merged-video.dtb" -o "$EFI_OUT/merged-cardputerzeroq.dtb" \
    "$OVERLAYDIR/cardputerzeroq-overlay.dtbo"
fdtoverlay -i "$EFI_OUT/merged-cardputerzeroq.dtb" -o "$MERGED_DTB" \
    "$OVERLAYDIR/jd9852a.dtbo"

[ "$(fdtget "$MERGED_DTB" /soc@0/geniqup@4ac0000/spi@4a80000 status)" = "okay" ] ||
    die "merged DTB: SE0 SPI is not enabled"
[ "$(fdtget "$MERGED_DTB" /soc@0/geniqup@4ac0000/i2c@4a80000 status)" = "disabled" ] ||
    die "merged DTB: SE0 I2C is still enabled"
[ "$(fdtget "$MERGED_DTB" /soc@0/geniqup@4ac0000/i2c@4a84000/encoder@58 status)" = "disabled" ] ||
    die "merged DTB: ANX7625 bridge is still enabled"
[ "$(fdtget "$MERGED_DTB" /soc@0/geniqup@4ac0000/spi@4a80000/spidev@0 compatible)" = "m5stack,m5io-hub" ] ||
    die "merged DTB: SE0 spidev@0 is not bound to m5stack,m5io-hub"
grep -a -q 'elida,jd9852' "$MERGED_DTB" || die "merged DTB misses the JD9852 panel"
grep -a -q 'm5stack,m5io-hub' "$MERGED_DTB" || die "merged DTB misses the M5IO-HUB node"
log "Merged DTB: $MERGED_DTB ($(stat -c%s "$MERGED_DTB") bytes)"

log "udev rules, uapi header"
make -C CardputerZeroQ ROOTFSPATH= install-rules install-uapi

log "Audio UCM, WirePlumber rule, GPIO enable service"
AUDIO=CardputerZeroQ/audio
install -D -m 0644 "$AUDIO/ucm/Arduino-Imola-1.0.conf" \
    /usr/share/alsa/ucm2/conf.d/qcm2290/Arduino-Imola-1.0.conf
install -D -m 0644 "$AUDIO/ucm/Arduino-Imola-HiFi.conf" \
    /usr/share/alsa/ucm2/Qualcomm/qcm2290/Arduino-Imola-HiFi.conf
install -D -m 0644 "$AUDIO/system/50-cpq-s16.conf" \
    /etc/wireplumber/wireplumber.conf.d/50-cpq-s16.conf
install -D -m 0755 "$AUDIO/system/cpq-audio-gpio.sh" /usr/local/bin/cpq-audio-gpio.sh
install -D -m 0644 "$AUDIO/system/cpq-audio-gpio.service" \
    /etc/systemd/system/cpq-audio-gpio.service
# Offline equivalent of `systemctl enable` (WantedBy=multi-user.target).
mkdir -p /etc/systemd/system/multi-user.target.wants
ln -sf ../cpq-audio-gpio.service \
    /etc/systemd/system/multi-user.target.wants/cpq-audio-gpio.service

log "Userspace tools -> /usr/local/bin"
for tool in CardputerZeroQ/tools/*.py; do
    install -D -m 0755 "$tool" "/usr/local/bin/$(basename "$tool")"
done

# --- Remove build-only packages -----------------------------------------------
if [ "${CPQ_KEEP_BUILD_DEPS:-no}" = "yes" ]; then
    log "CPQ_KEEP_BUILD_DEPS=yes: keeping compilers and kernel headers"
else
    # Purge exactly the packages that this script added. kmod provides
    # depmod/modinfo/modprobe at runtime, so keep it if the image did not
    # already ship it.
    added=()
    while IFS= read -r pkg; do
        case "${pkg%%:*}" in
            kmod) log "Keeping runtime package: $pkg" ;;
            *) added+=("$pkg") ;;
        esac
    done < <(
        join -v 2 <(awk '{print $1}' /tmp/cpq-pkgs-before) \
                  <(awk '{print $1}' /tmp/cpq-pkgs-after)
    )
    if [ "${#added[@]}" -gt 0 ]; then
        log "Purging ${#added[@]} build-only packages"
        apt-get purge -y "${added[@]}"
    fi
fi
apt-get clean
rm -f /tmp/cpq-pkgs-before /tmp/cpq-pkgs-after
log "done"
