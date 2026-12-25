#!/usr/bin/env bash
#
# Verify that the CardputerZeroQ driver stack is installed in the built rootfs
# image. Loop-mounts the image read-only, so this must run as root (in CI:
# `sudo ./tests/verify-driver.sh`).
#
# Usage: ./tests/verify-driver.sh [--allow-disabled] [ROOTFS_IMAGE]
#
# If CPQ_ENABLE != yes in config/build.conf, verification fails unless
# --allow-disabled (or VERIFY_ALLOW_DISABLED=1) is given explicitly: a skipped
# product stage must not look like a passing verification.
#
# ROOTFS_IMAGE defaults to work/upstream/*/disk-sdcard.img2. For the boot
# kernel (from work/upstream.env or cache/info.json, matching the pinned
# UPSTREAM_VERSION) and for any other kernel under /lib/modules that carries
# the driver stack, checks:
#   - /lib/modules/<kver>/extra/m5io/: m5io-hub-{core,gpio,i2c,spi,backlight,
#     uart,ir}.ko, tca8418_keypad_m5stack.ko, panel-elida-jd9852a.ko,
#     m5_bq27xxx_battery{,_i2c}.ko, bmi270_core.ko, bmi270_i2c.ko,
#     bmc150_magn.ko, bmc150_magn_bmi270.ko, bmm350.ko, bmm350_i2c.ko and
#     m5pmic.ko
#   - /lib/modules/<kver>/updates/cardputerzeroq-audio/: snd-soc-pm4125.ko,
#     snd-soc-wcd-mbhc.ko
#   - every installed driver .ko has "<kver> " vermagic
#   - /lib/modules/<kver>/modules.dep references the modules
#   - /lib/firmware/bmi270-init-data.fw
#   - DT overlays cardputerq-overlay.dtbo and jd9852a.dtbo, and absence of the
#     Raspberry Pi-only tca8418_m5stack.dtbo, the retired
#     cardputerzeroq-overlay.dtbo and the old extra/panel-elida-jd9852a.ko
#     location
#   - udev rules (and absence of the retired rule names), keymap, uapi header,
#     audio UCM/WirePlumber/GPIO service, userspace tools (m5hub_main_probe.py,
#     m5io_hubdev.py, m5io_hub_ota.py, cardputerzeroq-boot-mode) and
#     /etc/buildinfo provenance (driver and EFI boot keys)
#   - unless CPQ_KEEP_BUILD_DEPS=yes: no gcc/linux-headers-* packages remain
#     (parsed from /var/lib/dpkg/status)
#
set -euo pipefail

cd "$(dirname "$0")/.."
# shellcheck source=../config/build.conf
source config/build.conf
# shellcheck source=../lib/buildinfo.sh
source lib/buildinfo.sh

ALLOW_DISABLED=0
case "${VERIFY_ALLOW_DISABLED:-0}" in
    1 | yes | true) ALLOW_DISABLED=1 ;;
esac
ARGS=()
for arg in "$@"; do
    case "$arg" in
        --allow-disabled) ALLOW_DISABLED=1 ;;
        -h | --help)
            echo "usage: $0 [--allow-disabled] [ROOTFS_IMAGE]"
            exit 0
            ;;
        --*)
            echo "unknown option: $arg" >&2
            exit 2
            ;;
        *) ARGS+=("$arg") ;;
    esac
done
set -- "${ARGS[@]}"

WORK_DIR="${WORK_DIR:-work}"
CACHE_DIR="${CACHE_DIR:-cache}"
ROOTFS_PARTITION="${ROOTFS_PARTITION:-disk-sdcard.img2}"

