#!/usr/bin/env bash
#
# Verify the APPLaunch launcher installation in the built UNO Q image.
# Loop-mounts the rootfs and home images read-only, so this must run as root
# (in CI: `sudo ./tests/verify-launcher.sh`).
#
# Usage: ./tests/verify-launcher.sh [--allow-disabled] [--require-q-capabilities] [ROOTFS_IMAGE]
#
# If LAUNCHER_ENABLE != yes in config/build.conf, verification fails unless
# --allow-disabled (or VERIFY_ALLOW_DISABLED=1) is given explicitly: a skipped
# product stage must not look like a passing verification.
#
# --require-q-capabilities (or VERIFY_REQUIRE_Q_CAPABILITIES=1) additionally
# requires the installed package to carry the concrete CardputerQ updater
# guards (updater service ConditionPathExists=!/etc/applaunch/platform and the
# updater script's platform-marker fail-closed branch). It is off by default
# because the current LAUNCHER_REF pin predates those package changes.
#
# Checks:
#   - the applaunch package is installed at the pinned LAUNCHER_VERSION and
#     architecture arm64, and is held (Status: hold ok installed) for the Q
#     first-release APT lock; xdg-user-dirs is installed
#   - /usr/share/APPLaunch/bin/M5CardputerZero-APPLaunch and LaunchWizard are
#     executable; the APPLaunch user unit exists; no global or system-level
#     APPLaunch.service enable link exists
#   - the upstream 1001:1001 ownership of /, /etc and /usr was normalized:
#     all three are real directories owned by root:root and are not
#     group/other writable (fixes systemd-tmpfiles/urm.service unsafe path
#     transitions)
#   - the per-user enable link lives on the separate home partition
#     (/home/<LAUNCHER_USER>/.config/systemd/user/default.target.wants) and is
#     owned by UID 1000; the home mount root and parent chain are
#     owned/traversable and any parent symlinks stay inside the home
#     (user-service-link.sh verify)
#   - the rootfs keeps /home/<user> as a directory and its /etc/fstab entry
#     matches the home image UUID
#   - the image-owned platform marker /etc/applaunch/platform is root:root
#     0644 in a root:root 0755 directory containing exactly cardputerq or
#     cardputerq\n (NUL/CRLF rejected)
#   - CardputerZero apps from LAUNCHER_APPS_MANIFEST are installed at their
#     buildinfo-recorded resolved versions (arm64, install ok installed) with executable binaries,
#     desktop entries whose Exec references the binary, matching
#     LAUNCHER_APPS/MANIFEST_SHA256 buildinfo, the raspi-utils compat provider,
#     and the packaged %gpio sudoers files
#   - Q permission model: cpq-network/cpq-rfkill groups contain only the
#     launcher user; arduino is in audio/video/input/gpiod plus gpio and
#     factory-test; the dedicated
#     polkit rule (four NetworkManager actions) and rfkill udev rule exist
#     with the expected content, and /etc, /run and vendor udev rules are
#     checked for later GROUP/MODE overrides; cpq-audio-gpio.service has the
#     TimeoutStartSec=30s drop-in and its multi-user.target wants link
#   - kiosk mode (LAUNCHER_KIOSK=yes): linger exists (root:root 0644),
#     default.target is multi-user.target (absolute or equivalent relative
#     target), user@1000 orders after local-fs, cpq-audio-gpio and the
#     CardputerQ graphical console (After + Wants), and the LightDM state
#     machine's final
#     state matches buildinfo/config: exact top-level
#     /etc/systemd/system/lightdm.service -> /dev/null mask when masked,
#     no other lightdm.service link, no display-manager alias, no runtime
#     LightDM path, no unknown/custom SysV path, no other display manager;
#     Debian's package-managed SysV layout and LightDM autologin configs are
#     recorded/neutralized, while TTY/serial autologin is rejected;
#     LAUNCHER_KIOSK=no requires LIGHTDM_STATE=unchanged
#   - kiosk mode first boot: LaunchWizard.service is a regular root:root 0644
#     unit under /usr/lib/systemd/system with the Q ordering (After local-fs,
#     systemd-user-sessions, cpq-audio-gpio, user@1000 and
#     cardputerq-console-gui; Wants both services; old-APPLaunch chvt 9 +
#     KDSETMODE(KD_GRAPHICS) ExecStartPre; fb0/TCA8418 environment);
#     ExecStart=/usr/share/APPLaunch/bin/LaunchWizard; WantedBy=multi-user.target;
#     no Plymouth/LightDM references), is not masked/overridden, and is enabled
#     in multi-user.target.wants; cardputerq-console-gui.service is installed
#     root:root 0644, enabled in multi-user.target.wants, ordered before
#     user@1000/LaunchWizard and runs chvt 9 + KDSETMODE(KD_GRAPHICS) on tty9;
#     the Q APPLaunch user unit carries the fb0/TCA8418 device environment via
#     /usr/lib/systemd/user/APPLaunch.service.d/10-cardputerq-device.conf;
#     /var/lib/LaunchWizard is root:root 0700 with
#     root:root 0600 run-oobe and run-keyboard-guide markers and no stale
#     rootfs-expansion-attempted/account-migration.state; Keyboard-Guide is
#     installed at KEYBOARD_GUIDE_VERSION with an executable binary at
#     /usr/share/APPLaunch/bin/M5CardputerZero-Keyboard-Guide,
#     /usr/share/Keyboard-Guide/audio and keyboard-guide.desktop whose Exec
#     carries KEYBOARD_GUIDE_KEYBOARD_DEVICE=<KEYBOARD_GUIDE_DEVICE> for Q
#   - kiosk mode factory account: arduino (UID 1000) has a real crypt password
#     matching LAUNCHER_DEFAULT_PASSWORD (arduino), passwd -S reports P,
#     chage -l does not require a password change, and /etc/shadow aging is not
#     forced/expired (last-change > 0, never inactive/expired); kiosk=no skips
#     the LaunchWizard/Keyboard-Guide/account checks and records
#     LAUNCHER_FIRSTBOOT=none / LAUNCHER_KEYBOARD_GUIDE_VERSION=none
#   - Raspberry Pi OOBE artifacts (piwiz autostart, 99-cardputerzero/
#     50-launchwizard LightDM configs, userconfig, userconf-pi) are absent on
#     UNO Q
#   - update lock: applaunch is held and applaunch-updater.service (the unit
#     that touches applaunch) is masked to /dev/null when shipped; stage 27
#     masks no normal system update units (vendor masks are reported as warnings)
#   - optional --require-q-capabilities: the package's updater service/script
#     carry the Q platform-marker fail-closed guards
#   - CardputerZero's ADB hotplug unit/links and adbd drop-in are absent;
#     Arduino's adbd enable state is consistent and /adb_keys (type, owner,
#     mode, target/content) matches the recorded before/after state
#   - /etc/buildinfo has no duplicate keys and carries the expected
#     LAUNCHER_* provenance (including platform, LightDM state/premasked, the
#     ADB before/after states, LAUNCHER_FIRSTBOOT and
#     LAUNCHER_KEYBOARD_GUIDE_VERSION); cached installed.deb is root:root 0600
#     in a root:root 0700 updates/ directory and matches LAUNCHER_SHA256
#   - /tmp is root:root 1777 with no stage 27 temporary files left behind
#
set -euo pipefail

cd "$(dirname "$0")/.."
# shellcheck source=../config/build.conf
source config/build.conf
# shellcheck source=../lib/buildinfo.sh
source lib/buildinfo.sh
# shellcheck source=../lib/rootpath.sh
source lib/rootpath.sh

ALLOW_DISABLED=0
case "${VERIFY_ALLOW_DISABLED:-0}" in
    1 | yes | true) ALLOW_DISABLED=1 ;;
esac
REQUIRE_Q_CAPABILITIES=0
case "${VERIFY_REQUIRE_Q_CAPABILITIES:-0}" in
    1 | yes | true) REQUIRE_Q_CAPABILITIES=1 ;;
