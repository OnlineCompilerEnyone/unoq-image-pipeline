#!/usr/bin/env bash
#
# Verify the APPLaunch launcher installation in the built UNO Q image.
# Loop-mounts the rootfs and home images read-only, so this must run as root
# (in CI: `sudo ./tests/verify-launcher.sh`).
#
# Usage: ./tests/verify-launcher.sh [ROOTFS_IMAGE]
#
# Checks:
#   - the applaunch package is installed at the pinned LAUNCHER_VERSION and
#     architecture arm64
#   - /usr/share/APPLaunch/bin/M5CardputerZero-APPLaunch and LaunchWizard are
#     executable; the APPLaunch user unit exists
#   - the per-user enable link lives on the separate home partition
#     (/home/<LAUNCHER_USER>/.config/systemd/user/default.target.wants) and is
#     owned by UID 1000; no global user enable exists
#   - the rootfs keeps /home/<user> as a directory and its /etc/fstab entry
#     matches the home image UUID
#   - kiosk mode: linger is enabled, default.target is multi-user.target,
#     LightDM is not enabled, user@1000 orders after local-fs and the audio
#     GPIO service
#   - backlight udev rule, applaunch-power tmpfiles override and the
#     installed.deb rollback copy are present; CardputerZero's ADB hotplug
#     unit is not enabled; Arduino's adbd enable state and /adb_keys presence
#     are unchanged from before the package install
#   - /etc/buildinfo carries the LAUNCHER_* provenance keys (including the
#     ADB before/after states)
#
set -euo pipefail

cd "$(dirname "$0")/.."
# shellcheck source=../config/build.conf
source config/build.conf

WORK_DIR="${WORK_DIR:-work}"
CACHE_DIR="${CACHE_DIR:-cache}"
ROOTFS_PARTITION="${ROOTFS_PARTITION:-disk-sdcard.img2}"
HOME_PARTITION="${HOME_PARTITION:-disk-sdcard.img3}"
LAUNCHER_USER="${LAUNCHER_USER:-arduino}"
LAUNCHER_KIOSK="${LAUNCHER_KIOSK:-yes}"

if [ "${LAUNCHER_ENABLE:-yes}" != "yes" ]; then
    echo "LAUNCHER_ENABLE=${LAUNCHER_ENABLE:-} in config/build.conf; launcher is disabled, skipping verification"
    exit 0
fi

if [ "$(id -u)" -ne 0 ]; then
    echo "must run as root (loop mount): sudo $0 [ROOTFS_IMAGE]" >&2
    exit 1
fi
command -v dumpe2fs >/dev/null 2>&1 || {
    echo "dumpe2fs not found (e2fsprogs is required)" >&2
    exit 1
}

IMAGE="${1:-}"
if [ -z "$IMAGE" ]; then
    IMAGE="$(find "$WORK_DIR/upstream" -type f -name "$ROOTFS_PARTITION" -print -quit 2>/dev/null || true)"
fi
[ -n "$IMAGE" ] && [ -f "$IMAGE" ] || {
    echo "rootfs image not found: $ROOTFS_PARTITION under $WORK_DIR/upstream" >&2
    exit 1
}

HOME_IMAGE="$(dirname "$IMAGE")/$HOME_PARTITION"
if [ ! -f "$HOME_IMAGE" ]; then
    HOME_IMAGE="$(find "$WORK_DIR/upstream" -type f -name "$HOME_PARTITION" -print -quit 2>/dev/null || true)"
fi
if [ -z "$HOME_IMAGE" ] || [ ! -f "$HOME_IMAGE" ]; then
    echo "home image not found: $HOME_PARTITION" >&2
    exit 1
fi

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

check_exec() {
    local rel="$1"
    if [ -x "$MNT/$rel" ]; then
        ok "/$rel"
    else
        fail "missing or not executable: /$rel"
    fi
}

check_contains() {
    local rel="$1" needle="$2"
    if [ -f "$MNT/$rel" ] && grep -Fq -- "$needle" "$MNT/$rel"; then
        ok "/$rel contains: $needle"
    else
        fail "/$rel missing: $needle"
    fi
}

buildinfo_val() {
    local key="$1"
    if [ -f "$MNT/etc/buildinfo" ]; then
        awk -F= -v k="$key" '$1 == k { print substr($0, index($0, "=") + 1); exit }' "$MNT/etc/buildinfo"
    fi
}