# Non-audio modules. Upstream's install-drivers target uses one EXTRADIR for
# every module, which stage 25 sets to /lib/modules/<kver>/extra/m5io (so the
# panel, battery, IMU and PMIC drivers live there too).
EXTRA_M5IO_MODULES=(
    m5io-hub-core.ko
    m5io-hub-gpio.ko
    m5io-hub-i2c.ko
    m5io-hub-spi.ko
    m5io-hub-backlight.ko
    m5io-hub-uart.ko
    m5io-hub-ir.ko
    tca8418_keypad_m5stack.ko
    panel-elida-jd9852a.ko
    m5_bq27xxx_battery.ko
    m5_bq27xxx_battery_i2c.ko
    # imu-1.0/Makefile only forces these six CONFIG_* symbols; the SPI and
    # BMC150_MAGN_I2C variants are not built by the image kernel, so do not
    # require them (the vermagic loop still checks any .ko that is present).
    bmi270_core.ko
    bmi270_i2c.ko
    bmc150_magn.ko
    bmc150_magn_bmi270.ko
    bmm350.ko
    bmm350_i2c.ko
    m5pmic.ko
)
AUDIO_MODULES=(
    snd-soc-pm4125.ko
    snd-soc-wcd-mbhc.ko
)
# Module names as they appear (dash or underscore form) in modules.dep.
DEP_MODULES=(
    m5io-hub-core
    m5io-hub-gpio
    m5io-hub-i2c
    m5io-hub-spi
    m5io-hub-backlight
    m5io-hub-uart
    m5io-hub-ir
    tca8418_keypad_m5stack
    panel-elida-jd9852a
    m5_bq27xxx_battery
    m5_bq27xxx_battery_i2c
    bmi270_core
    bmi270_i2c
    bmc150_magn
    bmc150_magn_bmi270
    bmm350
    bmm350_i2c
    m5pmic
    snd-soc-pm4125
    snd-soc-wcd-mbhc
)

CHECKS=0
FAILURES=0
WARNINGS=0

ok() {
    CHECKS=$((CHECKS + 1))
    printf '  [ok]   %s\n' "$*"
}

fail() {
    CHECKS=$((CHECKS + 1))
    FAILURES=$((FAILURES + 1))
    printf '  [FAIL] %s\n' "$*" >&2
}

warn() {
    WARNINGS=$((WARNINGS + 1))
    printf '  [warn] %s\n' "$*" >&2
}

note() {
    printf '  [info] %s\n' "$*"
}

check_file() {
    local rel="$1"
    if [ -f "$MNT/$rel" ]; then
        ok "/$rel"
    else
        fail "missing: /$rel"
    fi
}

check_executable() {
    local rel="$1"
    if [ -f "$MNT/$rel" ] && [ -x "$MNT/$rel" ]; then
        ok "/$rel (executable)"
    elif [ -f "$MNT/$rel" ]; then
        fail "not executable: /$rel"
    else
        fail "missing: /$rel"
    fi
}

check_absent() {
    local rel="$1" reason="${2:-}"
    if [ -e "$MNT/$rel" ] || [ -L "$MNT/$rel" ]; then
        fail "unexpected file: /$rel${reason:+ ($reason)}"
    else
        ok "absent: /$rel"
    fi
}

vermagic_of() {
    local ko="$1" out=""
    if command -v modinfo >/dev/null 2>&1; then
        out="$(modinfo -F vermagic "$ko" 2>/dev/null || true)"
    fi
    if [ -z "$out" ]; then
        # Fallback when modinfo is unavailable or cannot parse the module.
        if command -v strings >/dev/null 2>&1; then
            out="$(strings "$ko" 2>/dev/null |
                awk '/^vermagic=/{sub(/^vermagic=/,""); print; exit}' || true)"
        else
            out="$(grep -a -o -m1 'vermagic=[^[:space:]]*' "$ko" 2>/dev/null || true)"
            out="${out#vermagic=}"
        fi
    fi
    printf '%s\n' "$out"
}

# --- Preconditions ----------------------------------------------------------

if [ "${CPQ_ENABLE:-yes}" != "yes" ]; then
    if [ "$ALLOW_DISABLED" -eq 1 ]; then
        echo "CPQ_ENABLE=${CPQ_ENABLE:-} in config/build.conf; CardputerZeroQ driver verification explicitly skipped (--allow-disabled / VERIFY_ALLOW_DISABLED=1)"
        exit 0
    fi
    echo "ERROR: CPQ_ENABLE=${CPQ_ENABLE:-} in config/build.conf; refusing to report a skipped driver stage as verified." >&2
    echo "Pass --allow-disabled or VERIFY_ALLOW_DISABLED=1 to skip explicitly." >&2
    exit 1