esac
ARGS=()
for arg in "$@"; do
    case "$arg" in
        --allow-disabled) ALLOW_DISABLED=1 ;;
        --require-q-capabilities) REQUIRE_Q_CAPABILITIES=1 ;;
        -h | --help)
            echo "usage: $0 [--allow-disabled] [--require-q-capabilities] [ROOTFS_IMAGE]"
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
HOME_PARTITION="${HOME_PARTITION:-disk-sdcard.img3}"
LAUNCHER_USER="${LAUNCHER_USER:-arduino}"
LAUNCHER_DEFAULT_PASSWORD="${LAUNCHER_DEFAULT_PASSWORD:-}"
LAUNCHER_KIOSK="${LAUNCHER_KIOSK:-yes}"
LAUNCHER_MASK_LIGHTDM="${LAUNCHER_MASK_LIGHTDM:-yes}"
KEYBOARD_GUIDE_ENABLE="${KEYBOARD_GUIDE_ENABLE:-}"
KEYBOARD_GUIDE_VERSION="${KEYBOARD_GUIDE_VERSION:-}"
LAUNCHER_APPS_MANIFEST="${LAUNCHER_APPS_MANIFEST:-stages/27-launcher/apps.tsv}"
case "$LAUNCHER_APPS_MANIFEST" in
    /*) APPS_MANIFEST="$LAUNCHER_APPS_MANIFEST" ;;
    *) APPS_MANIFEST="$(pwd)/$LAUNCHER_APPS_MANIFEST" ;;
esac

HELPERS_DIR="$(pwd)/stages/27-launcher"
LIGHTDM_HELPER="$HELPERS_DIR/lightdm-state.sh"
LINK_HELPER="$HELPERS_DIR/user-service-link.sh"
PLATFORM_HELPER="$HELPERS_DIR/platform-marker.sh"
STAGING_HELPER="$HELPERS_DIR/staging.sh"

if [ "${LAUNCHER_ENABLE:-yes}" != "yes" ]; then
    if [ "$ALLOW_DISABLED" -eq 1 ]; then
        echo "LAUNCHER_ENABLE=${LAUNCHER_ENABLE:-} in config/build.conf; launcher verification explicitly skipped (--allow-disabled / VERIFY_ALLOW_DISABLED=1)"
        exit 0
    fi
    echo "ERROR: LAUNCHER_ENABLE=${LAUNCHER_ENABLE:-} in config/build.conf; refusing to report a skipped launcher stage as verified." >&2
    echo "Pass --allow-disabled or VERIFY_ALLOW_DISABLED=1 to skip explicitly." >&2
    exit 1
fi

case "$LAUNCHER_KIOSK" in
    yes | no) ;;
    *)
        echo "LAUNCHER_KIOSK must be yes or no, got: $LAUNCHER_KIOSK" >&2
        exit 1
        ;;
esac
case "$LAUNCHER_MASK_LIGHTDM" in
    yes | no) ;;
    *)
        echo "LAUNCHER_MASK_LIGHTDM must be yes or no, got: $LAUNCHER_MASK_LIGHTDM" >&2
        exit 1
        ;;
esac
if [ "$LAUNCHER_KIOSK" = yes ]; then
    if [ "$LAUNCHER_USER" != "arduino" ]; then
        echo "ERROR: CardputerQ LaunchWizard first-boot verification requires LAUNCHER_USER=arduino, got: ${LAUNCHER_USER:-empty}" >&2
        exit 1
    fi
    if [ "$LAUNCHER_DEFAULT_PASSWORD" != "arduino" ]; then
        echo "ERROR: CardputerQ LaunchWizard first-boot verification requires LAUNCHER_DEFAULT_PASSWORD=arduino (LaunchWizard only treats arduino/arduino as factory state), got: ${LAUNCHER_DEFAULT_PASSWORD:-empty}" >&2
        exit 1
    fi
    if [ "$KEYBOARD_GUIDE_ENABLE" != "yes" ]; then
        echo "ERROR: CardputerQ LaunchWizard first-boot verification requires KEYBOARD_GUIDE_ENABLE=yes, got: ${KEYBOARD_GUIDE_ENABLE:-empty}" >&2
        exit 1
    fi
    if [ -z "$KEYBOARD_GUIDE_VERSION" ]; then
        echo "ERROR: KEYBOARD_GUIDE_VERSION is not set" >&2
        exit 1
    fi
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

check_absent_rel() {
    local rel="$1" reason="${2:-}"
    if [ -e "$MNT/$rel" ] || [ -L "$MNT/$rel" ]; then
        fail "unexpected file: /$rel${reason:+ ($reason)}"
    else
        ok "absent: /$rel"
    fi
}

# check_managed_file REL MODE: regular non-symlink root:root file with exact
# octal mode (e.g. 644).
check_managed_file() {
    local rel="$1" mode="$2" path="$MNT/$1" owner actual_mode
    if [ -L "$path" ]; then
        fail "managed file is a symlink: /$rel"
        return
    fi
    if [ ! -f "$path" ]; then
        fail "missing managed file: /$rel"
        return
    fi
    owner="$(stat -c '%u:%g' "$path" 2>/dev/null || true)"
    actual_mode="$(stat -c '%a' "$path" 2>/dev/null || true)"
    if [ "$owner" = "0:0" ] && [ "$actual_mode" = "$mode" ]; then
        ok "/$rel (root:root 0$mode)"
    else
        fail "/$rel owner/mode is ${owner:-unknown}/${actual_mode:-unknown}, expected 0:0/0$mode"
    fi
}

# check_top_level_dir REL: a real root:root top-level directory that is not
# group/other writable. Stage 27 normalizes the upstream 1001:1001 ownership of
# /, /etc and /usr so systemd-tmpfiles/urm.service do not abort with
# "Detected unsafe path transition".
check_top_level_dir() {
    local rel="$1" path="$MNT/$1" owner mode
    if [ "$rel" = "/" ]; then
        path="$MNT/"
    fi
    if [ -L "$path" ] || [ ! -d "$path" ]; then
        fail "top-level path is missing or not a real directory: $rel"
        return
    fi
    owner="$(stat -c '%u:%g' "$path" 2>/dev/null || true)"
    mode="$(stat -c '%a' "$path" 2>/dev/null || true)"
    if [ "$owner" = "0:0" ]; then
        ok "$rel owned by root:root"
    else
        fail "$rel owner is ${owner:-unknown}, expected 0:0 (top-level ownership normalization)"
    fi
    if [[ "$mode" =~ ^[0-7]+$ ]] && (( (8#$mode & 0022) == 0 )); then
        ok "$rel mode $mode is not group/other writable"
    else
        fail "$rel mode ${mode:-unknown} is group/other writable"
    fi
}

# run_helper_verify HELPER ARGS...: run a stage 27 read-only verifier and
# fold its TSV output (`ok|fail|warn<TAB>message`) into the check counters.
run_helper_verify() {
    local helper="$1"
    shift
    local output rc level msg
    set +e
    output="$("$helper" verify "$@" 2>&1)"
    rc=$?
    set -e
    while IFS=$'\t' read -r level msg; do
        [ -n "$level" ] || continue
        case "$level" in
            ok) ok "$msg" ;;
            fail) fail "$msg" ;;
            warn) warn "$msg" ;;
            *) note "$level${msg:+: $msg}" ;;
        esac
    done <<<"$output"
    if [ "$rc" -ne 0 ] && ! grep -q $'^fail\t' <<<"$output"; then
        fail "$(basename "$helper") verify failed (rc=$rc)"
    fi
}

buildinfo_val() {
    buildinfo_value "$MNT/etc/buildinfo" "$1"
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

# --- Top-level ownership ----------------------------------------------------

echo "==> top-level ownership"
for top in / /etc /usr; do
    check_top_level_dir "$top"
done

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
if [ "$PKG_STATUS" = "hold ok installed" ]; then
    ok "applaunch Status: hold ok installed (APT upgrade held)"
else
    fail "applaunch Status is '${PKG_STATUS:-missing}', expected 'hold ok installed' (apt-mark hold applaunch)"
fi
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
    etc/tmpfiles.d/applaunch-power.conf \
    etc/udev/rules.d/10-cardputerzeroq-backlight.rules; do
    check_file "$rel"
done
UPDATES_DIR="$MNT/var/cache/APPLaunch/updates"
if [ -d "$UPDATES_DIR" ] && [ ! -L "$UPDATES_DIR" ]; then
    meta="$(stat -c '%u:%g %a' "$UPDATES_DIR" 2>/dev/null || true)"
    if [ "$meta" = "0:0 700" ]; then
        ok "/var/cache/APPLaunch/updates is root:root 0700"
    else
        fail "/var/cache/APPLaunch/updates is ${meta:-unknown}, expected 0:0 700"
    fi
else
    fail "missing directory: /var/cache/APPLaunch/updates"
fi
INSTALLED_DEB="$UPDATES_DIR/installed.deb"
if [ -f "$INSTALLED_DEB" ] && [ ! -L "$INSTALLED_DEB" ]; then
    meta="$(stat -c '%u:%g %a' "$INSTALLED_DEB" 2>/dev/null || true)"
    if [ "$meta" = "0:0 600" ]; then
        ok "cached installed.deb is root:root 0600"
    else
        fail "cached installed.deb is ${meta:-unknown}, expected root:root 0600"
    fi
else
    fail "missing regular file: /var/cache/APPLaunch/updates/installed.deb"
fi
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

# --- Platform marker and Q permission model --------------------------------

echo "==> platform marker"
run_helper_verify "$PLATFORM_HELPER" --root "$MNT"

echo "==> Q groups and authorization"
group_record() {
    awk -F: -v g="$1" '$1 == g { print; exit }' "$MNT/etc/group" 2>/dev/null || true
}
user_primary_gid() {
    awk -F: -v u="$1" '$1 == u { print $4; exit }' "$MNT/etc/passwd" 2>/dev/null || true
}
user_in_group_files() {
    local user="$1" group="$2" rec _ _ gid members primary
    rec="$(group_record "$group")"
    [ -n "$rec" ] || return 1
    IFS=: read -r _ _ gid members <<<"$rec"
    primary="$(user_primary_gid "$user")"
    [ -n "$gid" ] && [ "$primary" = "$gid" ] && return 0
    case ",$members," in
        *",$user,"*) return 0 ;;
    esac
    return 1
}
check_user_group() {
    local group="$1" rec _ _ gid members
    rec="$(group_record "$group")"
    if [ -z "$rec" ]; then
        fail "required group missing: $group"
        return
    fi
    IFS=: read -r _ _ gid members <<<"$rec"
    if user_in_group_files "$LAUNCHER_USER" "$group"; then
        ok "$LAUNCHER_USER is in group $group"
    else
        fail "$LAUNCHER_USER is not in required group: $group"
    fi
}
check_dedicated_group() {
    local group="$1" rec _ _ gid members m unexpected=""
    local -a mlist=()
    rec="$(group_record "$group")"
    if [ -z "$rec" ]; then
        fail "dedicated group missing: $group"
        return
    fi
    IFS=: read -r _ _ gid members <<<"$rec"
    case "$gid" in
        '' | *[!0-9]* | 0) fail "group $group has invalid GID: ${gid:-empty}" ;;
        *)
            if [ "$gid" -ge 1000 ]; then
                warn "group $group GID $gid is not in the system range"
            else
                ok "group $group exists (GID $gid)"
            fi
            ;;
    esac
    IFS=, read -r -a mlist <<<"$members" || true
    for m in "${mlist[@]}"; do
        [ -n "$m" ] || continue
        [ "$m" = "$LAUNCHER_USER" ] || unexpected="$unexpected $m"
    done
    if [ -z "$unexpected" ]; then
        ok "group $group contains only $LAUNCHER_USER"
    else
        fail "group $group has unexpected member(s):$unexpected"
    fi
    if user_in_group_files "$LAUNCHER_USER" "$group"; then
        ok "$LAUNCHER_USER is in dedicated group $group"
    else
        fail "$LAUNCHER_USER is not in dedicated group: $group"
    fi
}

for group in audio video input gpiod; do
    check_user_group "$group"
done
for group in gpio factory-test cpq-network cpq-rfkill; do
    check_dedicated_group "$group"
done

check_managed_file "etc/polkit-1/rules.d/49-cpq-network.rules" "644"
for needle in \
    'subject.isInGroup("cpq-network")' \
    'org.freedesktop.NetworkManager.network-control' \
    'org.freedesktop.NetworkManager.settings.modify.system' \
    'org.freedesktop.NetworkManager.wifi.scan' \
    'org.freedesktop.NetworkManager.enable-disable-wifi'; do
    check_contains "etc/polkit-1/rules.d/49-cpq-network.rules" "$needle"
done
check_managed_file "etc/udev/rules.d/99-cardputerq-rfkill.rules" "644"
check_contains "etc/udev/rules.d/99-cardputerq-rfkill.rules" 'SUBSYSTEM=="misc"'
check_contains "etc/udev/rules.d/99-cardputerq-rfkill.rules" 'KERNEL=="rfkill"'
check_contains "etc/udev/rules.d/99-cardputerq-rfkill.rules" 'GROUP="cpq-rfkill"'
check_contains "etc/udev/rules.d/99-cardputerq-rfkill.rules" 'MODE="0660"'
# Check effective udev rule ordering across /etc, /run and vendor dirs. udev
# sorts rules by filename across these directories (same basename: /etc wins
# over /run, which wins over /usr/lib). A rule after ours that sets GROUP/MODE
# for rfkill would override cpq-rfkill 0660, so it is a verification failure;
# earlier rules are overridden by ours and are only reported.
OUR_RULE_NAME="99-cardputerq-rfkill.rules"
udev_rule_matches() {
    awk '
        /^[[:space:]]*#/ { next }
        /(KERNEL=="rfkill"|SUBSYSTEM=="rfkill")/ &&
            /(GROUP|MODE)[[:space:]]*(:|\+)?[[:space:]]*=/ { found = 1 }
        /SUBSYSTEM=="misc"/ && !/KERNEL==/ &&
            /(GROUP|MODE)[[:space:]]*(:|\+)?[[:space:]]*=/ { found = 1 }
        END { exit found ? 0 : 1 }
    ' "$1" 2>/dev/null
}
lex_after() {
    local sorted
    [ "$1" != "$2" ] || return 1
    sorted="$(printf '%s\n%s\n' "$1" "$2" | LC_ALL=C sort)"
    [ "$sorted" = "$1"$'\n'"$2" ]
}
udev_dirs=("$MNT/etc/udev/rules.d" "$MNT/run/udev/rules.d" "$MNT/usr/lib/udev/rules.d")
if [ -d "$MNT/lib/udev/rules.d" ] && [ ! -L "$MNT/lib" ]; then
    udev_dirs+=("$MNT/lib/udev/rules.d")
fi
udev_earlier=0
udev_later=0
for dir in "${udev_dirs[@]}"; do
    [ -d "$dir" ] || continue
    while IFS= read -r rule; do
        [ -f "$rule" ] || continue
        base="${rule##*/}"
        guest_rule="${rule#"$MNT"}"
        if [ "$rule" = "$MNT/etc/udev/rules.d/$OUR_RULE_NAME" ]; then
            continue
        fi
        udev_rule_matches "$rule" || continue
        if [ "$base" = "$OUR_RULE_NAME" ]; then
            warn "duplicate udev rule basename (shadowed by /etc rule): $guest_rule"
        elif lex_after "$OUR_RULE_NAME" "$base"; then
            fail "later udev rule may override /dev/rfkill permissions: $guest_rule (after $OUR_RULE_NAME)"
            udev_later=$((udev_later + 1))
        else
            udev_earlier=$((udev_earlier + 1))
        fi
    done < <(find "$dir" -maxdepth 1 -type f -name '*.rules' -print 2>/dev/null | sort)
