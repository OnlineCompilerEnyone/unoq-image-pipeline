#!/usr/bin/env bash
#
# Runs as root inside the arm64 image chroot (called by 25-cardputerzeroq).
# Installs build dependencies, then delegates all driver and boot/system
# installation to the upstream CardputerQ installer:
#   modules/CardputerQ/install.sh --no-deps --arch arm64
# The rootfs is chroot / and the ESP is mounted at /boot/efi by stage 25, so
# the upstream installer exercises the same path as an online install.
# Build-only packages are purged again afterwards unless
# CPQ_KEEP_BUILD_DEPS=yes.
#
# Usage: build-in-chroot.sh BUILD_DIR
# Env:   KVERS (space-separated kernel releases), BOOT_KVER, CPQ_KEEP_BUILD_DEPS,
#        CPQ_BUILD_PACKAGES (extra apt packages for the build),
#        CPQ_EFI_ENTRY, CPQ_EFI_TIMEOUT, CPQ_EFI_VIDEO
#
set -euo pipefail

BUILD_DIR="$1"
: "${KVERS:?KVERS is not set}"
: "${BOOT_KVER:?BOOT_KVER is not set}"
cd "$BUILD_DIR/modules"

log() { printf '[chroot] %s\n' "$*"; }
warn() { printf '[chroot] WARN: %s\n' "$*" >&2; }
die() { printf '[chroot] ERROR: %s\n' "$*" >&2; exit 1; }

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

# --- Upstream CardputerQ install ---------------------------------------------
CPQ_DIR="$BUILD_DIR/modules/CardputerQ"
[ -x "$CPQ_DIR/install.sh" ] || die "missing upstream installer: $CPQ_DIR/install.sh"

log "Running upstream CardputerQ installer for: $KVERS"
(
    cd "$CPQ_DIR"
    ROOTFSPATH=/ \
        ARCH=arm64 \
        KVERS="$KVERS" \
        BOOT_KVER="$BOOT_KVER" \
        ESP_PATH=/boot/efi \
        OVERLAYDIR=/boot/firmware/overlays \
        KERNEL_CMDLINE=/etc/kernel/cmdline \
        BOOT_ENTRY="${CPQ_EFI_ENTRY:-cardputerzeroq.conf}" \
        BOOT_TIMEOUT="${CPQ_EFI_TIMEOUT:-0}" \
        BOOT_VIDEO_ARG="${CPQ_EFI_VIDEO-}" \
        ./install.sh --no-deps --arch arm64
)

log "Installed modules:"
find /lib/modules/*/extra/m5io /lib/modules/*/updates/cardputerzeroq-audio \
    -name '*.ko' -printf '  %p\n' 2>/dev/null | sort || true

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