fi

if [ "$(id -u)" -ne 0 ]; then
    echo "must run as root (loop mount): sudo $0 [ROOTFS_IMAGE]" >&2
    exit 1
fi

IMAGE="${1:-${ROOTFS_IMAGE:-}}"
if [ -z "$IMAGE" ]; then
    IMAGE="$(find "$WORK_DIR/upstream" -type f -name "$ROOTFS_PARTITION" -print -quit 2>/dev/null || true)"
fi
if [ -z "$IMAGE" ] || [ ! -f "$IMAGE" ]; then
    echo "rootfs image not found: ${IMAGE:-$WORK_DIR/upstream/*/$ROOTFS_PARTITION}" >&2
    echo "usage: sudo $0 [ROOTFS_IMAGE]" >&2
    exit 1
fi

MNT="$(mktemp -d)"
cleanup() {
    umount "$MNT" 2>/dev/null || true
    rmdir "$MNT" 2>/dev/null || true
}
trap cleanup EXIT

echo "==> mounting $IMAGE read-only"
if ! mount -o loop,ro "$IMAGE" "$MNT"; then
    echo "failed to mount $IMAGE on $MNT" >&2
    exit 1
fi

# --- Boot kernel ------------------------------------------------------------

upstream_kernel=""
if [ -f "$WORK_DIR/upstream.env" ]; then
    # shellcheck source=/dev/null
    source "$WORK_DIR/upstream.env"
    upstream_kernel="${KERNEL:-}"
fi

boot_kver=""
boot_source=""
if [ -n "$upstream_kernel" ]; then
    boot_kver="${upstream_kernel#linux-image-}"
    boot_source="$WORK_DIR/upstream.env"
elif [ -f "$CACHE_DIR/info.json" ] && command -v python3 >/dev/null 2>&1; then
    kernel="$(python3 - "$CACHE_DIR/info.json" "${BOARD:-}" "${UPSTREAM_VERSION:-}" <<'PY'
import json
import sys

index, board, version = sys.argv[1:4]
try:
    with open(index, encoding="utf-8") as fh:
        data = json.load(fh)
except Exception:
    sys.exit(0)

releases = data.get("releases") or []
match = [
    r for r in releases
    if (not board or r.get("board") == board)
    and (not version or r.get("version") == version)
]
if not match and not version:
    latest = data.get("latest") or {}
    if latest.get("kernel") and (not board or latest.get("board") == board):
        match = [latest]
if match:
    print(match[-1].get("kernel", ""))
PY
)" || true
    if [ -n "$kernel" ]; then
        boot_kver="${kernel#linux-image-}"
        boot_source="$CACHE_DIR/info.json (UPSTREAM_VERSION=${UPSTREAM_VERSION:-latest}, BOARD=${BOARD:-})"
    fi
fi

echo "==> kernels"
if [ -n "$boot_kver" ]; then
    note "boot kernel: $boot_kver (from $boot_source)"
else
    warn "could not determine the boot kernel from $WORK_DIR/upstream.env or $CACHE_DIR/info.json; verifying every kernel under /lib/modules"
fi