done
if [ "$udev_later" -eq 0 ]; then
    ok "no later udev rule overrides $OUR_RULE_NAME (/dev/rfkill)"
fi
if [ "$udev_earlier" -gt 0 ]; then
    note "$udev_earlier earlier rfkill udev rule(s) are overridden by $OUR_RULE_NAME"
fi

echo "==> audio GPIO timeout and launcher user manager ordering"
AUDIO_UNIT="$MNT/etc/systemd/system/cpq-audio-gpio.service"
if [ -f "$AUDIO_UNIT" ] && [ ! -L "$AUDIO_UNIT" ]; then
    ok "/etc/systemd/system/cpq-audio-gpio.service"
    check_managed_file "etc/systemd/system/cpq-audio-gpio.service.d/40-cpq-timeout.conf" "644"
    check_contains "etc/systemd/system/cpq-audio-gpio.service.d/40-cpq-timeout.conf" "[Service]"
    check_contains "etc/systemd/system/cpq-audio-gpio.service.d/40-cpq-timeout.conf" "TimeoutStartSec=30s"
    AUDIO_WANTS="etc/systemd/system/multi-user.target.wants/cpq-audio-gpio.service"
    if [ -L "$MNT/$AUDIO_WANTS" ] &&
        [ "$(readlink "$MNT/$AUDIO_WANTS")" = "../cpq-audio-gpio.service" ]; then
        ok "/$AUDIO_WANTS -> ../cpq-audio-gpio.service"
    else
        fail "missing or wrong /$AUDIO_WANTS (expected ../cpq-audio-gpio.service)"
    fi
    check_exec "usr/local/bin/cpq-audio-gpio.sh"
else
    if [ "$LAUNCHER_KIOSK" = yes ]; then
        fail "cpq-audio-gpio.service is missing (required for the Q kiosk image)"
    else
        warn "cpq-audio-gpio.service is not installed; skipping audio timeout checks"
    fi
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
# Verify the link through the home mount: target, owner, parent chain and
# traversal. --home / maps the mounted home partition root to the user's home.
run_helper_verify "$LINK_HELPER" --root "$HOME_MNT" --uid 1000 --gid 1000 --home /

# --- Startup / kiosk --------------------------------------------------------

echo "==> startup and LightDM"
if [ "$LAUNCHER_KIOSK" = "yes" ]; then
    check_file "var/lib/systemd/linger/$LAUNCHER_USER"
    if [ -f "$MNT/var/lib/systemd/linger/$LAUNCHER_USER" ]; then
        linger_meta="$(stat -c '%u:%g %a' "$MNT/var/lib/systemd/linger/$LAUNCHER_USER" 2>/dev/null || true)"
        [ "$linger_meta" = "0:0 644" ] && ok "linger file is root:root 0644" ||
            fail "linger file is ${linger_meta:-unknown}, expected 0:0 0644"
    fi
    default_target=""
    default_target_resolved=""
    if [ -L "$MNT/etc/systemd/system/default.target" ]; then
        default_target="$(readlink "$MNT/etc/systemd/system/default.target")"
        default_target_resolved="$(root_lexical_target /etc/systemd/system/default.target "$default_target" 2>/dev/null || true)"
    fi
    case "$default_target" in
        multi-user.target)
            ok "default.target -> $default_target"
            ;;
        *)
            case "$default_target_resolved" in
                /usr/lib/systemd/system/multi-user.target | /lib/systemd/system/multi-user.target)
                    ok "default.target -> $default_target (resolves to $default_target_resolved)"
                    ;;
                *)
                    fail "default.target is not multi-user.target (kiosk mode): ${default_target:-missing}"
                    ;;
            esac
            ;;
    esac
    check_contains "etc/systemd/system/user@1000.service.d/10-cardputerzeroq.conf" \
        "After=local-fs.target"
    check_contains "etc/systemd/system/user@1000.service.d/10-cardputerzeroq.conf" \
        "After=cpq-audio-gpio.service"
    check_contains "etc/systemd/system/user@1000.service.d/10-cardputerzeroq.conf" \
        "Wants=cpq-audio-gpio.service"
    check_contains "etc/systemd/system/user@1000.service.d/10-cardputerzeroq.conf" \
        "After=cardputerq-console-gui.service"
    check_contains "etc/systemd/system/user@1000.service.d/10-cardputerzeroq.conf" \
        "Wants=cardputerq-console-gui.service"
else
    note "LAUNCHER_KIOSK=$LAUNCHER_KIOSK; skipping kiosk startup checks"
fi

# The LightDM helper validates the exact top-level mask, enable links,
# aliases, runtime/SysV paths, autologin configs and other display managers;
# kiosk=no requires state=unchanged.
LIGHTDM_STATE_VAL="$(buildinfo_val LAUNCHER_LIGHTDM_STATE)"
LIGHTDM_PREMASKED_VAL="$(buildinfo_val LAUNCHER_LIGHTDM_PREMASKED)"
run_helper_verify "$LIGHTDM_HELPER" \
    --root "$MNT" --kiosk "$LAUNCHER_KIOSK" --mask "$LAUNCHER_MASK_LIGHTDM" \
    --state "$LIGHTDM_STATE_VAL" --premasked "$LIGHTDM_PREMASKED_VAL"