MNT="$(mktemp -d)"
HOME_MNT="$(mktemp -d)"
cleanup() {
    umount "$HOME_MNT" 2>/dev/null || true
    umount "$MNT" 2>/dev/null || true
    rmdir "$HOME_MNT" 2>/dev/null || true
    rmdir "$MNT" 2>/dev/null || true
}
trap cleanup EXIT

echo "==> mounting $IMAGE read-only"
if ! mount -o loop,ro "$IMAGE" "$MNT"; then
    echo "failed to mount $IMAGE on $MNT" >&2
    exit 1
fi
echo "==> mounting $HOME_IMAGE read-only"
if ! mount -o loop,ro "$HOME_IMAGE" "$HOME_MNT"; then
    echo "failed to mount $HOME_IMAGE on $HOME_MNT" >&2
    exit 1
fi

# --- Package ----------------------------------------------------------------

echo "==> package"
STATUS_FILE="$MNT/var/lib/dpkg/status"
APPLAUNCH_STANZA=""
if [ -f "$STATUS_FILE" ]; then
    APPLAUNCH_STANZA="$(awk 'BEGIN { RS = "" } index($0, "Package: applaunch\n") == 1 { print; exit }' "$STATUS_FILE")"
fi

if [ -n "$APPLAUNCH_STANZA" ]; then
    ok "dpkg: package applaunch present"
else
    fail "dpkg: package applaunch not installed"
fi

PKG_VERSION="$(printf '%s\n' "$APPLAUNCH_STANZA" | awk '$1 == "Version:" { print $2; exit }')"
PKG_ARCH="$(printf '%s\n' "$APPLAUNCH_STANZA" | awk '$1 == "Architecture:" { print $2; exit }')"
PKG_STATUS="$(printf '%s\n' "$APPLAUNCH_STANZA" | awk '/^Status: / { sub(/^Status: /, ""); print; exit }')"
[ -n "$PKG_VERSION" ] && ok "applaunch version: $PKG_VERSION" || fail "cannot read applaunch Version"
[ "$PKG_ARCH" = "arm64" ] && ok "applaunch architecture: arm64" || fail "applaunch architecture: ${PKG_ARCH:-missing}"
[ "$PKG_STATUS" = "install ok installed" ] && ok "applaunch Status: install ok installed" ||
    fail "applaunch Status: ${PKG_STATUS:-missing}"
if [ -n "${LAUNCHER_VERSION:-}" ]; then
    if [ "$PKG_VERSION" = "$LAUNCHER_VERSION" ]; then
        ok "applaunch version matches LAUNCHER_VERSION ($LAUNCHER_VERSION)"
    else
        fail "applaunch version $PKG_VERSION != LAUNCHER_VERSION $LAUNCHER_VERSION"
    fi
fi

if grep -q '^Depends: .*xdg-user-dirs' <<<"$APPLAUNCH_STANZA"; then
    if grep -q '^Package: xdg-user-dirs$' "$STATUS_FILE"; then
        ok "dependency xdg-user-dirs installed"
    else
        fail "dependency xdg-user-dirs is not installed"
    fi
fi

# --- Installed files and service --------------------------------------------

echo "==> installed files"
check_exec "usr/share/APPLaunch/bin/M5CardputerZero-APPLaunch"
check_exec "usr/share/APPLaunch/bin/LaunchWizard"
check_file "usr/share/APPLaunch/preinstalled-desktop-apps.tsv"
for optional in \
    usr/share/APPLaunch/bin/M5CardputerZero-AppStore \
    usr/share/APPLaunch/bin/M5CardputerZero-Calculator \
    usr/share/APPLaunch/bin/ZClaw \
    usr/share/APPLaunch/bin/ui_lock.py; do
    if [ -x "$MNT/$optional" ]; then
        ok "/$optional"
    else
        warn "optional launcher component missing: /$optional"
    fi
done

check_file "usr/lib/systemd/user/APPLaunch.service"
check_contains "usr/lib/systemd/user/APPLaunch.service" \
    "ExecStart=/usr/share/APPLaunch/bin/M5CardputerZero-APPLaunch"
if [ -n "$(find "$MNT/etc/systemd/user" -type l -name 'APPLaunch.service' -print -quit 2>/dev/null)" ]; then
    fail "APPLaunch.service is enabled globally under /etc/systemd/user"
else
    ok "APPLaunch.service is not enabled globally"