installed_kvers=()
if [ -d "$MNT/lib/modules" ]; then
    while IFS= read -r kver; do
        if [ -n "$kver" ]; then
            installed_kvers+=("$kver")
        fi
    done < <(find "$MNT/lib/modules" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' 2>/dev/null | sort)
    note "installed kernels: ${installed_kvers[*]:-none}"
else
    fail "missing /lib/modules in image"
fi

declare -A target_seen=()
target_kvers=()
add_target() {
    local kver="$1"
    [ -n "$kver" ] || return 0
    [ -n "${target_seen[$kver]:-}" ] && return 0
    target_seen["$kver"]=1
    target_kvers+=("$kver")
}

add_kernels_from_list() {
    local list="$1" kver
    local -a parts=()
    [ -n "$list" ] || return 0
    read -r -a parts <<<"${list//,/ }"
    for kver in "${parts[@]}"; do
        add_target "$kver"
    done
}

# Kernels that must carry the driver stack: the boot kernel, any kernel that
# already has driver directories, and the configured/recorded build list.
if [ -n "$boot_kver" ]; then
    add_target "$boot_kver"
fi
for kver in "${installed_kvers[@]}"; do
    if [ -d "$MNT/lib/modules/$kver/extra/m5io" ] ||
        [ -d "$MNT/lib/modules/$kver/updates/cardputerzeroq-audio" ]; then
        add_target "$kver"
    fi
done
if [ -z "$boot_kver" ]; then
    # No boot kernel known: require every installed kernel to be covered.
    for kver in "${installed_kvers[@]}"; do
        add_target "$kver"
    done
fi
add_kernels_from_list "${CPQ_KVERS:-}"

buildinfo_kvers=""
if [ -f "$MNT/etc/buildinfo" ]; then
    buildinfo_kvers="$(awk -F= '$1 == "CPQ_KVERS" { sub(/^[^=]*=/, ""); print; exit }' \
        "$MNT/etc/buildinfo" 2>/dev/null || true)"
fi
add_kernels_from_list "$buildinfo_kvers"

# --- Kernel modules ---------------------------------------------------------

verify_kernel() {
    local kver="$1"
    local kdir="$MNT/lib/modules/$kver"
    local mod rel ko vm
    local -a dirs=()

    echo "==> kernel $kver"
    if [ ! -d "$kdir" ]; then
        fail "kernel $kver: /lib/modules/$kver not found"
        return 0
    fi

    echo "-- modules"
    for mod in "${EXTRA_M5IO_MODULES[@]}"; do
        check_file "lib/modules/$kver/extra/m5io/$mod"
    done
    for mod in "${AUDIO_MODULES[@]}"; do
        check_file "lib/modules/$kver/updates/cardputerzeroq-audio/$mod"
    done
    check_absent "lib/modules/$kver/extra/panel-elida-jd9852a.ko" \
        "retired cpQ location; the panel driver now lives in extra/m5io"

    echo "-- vermagic"
    if [ -d "$kdir/extra" ]; then
        dirs+=("$kdir/extra")
    fi
    if [ -d "$kdir/updates/cardputerzeroq-audio" ]; then
        dirs+=("$kdir/updates/cardputerzeroq-audio")
    fi
    if [ "${#dirs[@]}" -gt 0 ]; then
        while IFS= read -r ko; do
            rel="${ko#"$MNT"/}"
            vm="$(vermagic_of "$ko")"
            case "$vm" in
                "$kver "*) ok "/$rel (vermagic: ${vm%% *})" ;;
                "") fail "/$rel: could not read vermagic" ;;
                *) fail "/$rel: vermagic mismatch: '$vm' (expected prefix '$kver ')" ;;
            esac
        done < <(find "${dirs[@]}" -type f -name '*.ko' -print 2>/dev/null | sort)
    fi

    echo "-- modules.dep"
    if [ -f "$kdir/modules.dep" ]; then
        for mod in "${DEP_MODULES[@]}"; do
            if grep -Eq -- "(^|[[:space:]/])(${mod}|${mod//-/_})\\.ko" \
                "$kdir/modules.dep"; then
                ok "modules.dep references $mod"
            else
                fail "kernel $kver: modules.dep does not reference $mod"
            fi
        done
    else
        fail "kernel $kver: missing /lib/modules/$kver/modules.dep"
    fi
}

declare -A kernel_ok=()
if [ "${#target_kvers[@]}" -eq 0 ]; then
    fail "no kernels to verify (no boot kernel and no directories under /lib/modules)"
else
    for kver in "${target_kvers[@]}"; do
        before="$FAILURES"
        verify_kernel "$kver"
        if [ "$FAILURES" -eq "$before" ]; then
            kernel_ok["$kver"]=1
        else
            kernel_ok["$kver"]=0
        fi
    done
fi

echo "==> boot kernel coverage"
if [ -n "$boot_kver" ]; then
    if [ "${kernel_ok[$boot_kver]:-0}" -eq 1 ]; then
        ok "boot kernel $boot_kver (from $boot_source) is covered by the driver stack"
    else
        fail "boot kernel $boot_kver (from $boot_source) is not covered by the driver stack"
    fi