# --- LaunchWizard first-boot flow (CardputerQ) ------------------------------

echo "==> LaunchWizard first-boot flow"
LW_WANTS_REL="etc/systemd/system/multi-user.target.wants/LaunchWizard.service"
if [ "$LAUNCHER_KIOSK" = yes ]; then
    LW_UNIT_REL="usr/lib/systemd/system/LaunchWizard.service"
    check_managed_file "$LW_UNIT_REL" "644"
    if [ -f "$MNT/$LW_UNIT_REL" ] && [ ! -L "$MNT/$LW_UNIT_REL" ]; then
        for needle in \
            "[Unit]" \
            "Description=LaunchWizard First Boot Setup" \
            "After=local-fs.target systemd-user-sessions.service cpq-audio-gpio.service user@1000.service cardputerq-console-gui.service" \
            "Wants=cpq-audio-gpio.service cardputerq-console-gui.service" \
            "[Service]" \
            "Type=simple" \
            "ExecStartPre=+/usr/bin/chvt 9" \
            "ExecStartPre=+/usr/bin/python3 -c 'import fcntl,os; fcntl.ioctl(os.open(\"/dev/tty9\", os.O_RDWR), 0x4B3A, 1)'" \
            "Environment=LV_LINUX_FBDEV_DEVICE=/dev/fb0" \
            "Environment=LV_LINUX_KEYBOARD_DEVICE=$KEYBOARD_GUIDE_DEVICE" \
            "ExecStart=/usr/share/APPLaunch/bin/LaunchWizard" \
            "WorkingDirectory=/usr/share/APPLaunch" \
            "Restart=on-failure" \
            "RestartSec=1" \
            "StartLimitInterval=0" \
            "WantedBy=multi-user.target"; do
            check_contains "$LW_UNIT_REL" "$needle"
        done
        if grep -Eq 'chvt [0-9]+|0x4B3A|LV_LINUX_FBDEV_DEVICE|LV_LINUX_KEYBOARD_DEVICE' "$MNT/$LW_UNIT_REL"; then
            ok "LaunchWizard.service carries the old-Q chvt/KDSETMODE startup and device environment"
        fi
        if grep -Eiq 'plymouth|lightdm|display-manager' "$MNT/$LW_UNIT_REL"; then
            fail "LaunchWizard.service references Plymouth/LightDM (not present on UNO Q)"
        else
            ok "LaunchWizard.service has no Plymouth/LightDM/display-manager reference"
        fi
    fi
    if [ -e "$MNT/etc/systemd/system/LaunchWizard.service" ] ||
        [ -L "$MNT/etc/systemd/system/LaunchWizard.service" ]; then
        fail "unexpected /etc/systemd/system/LaunchWizard.service override or mask"
    else
        ok "LaunchWizard.service is not masked or overridden in /etc/systemd/system"
    fi
    lw_unexpected="$(find "$MNT/etc/systemd/system" "$MNT/run/systemd/system" \
        "$MNT/usr/local/lib/systemd/system" -mindepth 1 -maxdepth 2 \
        -name 'LaunchWizard.service' -print 2>/dev/null |
        while IFS= read -r p; do
            case "$p" in
                "$MNT/etc/systemd/system/LaunchWizard.service") ;;
                "$MNT/etc/systemd/system/multi-user.target.wants/LaunchWizard.service") ;;
                *) printf '%s\n' "${p#"$MNT"}" ;;
            esac
        done || true)"
    if [ -z "$lw_unexpected" ]; then
        ok "no unexpected LaunchWizard.service overrides or links"
    else
        fail "unexpected LaunchWizard.service override/link: $lw_unexpected"
    fi
    if [ ! -L "$MNT/lib" ] &&
        { [ -e "$MNT/lib/systemd/system/LaunchWizard.service" ] ||
            [ -L "$MNT/lib/systemd/system/LaunchWizard.service" ]; }; then
        fail "duplicate LaunchWizard.service under /lib/systemd/system"
    else
        ok "no duplicate LaunchWizard.service under /lib/systemd/system"
    fi
    if [ -L "$MNT/$LW_WANTS_REL" ]; then
        lw_target="$(readlink "$MNT/$LW_WANTS_REL")"
        lw_resolved="$(root_lexical_target \
            /etc/systemd/system/multi-user.target.wants/LaunchWizard.service \
            "$lw_target" 2>/dev/null || true)"
        if [ "$lw_target" = "/usr/lib/systemd/system/LaunchWizard.service" ] ||
            [ "$lw_resolved" = "/usr/lib/systemd/system/LaunchWizard.service" ]; then
            ok "/$LW_WANTS_REL -> $lw_target"
        else
            fail "/$LW_WANTS_REL points to $lw_target, expected /usr/lib/systemd/system/LaunchWizard.service"
        fi
    else
        fail "missing LaunchWizard.service enable symlink: /$LW_WANTS_REL"
    fi

    if [ -d "$MNT/var/lib/LaunchWizard" ] && [ ! -L "$MNT/var/lib/LaunchWizard" ]; then
        lw_dir_meta="$(stat -c '%u:%g %a' "$MNT/var/lib/LaunchWizard" 2>/dev/null || true)"
        if [ "$lw_dir_meta" = "0:0 700" ]; then
            ok "/var/lib/LaunchWizard is root:root 0700"
        else
            fail "/var/lib/LaunchWizard is ${lw_dir_meta:-unknown}, expected 0:0 700"
        fi
    else
        fail "missing directory: /var/lib/LaunchWizard"
    fi
    for marker in run-oobe run-keyboard-guide; do
        rel="var/lib/LaunchWizard/$marker"
        path="$MNT/$rel"
        if [ -L "$path" ]; then
            fail "LaunchWizard marker is a symlink: /$rel"
        elif [ -f "$path" ]; then
            meta="$(stat -c '%u:%g %a' "$path" 2>/dev/null || true)"
            if [ "$meta" = "0:0 600" ]; then
                ok "/$rel is root:root 0600"
            else
                fail "/$rel is ${meta:-unknown}, expected 0:0 600"
            fi
        else
            fail "missing regular LaunchWizard marker: /$rel"
        fi
    done
    check_absent_rel "var/lib/LaunchWizard/rootfs-expansion-attempted" \
        "stale rootfs expansion journal"
    check_absent_rel "var/lib/LaunchWizard/account-migration.state" \
        "stale account migration journal"

    echo "==> Keyboard-Guide"
    KG_STANZA=""
    if [ -f "$STATUS_FILE" ]; then
        KG_STANZA="$(awk 'BEGIN { RS = "" } index($0, "Package: m5cardputerzero-keyboard-guide\n") == 1 { print; exit }' "$STATUS_FILE")"
    fi
    if [ -n "$KG_STANZA" ]; then
        ok "dpkg: package m5cardputerzero-keyboard-guide present"
    else
        fail "dpkg: package m5cardputerzero-keyboard-guide not installed"
    fi
    KG_VERSION_INSTALLED="$(printf '%s\n' "$KG_STANZA" | awk '$1 == "Version:" { print $2; exit }')"
    KG_PKG_STATUS="$(printf '%s\n' "$KG_STANZA" | awk '/^Status: / { sub(/^Status: /, ""); print; exit }')"
    if [ "$KG_VERSION_INSTALLED" = "$KEYBOARD_GUIDE_VERSION" ]; then
        ok "Keyboard-Guide version matches KEYBOARD_GUIDE_VERSION ($KEYBOARD_GUIDE_VERSION)"
    else
        fail "Keyboard-Guide version ${KG_VERSION_INSTALLED:-missing} != KEYBOARD_GUIDE_VERSION $KEYBOARD_GUIDE_VERSION"
    fi
    if [ "$KG_PKG_STATUS" = "install ok installed" ]; then
        ok "Keyboard-Guide package Status: install ok installed"
    else
        fail "Keyboard-Guide package Status is '${KG_PKG_STATUS:-missing}', expected 'install ok installed'"
    fi
    check_exec "usr/share/APPLaunch/bin/M5CardputerZero-Keyboard-Guide"
    if [ -d "$MNT/usr/share/Keyboard-Guide/audio" ] && [ ! -L "$MNT/usr/share/Keyboard-Guide/audio" ]; then
        ok "/usr/share/Keyboard-Guide/audio"
    else
        fail "missing directory: /usr/share/Keyboard-Guide/audio"
    fi
    check_file "usr/share/APPLaunch/applications/keyboard-guide.desktop"
    check_contains "usr/share/APPLaunch/applications/keyboard-guide.desktop" \
        "Exec=/usr/bin/env KEYBOARD_GUIDE_KEYBOARD_DEVICE=$KEYBOARD_GUIDE_DEVICE /usr/share/APPLaunch/bin/M5CardputerZero-Keyboard-Guide"

    echo "==> Q graphical console and APPLaunch devices"
    CG_UNIT_REL="usr/lib/systemd/system/cardputerq-console-gui.service"
    CG_LINK_REL="etc/systemd/system/multi-user.target.wants/cardputerq-console-gui.service"
    check_managed_file "$CG_UNIT_REL" "644"
    if [ -f "$MNT/$CG_UNIT_REL" ] && [ ! -L "$MNT/$CG_UNIT_REL" ]; then
        for needle in \
            "Description=CardputerQ graphical console setup (VT9 + KD_GRAPHICS)" \
            "After=local-fs.target" \
            "Before=user@1000.service LaunchWizard.service" \
            "Type=oneshot" \
            "RemainAfterExit=yes" \
            "ExecStart=/usr/bin/chvt 9" \
            "ExecStart=/usr/bin/python3 -c 'import fcntl,os; fcntl.ioctl(os.open(\"/dev/tty9\", os.O_RDWR), 0x4B3A, 1)'" \
            "WantedBy=multi-user.target"; do
            check_contains "$CG_UNIT_REL" "$needle"
        done
    fi
    if [ -L "$MNT/$CG_LINK_REL" ] &&
        [ "$(readlink "$MNT/$CG_LINK_REL")" = "/usr/lib/systemd/system/cardputerq-console-gui.service" ]; then
        ok "/$CG_LINK_REL -> /usr/lib/systemd/system/cardputerq-console-gui.service"
    else
        fail "missing or wrong cardputerq-console-gui.service enable link"
    fi
    if [ -e "$MNT/etc/systemd/system/cardputerq-console-gui.service" ] ||
        [ -L "$MNT/etc/systemd/system/cardputerq-console-gui.service" ]; then
        fail "cardputerq-console-gui.service is masked or overridden in /etc/systemd/system"
    else
        ok "cardputerq-console-gui.service is not masked or overridden"
    fi
    check_exec "usr/bin/chvt"
    check_exec "usr/bin/python3"

    APP_DEV_DROPIN_REL="usr/lib/systemd/user/APPLaunch.service.d/10-cardputerq-device.conf"
    check_managed_file "$APP_DEV_DROPIN_REL" "644"
    check_contains "$APP_DEV_DROPIN_REL" "Environment=LV_LINUX_FBDEV_DEVICE=/dev/fb0"
    check_contains "$APP_DEV_DROPIN_REL" "Environment=LV_LINUX_KEYBOARD_DEVICE=$KEYBOARD_GUIDE_DEVICE"