fi
if [ -e "$MNT/etc/systemd/system/APPLaunch.service" ] ||
   [ -L "$MNT/etc/systemd/system/APPLaunch.service" ] ||
   [ -n "$(find "$MNT/etc/systemd/system" -type l -name 'APPLaunch.service' -print -quit 2>/dev/null)" ]; then
    fail "stale system-level APPLaunch.service unit/link present under /etc/systemd/system"
else
    ok "no system-level APPLaunch.service unit/link"
fi
for rel in \
    var/cache/APPLaunch/updates/installed.deb \
    etc/tmpfiles.d/applaunch-power.conf \
    etc/udev/rules.d/10-cardputerzeroq-backlight.rules; do
    check_file "$rel"
done
if [ -f "$MNT/usr/lib/tmpfiles.d/applaunch-power.conf" ]; then
    ok "/usr/lib/tmpfiles.d/applaunch-power.conf"
else
    warn "launcher package does not ship /usr/lib/tmpfiles.d/applaunch-power.conf (using /etc override)"
fi
if [ -L "$MNT/usr/share/APPLaunch/cache" ]; then
    ok "/usr/share/APPLaunch/cache is a symlink"
else
    fail "/usr/share/APPLaunch/cache is not a symlink"
fi
if [ ! -d "$MNT/var/cache/APPLaunch" ]; then
    fail "missing directory: /var/cache/APPLaunch"
else
    cache_owner="$(stat -c '%u:%g' "$MNT/var/cache/APPLaunch" 2>/dev/null || true)"
    [ "$cache_owner" = "1000:1000" ] && ok "/var/cache/APPLaunch owned by 1000:1000" ||
        fail "/var/cache/APPLaunch owner is ${cache_owner:-unknown}, expected 1000:1000"
fi

# --- Home partition: per-user enable link -----------------------------------

echo "==> home partition"
HOME_MOUNTPOINT="$(awk -F: -v u="$LAUNCHER_USER" '$1 == u { print $6; exit }' \
    "$MNT/etc/passwd" 2>/dev/null || true)"
[ -n "$HOME_MOUNTPOINT" ] || HOME_MOUNTPOINT="/home/$LAUNCHER_USER"
if [ -d "$MNT$HOME_MOUNTPOINT" ] && [ ! -L "$MNT$HOME_MOUNTPOINT" ]; then
    ok "rootfs mountpoint exists: $HOME_MOUNTPOINT"
else
    fail "rootfs mountpoint missing or not a directory: $HOME_MOUNTPOINT"
fi
FSTAB_HOME_SRC="$(awk -v m="$HOME_MOUNTPOINT" '
    { mp = $2; sub(/\/$/, "", mp) }
    mp == m { print $1; exit }
' "$MNT/etc/fstab" 2>/dev/null || true)"
if [ -n "$FSTAB_HOME_SRC" ]; then
    ok "/etc/fstab has entry for $HOME_MOUNTPOINT: $FSTAB_HOME_SRC"
else
    fail "/etc/fstab has no entry for $HOME_MOUNTPOINT"
fi
case "$FSTAB_HOME_SRC" in
    UUID=*)
        fstab_home_uuid="${FSTAB_HOME_SRC#UUID=}"
        home_fs_uuid="$(dumpe2fs -h "$HOME_IMAGE" 2>/dev/null |
            awk -F': *' '/^Filesystem UUID:/ { print $2; exit }' || true)"
        if [ -n "$home_fs_uuid" ] && [ "$fstab_home_uuid" = "$home_fs_uuid" ]; then
            ok "home image UUID matches /etc/fstab ($home_fs_uuid)"
        else
            fail "home image UUID ${home_fs_uuid:-unknown} does not match /etc/fstab ($FSTAB_HOME_SRC)"
        fi
        ;;
    "")
        ;;
    *)
        fail "unsupported /etc/fstab source for $HOME_MOUNTPOINT: $FSTAB_HOME_SRC (expected UUID=...)"
        ;;
esac
HOME_WANTS="$HOME_MNT/.config/systemd/user/default.target.wants/APPLaunch.service"
if [ -L "$HOME_WANTS" ] && [ "$(readlink "$HOME_WANTS")" = "/usr/lib/systemd/user/APPLaunch.service" ]; then
    ok "home: APPLaunch.service enabled for $LAUNCHER_USER"
else
    fail "home: missing per-user APPLaunch.service enable link ($HOME_WANTS)"
fi
if [ -L "$HOME_WANTS" ]; then
    link_owner="$(stat -c '%u:%g' "$HOME_WANTS" 2>/dev/null || true)"
    [ "$link_owner" = "1000:1000" ] && ok "home: enable link owned by 1000:1000" ||
        fail "home: enable link owner is ${link_owner:-unknown}, expected 1000:1000"