else
    covered=0
    for kver in "${target_kvers[@]}"; do
        if [ "${kernel_ok[$kver]:-0}" -eq 1 ]; then
            covered=$((covered + 1))
        fi
    done
    if [ "$covered" -gt 0 ]; then
        ok "$covered kernel(s) under /lib/modules covered by the driver stack"
    else
        fail "no kernel under /lib/modules is covered by the CardputerZeroQ driver stack"
    fi
fi

# --- Kernel-independent files -----------------------------------------------

echo "==> DT overlays"
for rel in \
    boot/firmware/overlays/cardputerq-overlay.dtbo \
    boot/firmware/overlays/jd9852a.dtbo; do
    check_file "$rel"
done
check_absent "boot/firmware/overlays/tca8418_m5stack.dtbo" \
    "Raspberry Pi-only overlay"
check_absent "boot/firmware/overlays/cardputerzeroq-overlay.dtbo" \
    "retired overlay name; upstream ships cardputerq-overlay.dtbo"

echo "==> firmware"
check_file "lib/firmware/bmi270-init-data.fw"

echo "==> udev rules, keymap, uapi header"
for rel in \
    etc/udev/rules.d/99-cardputerq-keyboard.rules \
    etc/udev/rules.d/99-cardputerq-lcd.rules \
    etc/udev/rules.d/99-cardputer-keyboard.rules \
    usr/share/keymaps/tca8418_keypad_m5stack_keymap.map \
    usr/include/linux/m5io-hub-uapi.h; do
    check_file "$rel"
done
check_absent "etc/udev/rules.d/99-cardputerzeroq-keyboard.rules" \
    "retired rule name"
check_absent "etc/udev/rules.d/99-cardputer-zero-keyboard.rules" \
    "retired rule name"

echo "==> audio stack"
for rel in \
    usr/share/alsa/ucm2/conf.d/qcm2290/Arduino-Imola-1.0.conf \
    usr/share/alsa/ucm2/Qualcomm/qcm2290/Arduino-Imola-HiFi.conf \
    etc/wireplumber/wireplumber.conf.d/50-cpq-s16.conf \
    etc/systemd/system/cpq-audio-gpio.service; do
    check_file "$rel"
done
check_executable "usr/local/bin/cpq-audio-gpio.sh"

wants_link="etc/systemd/system/multi-user.target.wants/cpq-audio-gpio.service"
if [ -L "$MNT/$wants_link" ]; then
    link_target="$(readlink "$MNT/$wants_link")"
    if [ "$link_target" = "../cpq-audio-gpio.service" ]; then
        ok "/$wants_link -> $link_target"
    else
        fail "/$wants_link points to '$link_target', expected '../cpq-audio-gpio.service'"
    fi
else
    fail "missing symlink: /$wants_link"
fi

echo "==> userspace tools"
check_executable "usr/local/bin/m5hub_main_probe.py"
check_executable "usr/local/bin/m5io_hubdev.py"
check_executable "usr/local/bin/m5io_hub_ota.py"
check_executable "usr/local/bin/cardputerzeroq-boot-mode"

# --- Provenance -------------------------------------------------------------