else
    note "LAUNCHER_KIOSK=no: skipping LaunchWizard first-boot flow and Keyboard-Guide checks"
    check_absent_rel "$LW_WANTS_REL" "kiosk=no does not enable LaunchWizard.service"
    check_absent_rel "var/lib/LaunchWizard/run-oobe" "kiosk=no does not arm LaunchWizard OOBE"
    check_absent_rel "var/lib/LaunchWizard/run-keyboard-guide" "kiosk=no does not arm Keyboard-Guide"
fi

# --- Q factory account (kiosk mode) -----------------------------------------

echo "==> Q factory account"
if [ "$LAUNCHER_KIOSK" = yes ]; then
    ACCT_PASSWD="$(awk -F: -v u="$LAUNCHER_USER" '$1 == u { print; exit }' "$MNT/etc/passwd" 2>/dev/null || true)"
    if [ -n "$ACCT_PASSWD" ]; then
        ACCT_UID=""
        ACCT_HOME=""
        ACCT_SHELL=""
        IFS=: read -r _ _ ACCT_UID _ _ ACCT_HOME ACCT_SHELL <<<"$ACCT_PASSWD" || true
        if [ "$ACCT_UID" = "1000" ]; then
            ok "$LAUNCHER_USER exists with UID 1000 (home $ACCT_HOME)"
        else
            fail "$LAUNCHER_USER has UID ${ACCT_UID:-missing}, expected 1000"
        fi
    else
        fail "account missing from /etc/passwd: $LAUNCHER_USER"
    fi

    SHADOW_FILE="$MNT/etc/shadow"
    S_HASH=""
    S_LAST=""
    S_MIN=""
    S_MAX=""
    S_WARN=""
    S_INACT=""
    S_EXPIRE=""
    if [ -f "$SHADOW_FILE" ] && [ ! -L "$SHADOW_FILE" ]; then
        SHADOW_ENTRY="$(awk -F: -v u="$LAUNCHER_USER" '$1 == u { print; exit }' "$SHADOW_FILE" 2>/dev/null || true)"
        if [ -n "$SHADOW_ENTRY" ]; then
            IFS=: read -r _ S_HASH S_LAST S_MIN S_MAX S_WARN S_INACT S_EXPIRE <<<"$SHADOW_ENTRY" || true
            case "$S_HASH" in
                '$'*) ok "$LAUNCHER_USER shadow entry has a real crypt password hash" ;;
                *) fail "$LAUNCHER_USER shadow entry has no usable password hash (locked/empty)" ;;
            esac
            case "$S_LAST" in
                '' | *[!0-9]*)
                    fail "$LAUNCHER_USER shadow last-change field is not numeric: '${S_LAST:-empty}'"
                    ;;
                *)
                    if [ "$S_LAST" -gt 0 ]; then
                        ok "$LAUNCHER_USER password last-change day is $S_LAST (not 0/must-change)"
                    else
                        fail "$LAUNCHER_USER password last-change day is $S_LAST; expected > 0 (no forced change)"
                    fi
                    ;;
            esac
            case "$S_MAX" in
                '' | *[!0-9]*)
                    fail "$LAUNCHER_USER shadow max-days field is not numeric: '${S_MAX:-empty}'"
                    ;;
                *)
                    if [ "$S_MAX" -gt 0 ]; then
                        ok "$LAUNCHER_USER password max-days is $S_MAX (no forced expiry)"
                    else
                        fail "$LAUNCHER_USER password max-days is $S_MAX; expected a positive value"
                    fi
                    ;;
            esac
            case "$S_INACT" in
                '' | -1) ok "$LAUNCHER_USER shadow inactive field is unset (never)" ;;
                *) fail "$LAUNCHER_USER shadow inactive field is '$S_INACT', expected empty or -1" ;;
            esac
            case "$S_EXPIRE" in
                '' | -1) ok "$LAUNCHER_USER account expiry field is unset (never)" ;;
                *) fail "$LAUNCHER_USER account expiry field is '$S_EXPIRE', expected empty or -1" ;;
            esac

            HASH_TOOL=""
            if command -v openssl >/dev/null 2>&1; then
                HASH_TOOL="openssl"
            elif command -v perl >/dev/null 2>&1; then
                HASH_TOOL="perl"
            fi
            case "$S_HASH" in
                '$6$rounds='*)
                    note "$LAUNCHER_USER shadow hash uses SHA-512 crypt with an explicit rounds prefix; password value not recomputed on the host (shadow state is valid; LaunchWizard tests cover arduino/arduino)"
                    ;;
                '$6$'*'$'*)
                    HASH_SALT="${S_HASH#\$6\$}"
                    HASH_SALT="${HASH_SALT%%\$*}"
                    COMPUTED_HASH=""
                    if [ "$HASH_TOOL" = "openssl" ]; then
                        COMPUTED_HASH="$(openssl passwd -6 -salt "$HASH_SALT" \
                            "$LAUNCHER_DEFAULT_PASSWORD" 2>/dev/null || true)"
                    elif [ "$HASH_TOOL" = "perl" ]; then
                        COMPUTED_HASH="$(perl -e 'my ($p, $s) = @ARGV; print crypt($p, "\$6\$" . $s), "\n"' \
                            "$LAUNCHER_DEFAULT_PASSWORD" "$HASH_SALT" 2>/dev/null || true)"
                    fi
                    if [ -z "$HASH_TOOL" ]; then
                        warn "neither openssl nor perl available; cannot recompute SHA-512 crypt hash (shadow state is valid; LaunchWizard tests cover arduino/arduino)"
                    elif [ "$COMPUTED_HASH" = "$S_HASH" ]; then
                        ok "$LAUNCHER_USER password hash matches LAUNCHER_DEFAULT_PASSWORD (SHA-512 crypt)"
                    else
                        fail "$LAUNCHER_USER password hash does not match LAUNCHER_DEFAULT_PASSWORD"
                    fi
                    ;;
                *)
                    note "$LAUNCHER_USER shadow hash is not SHA-512 crypt; password value not recomputed on the host (shadow state is valid; LaunchWizard tests cover arduino/arduino)"
                    ;;
            esac
        else
            fail "no /etc/shadow entry for $LAUNCHER_USER"
        fi
    else
        fail "missing regular file: /etc/shadow"
    fi

    if command -v passwd >/dev/null 2>&1; then
        PS_NAME=""
        PS_STATE=""
        if PASSWD_STATUS_OUT="$(LC_ALL=C passwd -R "$MNT" -S "$LAUNCHER_USER" 2>&1)"; then
            read -r PS_NAME PS_STATE _ <<<"$PASSWD_STATUS_OUT" || true
            if [ "$PS_NAME" = "$LAUNCHER_USER" ] && [ "$PS_STATE" = "P" ]; then
                ok "passwd -R -S reports $LAUNCHER_USER P (usable password)"
            else
                fail "passwd -R -S reports '${PASSWD_STATUS_OUT:-empty}', expected '$LAUNCHER_USER P ...'"
            fi
        else
            fail "passwd -R $MNT -S $LAUNCHER_USER failed: $PASSWD_STATUS_OUT"
        fi
    else
        fail "passwd command not found on the host (needed for -R account verification)"
    fi
    if command -v chage >/dev/null 2>&1; then
        if CHAGE_OUT="$(LC_ALL=C chage -R "$MNT" -l "$LAUNCHER_USER" 2>&1)"; then
            if grep -Eiq 'must be changed' <<<"$CHAGE_OUT"; then
                fail "chage -R -l reports password must be changed for $LAUNCHER_USER: $CHAGE_OUT"
            else
                ok "chage -R -l: $LAUNCHER_USER password does not have to be changed"
            fi
            if grep -Eiq '^Last password change[[:space:]]*:[[:space:]]*(never)?[[:space:]]*$' <<<"$CHAGE_OUT"; then
                fail "chage -R -l does not show a last password change date: $CHAGE_OUT"
            else
                ok "chage -R -l shows a last password change date"
            fi
        else
            fail "chage -R $MNT -l $LAUNCHER_USER failed: $CHAGE_OUT"
        fi
    else
        fail "chage command not found on the host (needed for -R account verification)"
    fi