fi

# --- Startup / kiosk --------------------------------------------------------

echo "==> startup"
if [ "$LAUNCHER_KIOSK" = "yes" ]; then
    check_file "var/lib/systemd/linger/$LAUNCHER_USER"
    if [ -L "$MNT/etc/systemd/system/default.target" ] &&
       [ "$(readlink "$MNT/etc/systemd/system/default.target")" = "/usr/lib/systemd/system/multi-user.target" ]; then
        ok "default.target -> multi-user.target"
    else
        fail "default.target is not multi-user.target (kiosk mode)"
    fi
    display_manager_target=""
    if [ -L "$MNT/etc/systemd/system/display-manager.service" ]; then
        display_manager_target="$(readlink "$MNT/etc/systemd/system/display-manager.service")"
    fi
    case "$display_manager_target" in
        *lightdm.service) fail "display-manager.service still points at LightDM" ;;
        "") ok "no display-manager.service enable link" ;;
        *) warn "display-manager.service points at non-LightDM: $display_manager_target" ;;
    esac
    if [ -n "$(find "$MNT/etc/systemd/system" -maxdepth 2 -type l -name 'lightdm.service' -print -quit 2>/dev/null)" ]; then
        fail "LightDM is still enabled in /etc/systemd/system"
    else
        ok "LightDM is not enabled"
    fi
    check_contains "etc/systemd/system/user@1000.service.d/10-cardputerzeroq.conf" \
        "After=local-fs.target"
    if [ -e "$MNT/etc/systemd/system/cpq-audio-gpio.service" ]; then
        check_contains "etc/systemd/system/user@1000.service.d/10-cardputerzeroq.conf" \
            "After=cpq-audio-gpio.service"
    fi
else
    note "LAUNCHER_KIOSK=$LAUNCHER_KIOSK; skipping kiosk startup checks"
fi

# --- Udev, tmpfiles and ADB -------------------------------------------------

echo "==> permissions and ADB"
check_contains "etc/udev/rules.d/10-cardputerzeroq-backlight.rules" \
    'SUBSYSTEM=="backlight"'
check_contains "etc/udev/rules.d/10-cardputerzeroq-backlight.rules" \
    "chgrp video"
check_contains "etc/tmpfiles.d/applaunch-power.conf" "root gpiod"

if [ -e "$MNT/etc/systemd/system/cardputer-adb-hotplug.service" ] ||
   [ -L "$MNT/etc/systemd/system/cardputer-adb-hotplug.service" ] ||
   [ -L "$MNT/etc/systemd/system/multi-user.target.wants/cardputer-adb-hotplug.service" ] ||
   [ -e "$MNT/etc/systemd/system/multi-user.target.wants/cardputer-adb-hotplug.service" ]; then
    fail "CardputerZero ADB hotplug unit is installed/enabled (UNO Q uses Arduino adbd)"
else
    ok "CardputerZero ADB hotplug unit is not installed"
fi
bad_adbd_dropin="$(grep -RIl 'cardputer' "$MNT/etc/systemd/system/adbd.service.d" 2>/dev/null || true)"
if [ -z "$bad_adbd_dropin" ]; then
    ok "no CardputerZero adbd.service.d drop-in"
else
    fail "CardputerZero adbd.service.d drop-in present: $bad_adbd_dropin"
fi
if grep -q '^Package: adbd$' "$STATUS_FILE" 2>/dev/null; then
    note "adbd package remains installed (Arduino ADB path left untouched)"
fi

# --- Provenance and cached package ------------------------------------------

echo "==> provenance"
check_file "etc/buildinfo"
for key in LAUNCHER_PACKAGE LAUNCHER_VERSION LAUNCHER_SHA256 LAUNCHER_SOURCE \
    LAUNCHER_REPO LAUNCHER_COMMIT LAUNCHER_USER LAUNCHER_KIOSK \
    LAUNCHER_ADBD_BEFORE LAUNCHER_ADBD_AFTER \
    LAUNCHER_ADB_KEYS_BEFORE LAUNCHER_ADB_KEYS_AFTER; do
    val="$(buildinfo_val "$key")"
    if [ -n "$val" ]; then
        ok "/etc/buildinfo: $key=$val"
    else
        fail "/etc/buildinfo missing $key"
    fi
done
if [ "$(buildinfo_val LAUNCHER_VERSION)" = "$PKG_VERSION" ]; then
    ok "buildinfo LAUNCHER_VERSION matches installed package"