check_buildinfo() {
    local file="$MNT/etc/buildinfo"
    local key expected val
    local -a duplicate_keys=()

    echo "==> /etc/buildinfo"
    if [ ! -f "$file" ]; then
        fail "missing /etc/buildinfo"
        return 0
    fi
    ok "/etc/buildinfo"
    while IFS= read -r key; do
        [ -n "$key" ] || continue
        duplicate_keys+=("$key")
    done < <(buildinfo_duplicate_keys "$file")
    if [ "${#duplicate_keys[@]}" -eq 0 ]; then
        ok "/etc/buildinfo has no duplicate keys"
    else
        for key in "${duplicate_keys[@]}"; do
            fail "/etc/buildinfo has duplicate key: $key"
        done
    fi
    for key in PRODUCT UPSTREAM_VERSION CPQ_REPO CPQ_COMMIT CPQ_KVERS CPQ_PATCHES \
        CPQ_EFI_DTB CPQ_EFI_ENTRY CPQ_EFI_VIDEO CPQ_BOOT_TIMEOUT CPQ_STOCK_ENTRY; do
        val="$(awk -F= -v k="$key" '$1 == k { sub(/^[^=]*=/, ""); print; exit }' \
            "$file" 2>/dev/null || true)"
        expected=""
        case "$key" in
            PRODUCT) expected="${PRODUCT_NAME:-}" ;;
            UPSTREAM_VERSION) expected="${UPSTREAM_VERSION:-}" ;;
            CPQ_EFI_VIDEO) expected="${CPQ_EFI_VIDEO:-}" ;;
        esac
        if [ "$key" = "CPQ_EFI_VIDEO" ]; then
            if [ "$val" = "$expected" ]; then
                ok "$key=${val:-<empty>}"
            else
                fail "/etc/buildinfo: $key='$val' does not match config ('$expected')"
            fi
        elif [ -z "$val" ]; then
            fail "/etc/buildinfo: missing or empty $key="
        elif [ -n "$expected" ] && [ "$val" != "$expected" ]; then
            fail "/etc/buildinfo: $key=$val does not match config ($expected)"
        else
            ok "$key=$val"
        fi
    done
}

check_buildinfo

# --- Build-only packages and apt state --------------------------------------

check_no_build_deps() {
    local status="$MNT/var/lib/dpkg/status"
    local pkg
    local -a bad=()

    echo "==> build dependencies (CPQ_KEEP_BUILD_DEPS=${CPQ_KEEP_BUILD_DEPS:-no})"
    if [ ! -f "$status" ]; then
        fail "missing /var/lib/dpkg/status; cannot verify build dependency cleanup"
        return 0
    fi

    while IFS= read -r pkg; do
        [ -n "$pkg" ] || continue
        case "$pkg" in
            gcc | linux-headers-* | gcc-[0-9]* | libc6-dev*)
                case "$pkg" in
                    # Runtime libgcc support shipped by the Debian base image.
                    gcc-*-base) ;;
                    *) bad+=("$pkg") ;;
                esac
                ;;
        esac
    done < <(
        awk '
            /^Package: / { pkg = $2 }
            /^Status: / {
                if ($2 == "install" && $3 == "ok" && $4 == "installed") print pkg
            }
        ' "$status" | sort -u
    )

    if [ "${#bad[@]}" -eq 0 ]; then
        ok "no gcc/libc6-dev/linux-headers-* packages installed"
    else
        fail "build-only packages still installed: ${bad[*]}"
    fi
}

if [ "${CPQ_KEEP_BUILD_DEPS:-no}" = "yes" ]; then
    echo "==> build dependencies (CPQ_KEEP_BUILD_DEPS=yes)"
    note "keeping build dependencies is requested; skipping absence check"
else
    check_no_build_deps
fi

echo "==> apt caches (informational)"
deb_count="$(find "$MNT/var/cache/apt/archives" -maxdepth 1 -type f -name '*.deb' -print 2>/dev/null | wc -l || true)"
if [ "$deb_count" -eq 0 ]; then
    ok "/var/cache/apt/archives has no .deb files"
else
    warn "/var/cache/apt/archives still has $deb_count .deb file(s)"
fi
list_count="$(find "$MNT/var/lib/apt/lists" -maxdepth 1 -type f -print 2>/dev/null | wc -l || true)"
if [ "$list_count" -eq 0 ]; then
    ok "/var/lib/apt/lists is empty"
else
    warn "/var/lib/apt/lists still has $list_count file(s)"
fi

# --- Summary ----------------------------------------------------------------

echo
echo "==> summary"
printf 'checks: %d, passed: %d, failed: %d, warnings: %d\n' \
    "$CHECKS" "$((CHECKS - FAILURES))" "$FAILURES" "$WARNINGS"
if [ "$FAILURES" -eq 0 ]; then
    echo "PASS: CardputerZeroQ driver stack verified in $IMAGE"
    exit 0
else
    echo "FAIL: $FAILURES check(s) failed in $IMAGE" >&2
    exit 1
fi