else
    note "LAUNCHER_KIOSK=no: skipping Q factory account state checks"
fi

# --- CardputerZero applications ---------------------------------------------

echo "==> CardputerZero applications"
APPS_COMPAT_PACKAGE="cardputerq-raspi-utils-compat"
APPS_COMPAT_VERSION="0~unoq1"
APPS_COMPAT_EXPECTED="$APPS_COMPAT_PACKAGE=$APPS_COMPAT_VERSION"
APPS_COUNT=0
APPS_MANIFEST_SHA256=""
if [ -f "$APPS_MANIFEST" ]; then
    APPS_MANIFEST_SHA256="$(sha256sum "$APPS_MANIFEST" | awk '{print $1}')"
    ok "apps manifest present: $APPS_MANIFEST"
else
    fail "missing CardputerZero apps manifest: $APPS_MANIFEST"
fi
if [ -n "$APPS_MANIFEST_SHA256" ] &&
    [ "$(buildinfo_val LAUNCHER_APPS_MANIFEST_SHA256)" = "$APPS_MANIFEST_SHA256" ]; then
    ok "buildinfo LAUNCHER_APPS_MANIFEST_SHA256 matches manifest"
else
    fail "buildinfo LAUNCHER_APPS_MANIFEST_SHA256 does not match $APPS_MANIFEST"
fi
APPS_BUILDINFO="$(buildinfo_val LAUNCHER_APPS)"
APP_SUMMARY_ENTRIES=()
if [ -n "$APPS_BUILDINFO" ]; then
    IFS=',' read -r -a APP_SUMMARY_ENTRIES <<<"$APPS_BUILDINFO"