else
    fail "buildinfo LAUNCHER_VERSION does not match installed package ($PKG_VERSION)"
fi
if [ "$(buildinfo_val LAUNCHER_USER)" = "$LAUNCHER_USER" ]; then
    ok "buildinfo LAUNCHER_USER matches $LAUNCHER_USER"
else
    fail "buildinfo LAUNCHER_USER mismatch (expected $LAUNCHER_USER)"
fi
if [ "$(buildinfo_val LAUNCHER_KIOSK)" = "$LAUNCHER_KIOSK" ]; then
    ok "buildinfo LAUNCHER_KIOSK matches $LAUNCHER_KIOSK"
else
    fail "buildinfo LAUNCHER_KIOSK mismatch (expected $LAUNCHER_KIOSK)"
fi

# ADB preservation: the before/after states recorded by install-in-chroot.sh
# must match, and the current image must still reflect the after state.
adbd_before="$(buildinfo_val LAUNCHER_ADBD_BEFORE)"
adbd_after="$(buildinfo_val LAUNCHER_ADBD_AFTER)"
adb_keys_before="$(buildinfo_val LAUNCHER_ADB_KEYS_BEFORE)"
adb_keys_after="$(buildinfo_val LAUNCHER_ADB_KEYS_AFTER)"
if [ -n "$adbd_before" ] && [ "$adbd_before" = "$adbd_after" ]; then
    ok "adbd.service state unchanged before/after install: $adbd_after"
else
    fail "adbd.service state changed before/after install: ${adbd_before:-missing} -> ${adbd_after:-missing}"
fi
if [ -n "$adb_keys_before" ] && [ "$adb_keys_before" = "$adb_keys_after" ]; then
    ok "/adb_keys state unchanged before/after install: $adb_keys_after"
else
    fail "/adb_keys state changed before/after install: ${adb_keys_before:-missing} -> ${adb_keys_after:-missing}"
fi
if [ "$adbd_after" = "enabled" ]; then
    adbd_link="$(find "$MNT/etc/systemd/system" "$MNT/usr/lib/systemd/system" \
        -maxdepth 2 -type l -name 'adbd.service' -print -quit 2>/dev/null || true)"
    if [ -n "$adbd_link" ]; then
        ok "adbd.service is still enabled ($adbd_link)"
    else
        fail "adbd.service was enabled before install but is not enabled now"
    fi
fi
if [ -e "$MNT/adb_keys" ] || [ -L "$MNT/adb_keys" ]; then
    current_adb_keys="present"
else
    current_adb_keys="absent"
fi
if [ "$current_adb_keys" = "$adb_keys_after" ]; then
    ok "/adb_keys matches recorded after state: $current_adb_keys"
else
    fail "/adb_keys is ${current_adb_keys}, recorded after state ${adb_keys_after:-missing}"
fi

EXPECTED_SHA="$(buildinfo_val LAUNCHER_SHA256)"
if [ -n "$EXPECTED_SHA" ] && [ -f "$MNT/var/cache/APPLaunch/updates/installed.deb" ]; then
    actual_sha="$(sha256sum "$MNT/var/cache/APPLaunch/updates/installed.deb" | awk '{print $1}')"
    if [ "$actual_sha" = "$EXPECTED_SHA" ]; then
        ok "cached installed.deb matches LAUNCHER_SHA256"
    else
        fail "cached installed.deb sha256 $actual_sha != $EXPECTED_SHA"
    fi
fi
if [ "$(buildinfo_val LAUNCHER_SOURCE)" = "source" ]; then
    commit="$(buildinfo_val LAUNCHER_COMMIT)"
    if [ "$commit" = "${LAUNCHER_REF:-}" ]; then
        ok "LAUNCHER_COMMIT matches pinned LAUNCHER_REF"
    else
        fail "LAUNCHER_COMMIT $commit != pinned LAUNCHER_REF ${LAUNCHER_REF:-}"
    fi
fi

# --- Summary ----------------------------------------------------------------

echo
echo "==> summary"
printf 'checks: %d, passed: %d, failed: %d, warnings: %d\n' \
    "$CHECKS" "$((CHECKS - FAILURES))" "$FAILURES" "$WARNINGS"
if [ "$FAILURES" -eq 0 ]; then
    echo "PASS: APPLaunch launcher verified in $IMAGE"
    exit 0
else
    echo "FAIL: $FAILURES check(s) failed in $IMAGE" >&2
    exit 1
fi