fi
APPS_SUMMARY_COUNT=${#APP_SUMMARY_ENTRIES[@]}

app_line_no=0
while IFS=$'\t' read -r app_pkg app_repo app_prefix app_bin app_desktop app_extra ||
    [ -n "${app_pkg:-}" ]; do
    app_line_no=$((app_line_no + 1))
    case "$app_pkg" in
        '' | \#*) continue ;;
    esac
    app_row_ok=1
    [ -z "${app_extra:-}" ] || {
        fail "apps manifest:$app_line_no: expected 5 tab-separated columns"
        app_row_ok=0
    }
    [ -n "$app_repo" ] && [ -n "$app_prefix" ] &&
        [ -n "$app_bin" ] && [ -n "$app_desktop" ] || {
        fail "apps manifest:$app_line_no: incomplete manifest row"
        app_row_ok=0
    }
    if [ "$app_row_ok" -ne 1 ]; then
        continue
    fi
    [[ "$app_repo" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || {
        fail "apps manifest:$app_line_no: invalid GitHub repository: $app_repo"
        continue
    }
    [[ "$app_prefix" =~ ^[A-Za-z0-9._+-]+$ ]] && [[ "$app_prefix" == *_ ]] || {
        fail "apps manifest:$app_line_no: invalid asset prefix: $app_prefix"
        continue
    }
    [[ "$app_bin" =~ ^[A-Za-z0-9._+@/-]+$ ]] && [ "${app_bin#/}" = "$app_bin" ] &&
        [[ "$app_bin" != *..* ]] || {
        fail "apps manifest:$app_line_no: invalid binary path: $app_bin"
        continue
    }
    [[ "$app_desktop" =~ ^[A-Za-z0-9._+@/-]+$ ]] && [ "${app_desktop#/}" = "$app_desktop" ] &&
        [[ "$app_desktop" != *..* ]] || {
        fail "apps manifest:$app_line_no: invalid desktop path: $app_desktop"
        continue
    }
    app_summary_entry="${APP_SUMMARY_ENTRIES[$APPS_COUNT]:-}"
    app_ver=""
    if [ -n "$app_summary_entry" ]; then
        entry_pkg="${app_summary_entry%%=*}"
        entry_ver="${app_summary_entry#*=}"
        if [ "$entry_pkg" = "$app_pkg" ] && [ "$entry_ver" != "$app_summary_entry" ] &&
            [[ "$entry_ver" =~ ^[A-Za-z0-9.+:~_-]+$ ]]; then
            app_ver="$entry_ver"
            ok "buildinfo LAUNCHER_APPS resolves $app_pkg=$app_ver"
        else
            fail "buildinfo LAUNCHER_APPS entry $((APPS_COUNT + 1)) is '$app_summary_entry', expected '$app_pkg=<version>'"
        fi
    else
        fail "buildinfo LAUNCHER_APPS has no entry at position $((APPS_COUNT + 1)) for $app_pkg"
    fi
    APPS_COUNT=$((APPS_COUNT + 1))

    app_stanza=""
    if [ -f "$STATUS_FILE" ]; then
        app_stanza="$(awk -v p="$app_pkg" '
            BEGIN { RS = "" }
            index($0, "Package: " p "\n") == 1 { print; exit }
        ' "$STATUS_FILE")"
    fi
    if [ -n "$app_stanza" ]; then
        ok "dpkg: package $app_pkg present"
    else
        fail "dpkg: package $app_pkg not installed"
    fi
    app_inst_ver="$(printf '%s\n' "$app_stanza" | awk '$1 == "Version:" { print $2; exit }')"
    app_inst_arch="$(printf '%s\n' "$app_stanza" | awk '$1 == "Architecture:" { print $2; exit }')"
    app_inst_status="$(printf '%s\n' "$app_stanza" | awk '/^Status: / { sub(/^Status: /, ""); print; exit }')"
    if [ "$app_inst_ver" = "$app_ver" ]; then
        ok "$app_pkg version matches buildinfo resolved version ($app_ver)"
    else
        fail "$app_pkg installed version ${app_inst_ver:-missing} != buildinfo LAUNCHER_APPS version ${app_ver:-missing}"
    fi
    if [ "$app_inst_arch" = "arm64" ]; then
        ok "$app_pkg architecture: arm64"
    else
        fail "$app_pkg architecture ${app_inst_arch:-missing} != arm64"
    fi
    if [ "$app_inst_status" = "install ok installed" ]; then
        ok "$app_pkg Status: install ok installed"
    else
        fail "$app_pkg Status is '${app_inst_status:-missing}', expected 'install ok installed'"
    fi
    check_exec "$app_bin"
    check_file "$app_desktop"
    if [ -f "$MNT/$app_desktop" ] && [ ! -L "$MNT/$app_desktop" ]; then
        app_desktop_exec="$(grep -m1 '^Exec=' "$MNT/$app_desktop" || true)"
        case "$app_desktop_exec" in
            *"$app_bin"*) ok "$app_pkg desktop Exec references /$app_bin" ;;
            *) fail "$app_pkg desktop Exec does not reference /$app_bin: ${app_desktop_exec:-missing Exec}" ;;
        esac
    fi
done <"$APPS_MANIFEST"

if [ "$APPS_COUNT" -gt 0 ]; then
    if [ "$APPS_SUMMARY_COUNT" -eq "$APPS_COUNT" ]; then
        ok "buildinfo LAUNCHER_APPS records $APPS_COUNT resolved packages"
    else
        fail "buildinfo LAUNCHER_APPS has $APPS_SUMMARY_COUNT entries, expected $APPS_COUNT (manifest order)"
    fi
else
    fail "CardputerZero apps manifest is empty: $APPS_MANIFEST"
fi
if [ "$(buildinfo_val LAUNCHER_APPS_COMPAT)" = "$APPS_COMPAT_EXPECTED" ]; then
    ok "buildinfo LAUNCHER_APPS_COMPAT matches $APPS_COMPAT_EXPECTED"
else
    fail "buildinfo LAUNCHER_APPS_COMPAT is '$(buildinfo_val LAUNCHER_APPS_COMPAT)', expected '$APPS_COMPAT_EXPECTED'"
fi

compat_stanza=""
if [ -f "$STATUS_FILE" ]; then
    compat_stanza="$(awk -v p="$APPS_COMPAT_PACKAGE" '
        BEGIN { RS = "" }
        index($0, "Package: " p "\n") == 1 { print; exit }
    ' "$STATUS_FILE")"
fi
if [ -n "$compat_stanza" ]; then
    ok "dpkg: compatibility provider $APPS_COMPAT_PACKAGE present"
else
    fail "dpkg: compatibility provider $APPS_COMPAT_PACKAGE not installed"
fi
compat_ver="$(printf '%s\n' "$compat_stanza" | awk '$1 == "Version:" { print $2; exit }')"
compat_status="$(printf '%s\n' "$compat_stanza" | awk '/^Status: / { sub(/^Status: /, ""); print; exit }')"
compat_provides="$(printf '%s\n' "$compat_stanza" | awk '/^Provides: / { sub(/^Provides: /, ""); print; exit }')"
if [ "$compat_ver" = "$APPS_COMPAT_VERSION" ]; then
    ok "$APPS_COMPAT_PACKAGE version matches $APPS_COMPAT_VERSION"
else
    fail "$APPS_COMPAT_PACKAGE version ${compat_ver:-missing} != $APPS_COMPAT_VERSION"
fi
if [ "$compat_status" = "install ok installed" ]; then
    ok "$APPS_COMPAT_PACKAGE Status: install ok installed"
else
    fail "$APPS_COMPAT_PACKAGE Status is '${compat_status:-missing}', expected 'install ok installed'"
fi
if [[ "$compat_provides" == *raspi-utils-dt* ]] &&
    [[ "$compat_provides" == *raspi-utils-core* ]]; then
    ok "$APPS_COMPAT_PACKAGE provides raspi-utils-dt and raspi-utils-core"
else
    fail "$APPS_COMPAT_PACKAGE does not provide both raspi-utils-dt and raspi-utils-core"
fi
for app_sudoer in \
    etc/sudoers.d/m5cardputerzero-cap-cc1101-nfc \
    etc/sudoers.d/m5cardputerzero-cap-cc1101-subg-chat \
    etc/sudoers.d/m5cardputerzero-cap-lora-1262-gps; do
    check_managed_file "$app_sudoer" "440"
    check_contains "$app_sudoer" '%gpio ALL=(root) NOPASSWD: /usr/share/APPLaunch/bin/'
done

# --- Raspberry Pi OOBE artifacts (must stay absent) -------------------------

echo "==> no Raspberry Pi OOBE artifacts"
for rel in \
    var/lib/applaunch/run-oobe \
    etc/xdg/autostart/piwiz.desktop \
    etc/lightdm/lightdm.conf.d/99-cardputerzero-firstboot.conf \
    etc/lightdm/lightdm.conf.d/50-launchwizard-autologin.conf \
    usr/share/lightdm/lightdm.conf.d/99-cardputerzero-firstboot.conf \
    usr/share/lightdm/lightdm.conf.d/50-launchwizard-autologin.conf \
    etc/systemd/system/userconfig.service \
    usr/lib/systemd/system/userconfig.service \
    lib/systemd/system/userconfig.service \
    etc/systemd/system/multi-user.target.wants/userconfig.service \
    lib/systemd/system/multi-user.target.wants/userconfig.service \
    usr/lib/userconf-pi/userconf \
    usr/bin/piwiz \
    usr/sbin/piwiz; do
    check_absent_rel "$rel" "Raspberry Pi first-boot marker"
done
if [ -e "$HOME_MNT/.config/autostart/piwiz.desktop" ] || [ -L "$HOME_MNT/.config/autostart/piwiz.desktop" ]; then
    fail "unexpected piwiz autostart on the home partition"
else
    ok "no piwiz autostart on the home partition"
fi

# --- Update lock ------------------------------------------------------------

echo "==> update lock"
UPDATER_TOP="$MNT/etc/systemd/system/applaunch-updater.service"
updater_vendor=""
for rel in usr/lib/systemd/system/applaunch-updater.service lib/systemd/system/applaunch-updater.service; do
    if [ -e "$MNT/$rel" ] || [ -L "$MNT/$rel" ]; then
        updater_vendor="$rel"
        break
    fi
done
if [ -L "$UPDATER_TOP" ]; then
    if [ "$(readlink "$UPDATER_TOP")" = "/dev/null" ]; then
        ok "applaunch-updater.service is masked -> /dev/null"
    else
        fail "applaunch-updater.service points to $(readlink "$UPDATER_TOP"), expected /dev/null"
    fi
elif [ -e "$UPDATER_TOP" ] || [ -d "$UPDATER_TOP" ]; then
    fail "unexpected non-mask /etc/systemd/system/applaunch-updater.service"
elif [ -n "$updater_vendor" ]; then
    fail "$UPDATER_TOP is not masked though /$updater_vendor is shipped"
else
    note "applaunch-updater.service is not shipped; no updater mask required"
fi
updater_links="$(find "$MNT/etc/systemd/system" -mindepth 2 -maxdepth 2 -type l \
    -name 'applaunch-updater.service' -print 2>/dev/null || true)"
if [ -n "$updater_links" ]; then
    warn "applaunch-updater.service still has enable link(s) (mask keeps it stopped): $updater_links"
fi
# Normal system update units must not be masked as a side effect.
for unit in unattended-upgrades.service apt-daily.service apt-daily-upgrade.service; do
    if [ -L "$MNT/etc/systemd/system/$unit" ] &&
        [ "$(readlink "$MNT/etc/systemd/system/$unit")" = "/dev/null" ]; then
        warn "normal system update unit is masked (check this is an upstream policy, not stage 27): $unit"
    fi
done
ok "stage 27 does not mask normal system update units (applaunch-updater.service only)"

# --- Optional Q capability package checks -----------------------------------

echo "==> Q capability package checks"
if [ "$REQUIRE_Q_CAPABILITIES" -eq 1 ]; then
    UPDATER_SCRIPT="usr/libexec/applaunch-updater"
    if [ -f "$MNT/$UPDATER_SCRIPT" ] && [ ! -L "$MNT/$UPDATER_SCRIPT" ]; then
        check_exec "$UPDATER_SCRIPT"
        check_contains "$UPDATER_SCRIPT" 'APPLAUNCH_PLATFORM_MARKER=/etc/applaunch/platform'
        check_contains "$UPDATER_SCRIPT" 'in-app updates are disabled'
        check_contains "$UPDATER_SCRIPT" 'refusing to update'
    else
        fail "missing regular executable Q-capable updater: /$UPDATER_SCRIPT"
    fi
    q_updater_unit=""
    for rel in usr/lib/systemd/system/applaunch-updater.service \
        lib/systemd/system/applaunch-updater.service; do
        if [ -f "$MNT/$rel" ] && [ ! -L "$MNT/$rel" ]; then
            q_updater_unit="$rel"
            break
        fi
    done
    if [ -n "$q_updater_unit" ]; then
        ok "/$q_updater_unit"
        check_contains "$q_updater_unit" 'ConditionPathExists=!/etc/applaunch/platform'
    else
        fail "Q-capable package does not ship a regular applaunch-updater.service"
    fi
else
    note "Q capability package checks skipped (pass --require-q-capabilities / VERIFY_REQUIRE_Q_CAPABILITIES=1 after updating LAUNCHER_REF)"
fi

# --- Udev, tmpfiles and ADB -------------------------------------------------

echo "==> permissions and ADB"
check_contains "etc/udev/rules.d/10-cardputerzeroq-backlight.rules" \
    'SUBSYSTEM=="backlight"'
check_contains "etc/udev/rules.d/10-cardputerzeroq-backlight.rules" \
    "chgrp video"
check_contains "etc/tmpfiles.d/applaunch-power.conf" "root gpiod"
check_managed_file "etc/udev/rules.d/10-cardputerzeroq-backlight.rules" "644"
check_managed_file "etc/tmpfiles.d/applaunch-power.conf" "644"

hotplug_entries="$(find "$MNT/etc/systemd/system" "$MNT/usr/lib/systemd/system" \
    "$MNT/lib/systemd/system" -maxdepth 2 -name 'cardputer-adb-hotplug.service' -print 2>/dev/null || true)"
if [ -n "$hotplug_entries" ]; then
    fail "CardputerZero ADB hotplug unit/link present: $hotplug_entries"
else
    ok "CardputerZero ADB hotplug unit/links are absent"
fi
bad_adbd_dropin="$(grep -RIl 'cardputer' "$MNT/etc/systemd/system/adbd.service.d" 2>/dev/null || true)"
if [ -z "$bad_adbd_dropin" ]; then
    ok "no CardputerZero adbd.service.d drop-in"
else
    fail "CardputerZero adbd.service.d drop-in present: $bad_adbd_dropin"
fi

# --- /adb_keys state (type, owner, mode, target/content) --------------------
adb_state_live() {
    local p="$MNT/adb_keys" owner mode target hash
    if [ -L "$p" ]; then
        owner="$(stat -c '%u:%g' -- "$p" 2>/dev/null)" || return 1
        target="$(readlink -- "$p" 2>/dev/null)" || return 1
        printf 'present:symlink:%s:%s\n' "$owner" "$target"
    elif [ -f "$p" ]; then
        owner="$(stat -c '%u:%g' -- "$p" 2>/dev/null)" || return 1
        mode="$(stat -c '%a' -- "$p" 2>/dev/null)" || return 1
        hash="$(sha256sum -- "$p" 2>/dev/null | awk '{print $1}')" || return 1
        [ -n "$hash" ] || return 1
        printf 'present:file:%s:%s:%s\n' "$owner" "$mode" "$hash"
    elif [ -e "$p" ] || [ -d "$p" ]; then
        owner="$(stat -c '%u:%g' -- "$p" 2>/dev/null)" || return 1
        mode="$(stat -c '%a' -- "$p" 2>/dev/null)" || return 1
        printf 'present:other:%s:%s\n' "$owner" "$mode"
    else
        printf 'absent\n'
    fi
}

echo "==> ADB preservation"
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
    ok "/adb_keys state unchanged before/after install (matched hash/metadata)"
else
    fail "/adb_keys state changed before/after install: ${adb_keys_before:-missing} -> ${adb_keys_after:-missing}"
fi

adbd_pkg=no
if [ -f "$STATUS_FILE" ]; then
    adbd_stanza="$(awk 'BEGIN { RS = "" } index($0, "Package: adbd\n") == 1 { print; exit }' "$STATUS_FILE")"
    adbd_status="$(printf '%s\n' "$adbd_stanza" | awk '/^Status: / { sub(/^Status: /, ""); print; exit }')"
    case "$adbd_status" in
        "install ok installed" | "hold ok installed") adbd_pkg=yes ;;
    esac
fi

adbd_mask=no
if [ -L "$MNT/etc/systemd/system/adbd.service" ] &&
    [ "$(readlink "$MNT/etc/systemd/system/adbd.service")" = "/dev/null" ]; then
    adbd_mask=yes
fi
adbd_enable_links="$(find "$MNT/etc/systemd/system" "$MNT/usr/lib/systemd/system" \
    "$MNT/lib/systemd/system" -maxdepth 2 -type l -name 'adbd.service' -print 2>/dev/null |
    while IFS= read -r link; do
        if [ "$link" = "$MNT/etc/systemd/system/adbd.service" ] &&
            [ "$(readlink "$link")" = "/dev/null" ]; then
            continue
        fi
        printf '%s\n' "${link#"$MNT"}"
    done || true)"
if [ "$adbd_pkg" = yes ]; then
    case "$adbd_after" in
        enabled)
            if [ -n "$adbd_enable_links" ]; then
                ok "adbd.service is enabled ($adbd_enable_links)"
            else
                fail "buildinfo records adbd=enable but no adbd.service enable link exists"
            fi
            ;;
        disabled)
            if [ -n "$adbd_enable_links" ] || [ "$adbd_mask" = yes ]; then
                fail "buildinfo records adbd=disabled but enable link/mask exists"
            else
                ok "adbd.service is disabled as recorded"
            fi
            ;;
        masked)
            if [ "$adbd_mask" = yes ]; then
                ok "adbd.service is masked as recorded"
            else
                fail "buildinfo records adbd=masked but /etc/systemd/system/adbd.service is not -> /dev/null"
            fi
            ;;
        static | indirect | generated | transient)
            note "adbd.service state is $adbd_after"
            ;;
        *)
            fail "unrecognized recorded adbd.service state: ${adbd_after:-missing}"
            ;;
    esac
else
    note "adbd package is not installed in the image; recorded adbd state: ${adbd_after:-missing}"
    if [ -n "$adbd_enable_links" ] || [ "$adbd_mask" = yes ]; then
        warn "adbd.service link/mask exists although the adbd package is not installed"
    fi
fi

live_adb="$(adb_state_live 2>/dev/null || true)"
if [ -n "$live_adb" ] && [ "$live_adb" = "$adb_keys_after" ]; then
    ok "/adb_keys live state matches recorded after state ($live_adb)"
else
    fail "/adb_keys live state '${live_adb:-unreadable}' != recorded after state '${adb_keys_after:-missing}'"
fi
case "$live_adb" in
    absent)
        if [ -e "$MNT/adb_keys" ] || [ -L "$MNT/adb_keys" ]; then
            fail "/adb_keys exists although state is absent"
        else
            ok "/adb_keys type: absent"
        fi
        ;;
    present:file:*)
        rest="${live_adb#present:file:}"
        uid="${rest%%:*}"
        rest="${rest#*:}"
        gid="${rest%%:*}"
        rest="${rest#*:}"
        mode="${rest%%:*}"
        sha="${rest#*:}"
        if [ -f "$MNT/adb_keys" ] && [ ! -L "$MNT/adb_keys" ]; then
            ok "/adb_keys type: regular file (uid=$uid gid=$gid mode=$mode)"
            [ "$(stat -c '%u' "$MNT/adb_keys")" = "$uid" ] &&
                [ "$(stat -c '%g' "$MNT/adb_keys")" = "$gid" ] &&
                ok "/adb_keys owner matches recorded state ($uid:$gid)" ||
                fail "/adb_keys owner does not match recorded state ($uid:$gid)"
            [ "$(stat -c '%a' "$MNT/adb_keys")" = "$mode" ] &&
                ok "/adb_keys mode matches recorded state ($mode)" ||
                fail "/adb_keys mode does not match recorded state ($mode)"
            live_sha="$(sha256sum "$MNT/adb_keys" 2>/dev/null | awk '{print $1}')"
            [ -n "$live_sha" ] && [ "$live_sha" = "$sha" ] &&
                ok "/adb_keys content hash matches recorded state" ||
                fail "/adb_keys content hash does not match recorded state"
        else
            fail "/adb_keys is not the recorded regular file"
        fi
        ;;
    present:symlink:*)
        rest="${live_adb#present:symlink:}"
        uid="${rest%%:*}"
        rest="${rest#*:}"
        gid="${rest%%:*}"
        target="${rest#*:}"
        if [ -L "$MNT/adb_keys" ]; then
            ok "/adb_keys type: symlink (uid=$uid gid=$gid target=$target)"
            [ "$(stat -c '%u' "$MNT/adb_keys")" = "$uid" ] &&
                [ "$(stat -c '%g' "$MNT/adb_keys")" = "$gid" ] &&
                ok "/adb_keys symlink owner matches recorded state ($uid:$gid)" ||
                fail "/adb_keys symlink owner does not match recorded state ($uid:$gid)"
            [ "$(readlink "$MNT/adb_keys")" = "$target" ] &&
                ok "/adb_keys symlink target matches recorded state" ||
                fail "/adb_keys symlink target does not match recorded state"
        else
            fail "/adb_keys is not the recorded symlink"
        fi
        ;;
    present:other:*)
        if [ -e "$MNT/adb_keys" ] && [ ! -L "$MNT/adb_keys" ]; then
            ok "/adb_keys exists with recorded non-file type ($live_adb)"
        else
            fail "/adb_keys does not match recorded non-file state ($live_adb)"
        fi
        ;;
    *)
        fail "unrecognized live /adb_keys state: ${live_adb:-empty}"
        ;;
esac

# --- Provenance and cached package ------------------------------------------

echo "==> provenance"
check_file "etc/buildinfo"
duplicate_keys="$(buildinfo_duplicate_keys "$MNT/etc/buildinfo")"
if [ -z "$duplicate_keys" ]; then
    ok "/etc/buildinfo has no duplicate keys"
else
    while IFS= read -r dup; do
        [ -n "$dup" ] || continue
        fail "/etc/buildinfo has duplicate key: $dup"
    done <<<"$duplicate_keys"
fi
for key in LAUNCHER_PACKAGE LAUNCHER_VERSION LAUNCHER_SHA256 LAUNCHER_SOURCE \
    LAUNCHER_REPO LAUNCHER_COMMIT LAUNCHER_USER LAUNCHER_KIOSK \
    LAUNCHER_MASK_LIGHTDM LAUNCHER_LIGHTDM_STATE LAUNCHER_LIGHTDM_PREMASKED \
    LAUNCHER_PLATFORM LAUNCHER_FIRSTBOOT LAUNCHER_KEYBOARD_GUIDE_VERSION \
    LAUNCHER_ADBD_BEFORE LAUNCHER_ADBD_AFTER \
    LAUNCHER_ADB_KEYS_BEFORE LAUNCHER_ADB_KEYS_AFTER \
    LAUNCHER_APPS LAUNCHER_APPS_MANIFEST_SHA256 LAUNCHER_APPS_COMPAT; do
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
if [ "$(buildinfo_val LAUNCHER_MASK_LIGHTDM)" = "$LAUNCHER_MASK_LIGHTDM" ]; then
    ok "buildinfo LAUNCHER_MASK_LIGHTDM matches $LAUNCHER_MASK_LIGHTDM"
else
    fail "buildinfo LAUNCHER_MASK_LIGHTDM mismatch (expected $LAUNCHER_MASK_LIGHTDM)"
fi
if [ "$(buildinfo_val LAUNCHER_PLATFORM)" = "cardputerq" ]; then
    ok "buildinfo LAUNCHER_PLATFORM=cardputerq"
else
    fail "buildinfo LAUNCHER_PLATFORM is not cardputerq"
fi
if [ "$LAUNCHER_KIOSK" = yes ]; then
    EXPECTED_FIRSTBOOT="launchwizard"
    EXPECTED_KBD_GUIDE_VERSION="$KEYBOARD_GUIDE_VERSION"
else
    EXPECTED_FIRSTBOOT="none"
    EXPECTED_KBD_GUIDE_VERSION="none"
fi
if [ "$(buildinfo_val LAUNCHER_FIRSTBOOT)" = "$EXPECTED_FIRSTBOOT" ]; then
    ok "buildinfo LAUNCHER_FIRSTBOOT matches $EXPECTED_FIRSTBOOT"
else
    fail "buildinfo LAUNCHER_FIRSTBOOT is '$(buildinfo_val LAUNCHER_FIRSTBOOT)', expected '$EXPECTED_FIRSTBOOT'"
fi
if [ "$(buildinfo_val LAUNCHER_KEYBOARD_GUIDE_VERSION)" = "$EXPECTED_KBD_GUIDE_VERSION" ]; then
    ok "buildinfo LAUNCHER_KEYBOARD_GUIDE_VERSION matches $EXPECTED_KBD_GUIDE_VERSION"
else
    fail "buildinfo LAUNCHER_KEYBOARD_GUIDE_VERSION is '$(buildinfo_val LAUNCHER_KEYBOARD_GUIDE_VERSION)', expected '$EXPECTED_KBD_GUIDE_VERSION'"
fi
case "$LIGHTDM_STATE_VAL" in
    disabled | masked | absent | unchanged) ok "LIGHTDM_STATE value is valid: $LIGHTDM_STATE_VAL" ;;
    *) fail "LIGHTDM_STATE value is invalid: ${LIGHTDM_STATE_VAL:-missing}" ;;
esac
case "$LIGHTDM_PREMASKED_VAL" in
    yes | no) ok "LIGHTDM_PREMASKED value is valid: $LIGHTDM_PREMASKED_VAL" ;;
    *) fail "LIGHTDM_PREMASKED value is invalid: ${LIGHTDM_PREMASKED_VAL:-missing}" ;;
esac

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

# --- /tmp -------------------------------------------------------------------

echo "==> /tmp and staging leftovers"
run_helper_verify "$STAGING_HELPER" --root "$MNT"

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
