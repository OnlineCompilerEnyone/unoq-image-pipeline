#!/usr/bin/env bash
#
# Runs inside the UNO Q image chroot from 27-launcher/run.sh as root.
#
# Installs the APPLaunch .deb, preserves Arduino's ADB configuration, writes
# the CardputerQ platform marker before dpkg so the package skips Raspberry Pi
# migration logic, normalizes the upstream 1001:1001 ownership of /, /etc and
# /usr to root:root (systemd-tmpfiles/urm.service reject the unsafe path
# transition), and configures the persistent Q runtime:
#   - user/group access for Wi-Fi, rfkill, audio/video/input and gpiod,
#   - kiosk mode only: LaunchWizard first boot (keyboard guide -> account/
#     password setup -> APPLaunch handoff): the pinned Keyboard-Guide deb,
#     /usr/lib/systemd/system/LaunchWizard.service with its multi-user.target
#     wants link and /var/lib/LaunchWizard markers, and the arduino/arduino
#     factory credentials LaunchWizard's Q factory detection expects,
#   - LightDM disable + optional persistent mask, multi-user.target and linger,
#   - per-user APPLaunch.service enable link on the mounted home partition,
#   - cpq-audio-gpio.service TimeoutStartSec drop-in and user@1000 ordering,
#   - first-release update lock (apt-mark hold applaunch; mask the applaunch
#     self-updater unit), leaving normal system security updates alone.
#
# Environment (set by run.sh):
#   LAUNCHER_PACKAGE      path of the .deb inside the chroot staging dir
#   LAUNCHER_HELPERS_DIR  private staging dir with helper scripts and files/
#   LAUNCHER_USER         launcher user (UID 1000); kiosk mode requires arduino
#   LAUNCHER_UID          expected UID (1000)
#   LAUNCHER_DEFAULT_PASSWORD kiosk mode requires arduino (factory password)
#   LAUNCHER_KIOSK        "yes" to take over the display, "no" to keep LightDM
#   LAUNCHER_MASK_LIGHTDM "yes"/"no", effective only with LAUNCHER_KIOSK=yes
#   KEYBOARD_GUIDE_ENABLE "yes" required in kiosk mode (no skips the deb)
#   KEYBOARD_GUIDE_PACKAGE staged keyboard-guide.deb inside the chroot
#   KEYBOARD_GUIDE_VERSION expected package version / buildinfo value
#   KEYBOARD_GUIDE_SHA256  expected sha256 of the staged package
#   KEYBOARD_GUIDE_DEVICE  Q TCA8418 by-path passed to Keyboard-Guide via
#                          KEYBOARD_GUIDE_KEYBOARD_DEVICE (LaunchWizard + desktop)
#   LAUNCHER_APPS_MANIFEST staged TSV of resolved CardputerZero app debs
#                          (package/version/file/sha256/binary/desktop)
#   LAUNCHER_APPS_DIR      directory containing the staged app .deb files
#   LAUNCHER_APPS_COMPAT_PACKAGE / LAUNCHER_APPS_COMPAT_VERSION
#                          local compatibility provider for RPi-only
#                          raspi-utils-* dependencies of Cap-CC1101 apps
#
set -euo pipefail

say() { printf '[launcher-chroot] %s\n' "$*"; }
warn() { printf '[launcher-chroot] WARN: %s\n' "$*" >&2; }
fail() {
    printf '[launcher-chroot] ERROR: %s\n' "$*" >&2
    exit 1
}

LAUNCHER_PACKAGE="${LAUNCHER_PACKAGE:-}"
LAUNCHER_HELPERS_DIR="${LAUNCHER_HELPERS_DIR:-}"
LAUNCHER_USER="${LAUNCHER_USER:-arduino}"
LAUNCHER_UID="${LAUNCHER_UID:-1000}"
LAUNCHER_DEFAULT_PASSWORD="${LAUNCHER_DEFAULT_PASSWORD:-}"
LAUNCHER_KIOSK="${LAUNCHER_KIOSK:-yes}"
LAUNCHER_MASK_LIGHTDM="${LAUNCHER_MASK_LIGHTDM:-yes}"
KEYBOARD_GUIDE_ENABLE="${KEYBOARD_GUIDE_ENABLE:-}"
KEYBOARD_GUIDE_PACKAGE="${KEYBOARD_GUIDE_PACKAGE:-}"
KEYBOARD_GUIDE_VERSION="${KEYBOARD_GUIDE_VERSION:-}"
KEYBOARD_GUIDE_SHA256="${KEYBOARD_GUIDE_SHA256:-}"
KEYBOARD_GUIDE_DEVICE="${KEYBOARD_GUIDE_DEVICE:-}"
KEYBOARD_GUIDE_PKG_NAME="m5cardputerzero-keyboard-guide"
LAUNCHER_APPS_MANIFEST="${LAUNCHER_APPS_MANIFEST:-}"
LAUNCHER_APPS_DIR="${LAUNCHER_APPS_DIR:-}"
LAUNCHER_APPS_COMPAT_PACKAGE="${LAUNCHER_APPS_COMPAT_PACKAGE:-cardputerq-raspi-utils-compat}"
LAUNCHER_APPS_COMPAT_VERSION="${LAUNCHER_APPS_COMPAT_VERSION:-0~unoq1}"
SERVICE_FILE="/usr/lib/systemd/user/APPLaunch.service"
LW_STATE_DIR="/var/lib/LaunchWizard"
LW_UNIT="/usr/lib/systemd/system/LaunchWizard.service"
LW_WANTS_LINK="/etc/systemd/system/multi-user.target.wants/LaunchWizard.service"

[ -n "$LAUNCHER_PACKAGE" ] && [ -f "$LAUNCHER_PACKAGE" ] ||
    fail "launcher package not found: $LAUNCHER_PACKAGE"
case "$LAUNCHER_KIOSK" in
    yes | no) ;;
    *) fail "LAUNCHER_KIOSK must be yes or no, got: $LAUNCHER_KIOSK" ;;
esac
case "$LAUNCHER_MASK_LIGHTDM" in
    yes | no) ;;
    *) fail "LAUNCHER_MASK_LIGHTDM must be yes or no, got: $LAUNCHER_MASK_LIGHTDM" ;;
esac
case "$KEYBOARD_GUIDE_ENABLE" in
    yes | no) ;;
    *) fail "KEYBOARD_GUIDE_ENABLE must be yes or no, got: $KEYBOARD_GUIDE_ENABLE" ;;
esac
if [ "$LAUNCHER_KIOSK" = yes ]; then
    [ "$LAUNCHER_USER" = "arduino" ] ||
        fail "CardputerQ LaunchWizard first-boot flow requires LAUNCHER_USER=arduino, got: $LAUNCHER_USER"
    [ "$LAUNCHER_DEFAULT_PASSWORD" = "arduino" ] ||
        fail "CardputerQ LaunchWizard first-boot flow requires LAUNCHER_DEFAULT_PASSWORD=arduino, got: ${LAUNCHER_DEFAULT_PASSWORD:-empty}"
    [ "$KEYBOARD_GUIDE_ENABLE" = "yes" ] ||
        fail "CardputerQ LaunchWizard first-boot flow requires KEYBOARD_GUIDE_ENABLE=yes, got: $KEYBOARD_GUIDE_ENABLE"
    [ -n "$KEYBOARD_GUIDE_VERSION" ] || fail "KEYBOARD_GUIDE_VERSION is not set"
    [ -n "$KEYBOARD_GUIDE_PACKAGE" ] || fail "keyboard-guide package not staged"
    [ -f "$KEYBOARD_GUIDE_PACKAGE" ] ||
        fail "keyboard-guide package not found: $KEYBOARD_GUIDE_PACKAGE"
    [[ "$KEYBOARD_GUIDE_SHA256" =~ ^[0-9a-fA-F]{64}$ ]] ||
        fail "KEYBOARD_GUIDE_SHA256 must be a 64-character hex digest"
    [[ "$KEYBOARD_GUIDE_DEVICE" =~ ^/dev/input/[A-Za-z0-9._:@+/-]+$ ]] ||
        fail "KEYBOARD_GUIDE_DEVICE must be an absolute /dev/input path, got: ${KEYBOARD_GUIDE_DEVICE:-empty}"
fi
[ -n "$LAUNCHER_HELPERS_DIR" ] && [ -d "$LAUNCHER_HELPERS_DIR" ] ||
    fail "LAUNCHER_HELPERS_DIR not found: ${LAUNCHER_HELPERS_DIR:-empty}"
[ -n "$LAUNCHER_APPS_MANIFEST" ] && [ -f "$LAUNCHER_APPS_MANIFEST" ] ||
    fail "CardputerZero apps manifest not staged: ${LAUNCHER_APPS_MANIFEST:-empty}"
[ -n "$LAUNCHER_APPS_DIR" ] && [ -d "$LAUNCHER_APPS_DIR" ] ||
    fail "CardputerZero apps directory not staged: ${LAUNCHER_APPS_DIR:-empty}"
HELPERS="$LAUNCHER_HELPERS_DIR"
for rel in \
    buildinfo.sh \
    rootpath.sh \
    lightdm-state.sh \
    user-service-link.sh \
    platform-marker.sh \
    files/10-cardputerzeroq-backlight.rules \
    files/49-cpq-network.rules \
    files/99-cardputerq-rfkill.rules \
    files/applaunch-power.conf \
    files/40-cpq-timeout.conf \
    files/LaunchWizard.service \
    files/cardputerq-console-gui.service; do
    [ -f "$HELPERS/$rel" ] || fail "missing staged helper/file: $HELPERS/$rel"
done

# shellcheck source=/dev/null
source "$HELPERS/buildinfo.sh"
# shellcheck source=/dev/null
source "$HELPERS/rootpath.sh"

for cmd in getent groupadd usermod id install dpkg dpkg-deb dpkg-query apt-get apt-mark \
    systemctl sha256sum stat readlink find awk sed grep sort tr cut cp rm mv mktemp \
    chown chmod chpasswd chage passwd chvt python3 comm join; do
    command -v "$cmd" >/dev/null 2>&1 || fail "required command not found: $cmd"
done

# --- Top-level ownership normalization --------------------------------------

# The upstream UNO Q rootfs ships /, /etc and /usr owned by 1001:1001. systemd
# then refuses to start systemd-tmpfiles and urm.service with
# "Detected unsafe path transition / (owned by 1001) -> /run (owned by root)".
# Normalize only these three directory inodes to root:root; chown preserves
# their modes. /home and user data are deliberately not touched.
for top in / /etc /usr; do
    [ -d "$top" ] && [ ! -L "$top" ] ||
        fail "expected a real directory for ownership normalization: $top"
    before_owner="$(stat -c '%u:%g' -- "$top" 2>/dev/null || true)"
    say "Normalizing ownership of $top: ${before_owner:-unknown} -> 0:0 (upstream 1001 layout breaks systemd-tmpfiles/urm.service)"
done
chown 0:0 -- / /etc /usr || fail "failed to chown / /etc /usr to 0:0"
for top in / /etc /usr; do
    owner="$(stat -c '%u:%g' -- "$top" 2>/dev/null || true)"
    [ "$owner" = "0:0" ] ||
        fail "$top is owned by ${owner:-unknown} after normalization, expected 0:0"
done
say "Top-level ownership normalized: / /etc /usr are root:root"

USER_LINE="$(getent passwd "$LAUNCHER_USER" || true)"
[ -n "$USER_LINE" ] || fail "launcher user not found in passwd: $LAUNCHER_USER"
IFS=: read -r _ _ APP_UID _ _ APP_HOME _ <<<"$USER_LINE"
[ "$APP_UID" = "$LAUNCHER_UID" ] ||
    fail "$LAUNCHER_USER has UID $APP_UID, expected $LAUNCHER_UID (the package targets UID 1000)"
[ -n "$APP_HOME" ] && [ -d "$APP_HOME" ] || fail "launcher home missing: $APP_HOME"

ADB_GUARD=/tmp/unoq-adb-guard
ADB_NEEDS_RESTORE=0
WORK_DIR=""
LIGHTDM_STATE=""
LIGHTDM_PREMASKED=""
ADBD_BEFORE=""
ADBD_AFTER=""
ADB_KEYS_BEFORE=""
ADB_KEYS_AFTER=""

# --- helpers ---------------------------------------------------------------

ensure_dir() {
    local dir="$1" mode="$2"
    if [ -L "$dir" ]; then
        fail "directory path is a symlink: $dir"
    fi
    if [ -d "$dir" ]; then
        return 0
    fi
    if [ -e "$dir" ]; then
        fail "path exists but is not a directory: $dir"
    fi
    install -d -m "$mode" -o 0 -g 0 -- "$dir" ||
        fail "failed to create directory: $dir"
}

# Install or replace one image-managed regular file. Existing symlinks or
# non-regular files at the destination are refused rather than followed.
install_managed_file() {
    local src="$1" dest="$2" mode="$3"
    [ -f "$src" ] || fail "missing staged source file: $src"
    if [ -L "$dest" ]; then
        fail "managed file path is a symlink: $dest"
    fi
    if [ -e "$dest" ] && [ ! -f "$dest" ]; then
        fail "managed file path is not a regular file: $dest"
    fi
    install -m "$mode" -o 0 -g 0 -- "$src" "$dest" ||
        fail "failed to install $dest"
}

user_in_group() {
    local user="$1" group="$2" groups
    groups="$(id -nG "$user" 2>/dev/null)" || return 1
    case " $groups " in
        *" $group "*) return 0 ;;
        *) return 1 ;;
    esac
}

require_group() {
    local group="$1"
    getent group "$group" >/dev/null 2>&1 || fail "required group does not exist in image: $group"
}

group_members() {
    local group="$1"
    getent group "$group" 2>/dev/null | cut -d: -f4 || true
}

add_user_to_group() {
    local user="$1" group="$2"
    user_in_group "$user" "$group" && return 0
    usermod -aG "$group" "$user" || fail "failed to add $user to group $group"
}

adbd_state() {
    local state
    state="$(systemctl is-enabled adbd.service 2>/dev/null | awk 'NF { print; exit }' || true)"
    printf '%s\n' "${state:-unknown}"
}

# Encode /adb_keys state without logging its content: type, owner, mode and
# (for regular files) a content hash; symlink targets are recorded literally.
adb_state_of() {
    local p="$1" owner mode target hash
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

adb_keys_state() {
    adb_state_of /adb_keys
}

# Remove cardputer-adb-hotplug.service and its enable links (postinst may
# create them when adbd is enabled). Never touches adbd.service itself.
remove_hotplug_residues() {
    local rc=0 p
    if command -v systemctl >/dev/null 2>&1; then
        systemctl --root=/ disable cardputer-adb-hotplug.service >/dev/null 2>&1 || true
    fi
    p=/etc/systemd/system/cardputer-adb-hotplug.service
    if [ -L "$p" ] || [ -e "$p" ]; then
        rm -f -- "$p" || rc=1
    fi
    while IFS= read -r p; do
        [ -n "$p" ] || continue
        if [ -L "$p" ]; then
            rm -f -- "$p" || rc=1
        else
            rc=1
        fi
    done < <(find /etc/systemd/system -mindepth 2 -maxdepth 2 \
        -name 'cardputer-adb-hotplug.service' -print 2>/dev/null)
    if [ -n "$(find /etc/systemd/system -mindepth 1 -maxdepth 2 \
        -name 'cardputer-adb-hotplug.service' -print -quit 2>/dev/null)" ]; then
        rc=1
    fi
    if [ -e /usr/lib/systemd/system/cardputer-adb-hotplug.service ] ||
        [ -L /usr/lib/systemd/system/cardputer-adb-hotplug.service ] ||
        [ -e /lib/systemd/system/cardputer-adb-hotplug.service ] ||
        [ -L /lib/systemd/system/cardputer-adb-hotplug.service ]; then
        rc=1
    fi
    return "$rc"
}

# Restore /adb_keys and remove hotplug residues from the backup in $ADB_GUARD.
# Returns nonzero (keeping the guard for the next run) unless the restored
# state is byte/metadata-identical to the recorded before state.
restore_adb_state() {
    local rc=0 target=/adb_keys before after

    if [ -L "$ADB_GUARD" ] || [ ! -d "$ADB_GUARD" ]; then
        return 1
    fi
    if [ -f "$ADB_GUARD/existed" ]; then
        if [ ! -L "$ADB_GUARD/adb_keys" ] && [ ! -e "$ADB_GUARD/adb_keys" ]; then
            return 1
        fi
        rm -rf -- "$target" || rc=1
        cp -a -- "$ADB_GUARD/adb_keys" "$target" || rc=1
    elif [ -f "$ADB_GUARD/absent" ]; then
        rm -rf -- "$target" || rc=1
    else
        return 1
    fi
    remove_hotplug_residues || rc=1
    if [ -f "$ADB_GUARD/before_state" ]; then
        before="$(cat -- "$ADB_GUARD/before_state" 2>/dev/null || true)"
        after="$(adb_keys_state 2>/dev/null || true)"
        if [ -z "$before" ] || [ "$before" != "$after" ]; then
            rc=1
        fi
    fi
    if [ "$rc" -eq 0 ]; then
        rm -rf -- "$ADB_GUARD" || rc=1
    fi
    return "$rc"
}

cleanup_exit() {
    local rc=$?
    trap - EXIT
    set +e
    if [ "$ADB_NEEDS_RESTORE" -eq 1 ]; then
        restore_adb_state || rc=1
    fi
    if [ -d "$ADB_GUARD" ] && [ ! -L "$ADB_GUARD" ] &&
        [ ! -f "$ADB_GUARD/existed" ] && [ ! -f "$ADB_GUARD/absent" ]; then
        rm -rf -- "$ADB_GUARD"
    fi
    if [ -n "$WORK_DIR" ] && [ -d "$WORK_DIR" ]; then
        rm -rf -- "$WORK_DIR"
    fi
    exit "$rc"
}
trap cleanup_exit EXIT

WORK_DIR="$(mktemp -d /tmp/unoq-launcher-work.XXXXXXXX)" ||
    fail "failed to create private work directory"
chmod 0700 "$WORK_DIR" || fail "failed to secure private work directory"

# --- Platform marker (must exist before dpkg -i) ---------------------------

say "Writing CardputerQ platform marker before package installation"
"$HELPERS/platform-marker.sh" apply --root / ||
    fail "failed to write /etc/applaunch/platform"
if ! "$HELPERS/platform-marker.sh" verify --root / >"$WORK_DIR/platform-verify.txt"; then
    cat "$WORK_DIR/platform-verify.txt" >&2 || true
    fail "platform marker verification failed after top-level ownership normalization"
fi
say "Platform marker verified (root-owned parent paths)"

# The shared postinst prefers /etc/tmpfiles.d/applaunch-power.conf over its
# gpio-group /usr/lib copy and applies it immediately. Install the UNO Q gpiod
# override before dpkg so the first install does not fall back to the wrong
# group rule.
ensure_dir /etc/tmpfiles.d 0755
install_managed_file "$HELPERS/files/applaunch-power.conf" \
    /etc/tmpfiles.d/applaunch-power.conf 0644

# --- Dependencies -----------------------------------------------------------

XDG_STATUS="$(dpkg-query -W -f='${Status}' xdg-user-dirs 2>/dev/null || true)"
if [ "$XDG_STATUS" != "install ok installed" ]; then
    say "Installing missing dependency: xdg-user-dirs"
    apt-get update
    apt-get install -y --no-install-recommends xdg-user-dirs
fi

# --- ADB preservation: recovery and backup ---------------------------------

if [ -e "$ADB_GUARD" ] || [ -L "$ADB_GUARD" ]; then
    [ -L "$ADB_GUARD" ] && fail "ADB guard path is a symlink: $ADB_GUARD"
    [ -d "$ADB_GUARD" ] || fail "ADB guard path is not a directory: $ADB_GUARD"
    [ "$(stat -c '%u:%g' "$ADB_GUARD" 2>/dev/null || true)" = "0:0" ] ||
        fail "ADB guard path is not root-owned: $ADB_GUARD"
    guard_mode="$(stat -c '%a' "$ADB_GUARD" 2>/dev/null || true)"
    (( (8#${guard_mode:-0} & 0022) == 0 )) ||
        fail "ADB guard path is writable by non-root users (mode ${guard_mode:-unknown}): $ADB_GUARD"
    if [ -f "$ADB_GUARD/existed" ] || [ -f "$ADB_GUARD/absent" ]; then
        say "Recovering ADB state from an interrupted earlier run"
        restore_adb_state || fail "failed to recover ADB state from $ADB_GUARD"
    else
        # Incomplete backup: the original was never modified; discard it.
        rm -rf -- "$ADB_GUARD"
    fi
fi

ADBD_BEFORE="$(adbd_state)"
ADB_KEYS_BEFORE="$(adb_keys_state)" ||
    fail "failed to inspect /adb_keys state before installation"
case "$ADB_KEYS_BEFORE" in
    absent | present:file:* | present:symlink:*) ;;
    *) fail "unsupported /adb_keys state (refusing to modify it): $ADB_KEYS_BEFORE" ;;
esac
say "ADB before install: adbd=$ADBD_BEFORE adb_keys=$ADB_KEYS_BEFORE"

install -d -m 0700 -o 0 -g 0 -- "$ADB_GUARD" ||
    fail "failed to create ADB guard directory"
if [ -L /adb_keys ] || [ -e /adb_keys ]; then
    cp -a -- /adb_keys "$ADB_GUARD/adb_keys" ||
        fail "failed to back up /adb_keys"
    printf '%s\n' "$ADB_KEYS_BEFORE" >"$ADB_GUARD/before_state" ||
        fail "failed to record /adb_keys before state"
    : >"$ADB_GUARD/existed" || fail "failed to mark ADB guard backup"
    backup_state="$(adb_state_of "$ADB_GUARD/adb_keys" 2>/dev/null || true)"
    [ "$backup_state" = "$ADB_KEYS_BEFORE" ] ||
        fail "ADB guard backup does not match /adb_keys before state"
else
    printf '%s\n' "$ADB_KEYS_BEFORE" >"$ADB_GUARD/before_state" ||
        fail "failed to record /adb_keys before state"
    : >"$ADB_GUARD/absent" || fail "failed to mark absent /adb_keys"
fi
chmod 0700 "$ADB_GUARD" || fail "failed to secure ADB guard directory"
ADB_NEEDS_RESTORE=1

# --- Install the package ----------------------------------------------------

say "Installing $(dpkg-deb -f "$LAUNCHER_PACKAGE" Package) $(dpkg-deb -f "$LAUNCHER_PACKAGE" Version)"
dpkg -i "$LAUNCHER_PACKAGE"
restore_adb_state || fail "failed to restore ADB state after installing applaunch"
ADB_NEEDS_RESTORE=0

ADBD_AFTER="$(adbd_state)"
ADB_KEYS_AFTER="$(adb_keys_state)" ||
    fail "failed to inspect /adb_keys state after installation"
[ "$ADBD_BEFORE" = "$ADBD_AFTER" ] ||
    fail "adbd.service state changed from '$ADBD_BEFORE' to '$ADBD_AFTER'"
[ "$ADB_KEYS_BEFORE" = "$ADB_KEYS_AFTER" ] ||
    fail "/adb_keys state changed from '$ADB_KEYS_BEFORE' to '$ADB_KEYS_AFTER'"
remove_hotplug_residues ||
    fail "cardputer-adb-hotplug.service residue remains after package install"
say "ADB after install: adbd=$ADBD_AFTER adb_keys=$ADB_KEYS_AFTER"

if [ -n "$(dpkg --audit 2>/dev/null || true)" ]; then
    fail "dpkg audit reports an unfinished package state after installing applaunch"
fi
APPLAUNCH_STATUS="$(dpkg-query -W -f='${Status}' applaunch 2>/dev/null || true)"
if [ "$APPLAUNCH_STATUS" != "install ok installed" ]; then
    fail "applaunch package is not installed/configured (status: ${APPLAUNCH_STATUS:-missing})"
fi

[ ! -L /var/cache/APPLaunch ] || fail "refusing symlinked /var/cache/APPLaunch"
[ ! -L /var/cache/APPLaunch/updates ] || fail "refusing symlinked /var/cache/APPLaunch/updates"
if [ -e /var/cache/APPLaunch/updates ] && [ ! -d /var/cache/APPLaunch/updates ]; then
    fail "/var/cache/APPLaunch/updates exists but is not a directory"
fi
install -d -m 0700 -o 0 -g 0 /var/cache/APPLaunch/updates ||
    fail "failed to create /var/cache/APPLaunch/updates"
install -m 0600 -o 0 -g 0 "$LAUNCHER_PACKAGE" /var/cache/APPLaunch/updates/installed.deb ||
    fail "failed to cache installed.deb"
rm -f "$LAUNCHER_PACKAGE"

[ -x /usr/share/APPLaunch/bin/M5CardputerZero-APPLaunch ] ||
    fail "missing executable: /usr/share/APPLaunch/bin/M5CardputerZero-APPLaunch"
[ -x /usr/share/APPLaunch/bin/LaunchWizard ] ||
    fail "missing executable: /usr/share/APPLaunch/bin/LaunchWizard"
[ -f "$SERVICE_FILE" ] ||
    fail "missing user unit: $SERVICE_FILE"

# --- First-release update lock ---------------------------------------------

say "Locking applaunch for the Q first-release image (APT hold + self-updater mask)"
apt-mark hold applaunch || fail "apt-mark hold applaunch failed"
dpkg-query -W -f='${Status}' applaunch 2>/dev/null | grep -Fxq 'hold ok installed' ||
    fail "applaunch is not held after apt-mark hold"
apt-mark showhold | grep -Eq '^applaunch(:[^[:space:]]+)?$' ||
    fail "apt-mark showhold does not list applaunch"

UPDATER_UNIT=applaunch-updater.service
UPDATER_TOP="/etc/systemd/system/$UPDATER_UNIT"
updater_vendor=0
for candidate in \
    "/usr/lib/systemd/system/$UPDATER_UNIT" \
    "/lib/systemd/system/$UPDATER_UNIT" \
    "/usr/local/lib/systemd/system/$UPDATER_UNIT"; do
    if [ -e "$candidate" ] || [ -L "$candidate" ]; then
        updater_vendor=1
        break
    fi
done
if [ -L "$UPDATER_TOP" ]; then
    [ "$(readlink "$UPDATER_TOP")" = "/dev/null" ] ||
        fail "$UPDATER_TOP points to $(readlink "$UPDATER_TOP"), expected /dev/null"
    say "$UPDATER_UNIT is already masked"
elif [ -e "$UPDATER_TOP" ] || [ -d "$UPDATER_TOP" ]; then
    fail "unexpected /etc/systemd/system/$UPDATER_UNIT override; refusing to overwrite it"
elif [ "$updater_vendor" -eq 1 ]; then
    ensure_dir /etc/systemd/system 0755
    ln -s -- /dev/null "$UPDATER_TOP" || fail "failed to mask $UPDATER_UNIT"
    say "masked $UPDATER_UNIT (the Q first release does not support applaunch OTA)"
else
    say "$UPDATER_UNIT is not shipped; no updater mask needed"
fi

# --- Keyboard-Guide (Q first boot) ------------------------------------------

# LaunchWizard's Q keyboard-guide marker expects the guide binary at
# /usr/share/APPLaunch/bin/M5CardputerZero-Keyboard-Guide and audio under
# /usr/share/Keyboard-Guide/audio. Use the pinned release deb instead of
# building from source; it adds keyboard-guide.desktop and must not overwrite
# any applaunch-owned file.
if [ "$LAUNCHER_KIOSK" = yes ]; then
    say "Installing Keyboard-Guide $KEYBOARD_GUIDE_VERSION"
    expected_kbd_sha="$(printf '%s' "$KEYBOARD_GUIDE_SHA256" | tr '[:upper:]' '[:lower:]')"
    [[ "$expected_kbd_sha" =~ ^[0-9a-f]{64}$ ]] ||
        fail "KEYBOARD_GUIDE_SHA256 must be a 64-character hex digest"
    actual_kbd_sha="$(sha256sum "$KEYBOARD_GUIDE_PACKAGE" | awk '{print $1}')"
    [ "$actual_kbd_sha" = "$expected_kbd_sha" ] ||
        fail "staged Keyboard-Guide package sha256 mismatch: expected $expected_kbd_sha, got $actual_kbd_sha"
    kbd_name="$(dpkg-deb -f "$KEYBOARD_GUIDE_PACKAGE" Package)"
    kbd_arch="$(dpkg-deb -f "$KEYBOARD_GUIDE_PACKAGE" Architecture)"
    kbd_version="$(dpkg-deb -f "$KEYBOARD_GUIDE_PACKAGE" Version)"
    [ "$kbd_name" = "$KEYBOARD_GUIDE_PKG_NAME" ] ||
        fail "unexpected Keyboard-Guide package name '$kbd_name' (expected $KEYBOARD_GUIDE_PKG_NAME)"
    [ "$kbd_arch" = "arm64" ] ||
        fail "unexpected Keyboard-Guide package architecture '$kbd_arch' (expected arm64)"
    [ "$kbd_version" = "$KEYBOARD_GUIDE_VERSION" ] ||
        fail "Keyboard-Guide package version '$kbd_version' does not match KEYBOARD_GUIDE_VERSION '$KEYBOARD_GUIDE_VERSION'"

    # Preflight the package payload: only the guide's own paths may be added;
    # any file already owned by applaunch would be an overwrite and must fail
    # before dpkg touches the installed launcher files.
    while IFS= read -r member; do
        [ -n "$member" ] || continue
        if dpkg-query -S "/$member" 2>/dev/null | grep -q '^applaunch:'; then
            fail "Keyboard-Guide package would overwrite applaunch file: /$member"
        fi
    done < <(dpkg-deb -c "$KEYBOARD_GUIDE_PACKAGE" |
        awk '$1 !~ /^d/ { sub(/^\.\//, "", $NF); print $NF }')

    if ! dpkg -i "$KEYBOARD_GUIDE_PACKAGE"; then
        warn "Keyboard-Guide installation failed; collecting diagnostics"
        dpkg --audit || true
        dpkg-query -W -f='${Package}\t${Status}\t${Version}\n' \
            "$KEYBOARD_GUIDE_PKG_NAME" 2>/dev/null || true
        for dep in libc6 libstdc++6 libgcc-s1 libpulse0; do
            dep_status="$(dpkg-query -W -f='${Status}' "$dep" 2>/dev/null || true)"
            say "Keyboard-Guide dependency $dep: ${dep_status:-not installed}"
        done
        fail "failed to install Keyboard-Guide $KEYBOARD_GUIDE_VERSION"
    fi

    [ -z "$(dpkg --audit 2>/dev/null || true)" ] ||
        fail "dpkg audit reports an unfinished package state after installing Keyboard-Guide"
    KBD_GUIDE_STATUS="$(dpkg-query -W -f='${Status}' "$KEYBOARD_GUIDE_PKG_NAME" 2>/dev/null || true)"
    [ "$KBD_GUIDE_STATUS" = "install ok installed" ] ||
        fail "$KEYBOARD_GUIDE_PKG_NAME is not installed/configured (status: ${KBD_GUIDE_STATUS:-missing})"
    [ -x /usr/share/APPLaunch/bin/M5CardputerZero-Keyboard-Guide ] ||
        fail "missing executable: /usr/share/APPLaunch/bin/M5CardputerZero-Keyboard-Guide"
    [ -d /usr/share/Keyboard-Guide/audio ] && [ ! -L /usr/share/Keyboard-Guide/audio ] ||
        fail "missing directory: /usr/share/Keyboard-Guide/audio"
    [ -f /usr/share/APPLaunch/applications/keyboard-guide.desktop ] &&
        [ ! -L /usr/share/APPLaunch/applications/keyboard-guide.desktop ] ||
        fail "missing regular file: /usr/share/APPLaunch/applications/keyboard-guide.desktop"

    # Keyboard-Guide v1.0.1 hardcodes CardputerZero's I2C by-path
    # (platform-3f804000.i2c-event). LaunchWizard's first-boot guide receives
    # KEYBOARD_GUIDE_KEYBOARD_DEVICE through its env; patch the package's
    # desktop Exec the same way so re-opening Keyboard Guide from APPLaunch on
    # Q also reads the TCA8418 event node. APPLaunch allows an absolute
    # /usr/bin/env executable and these non-shell-metacharacter arguments.
    KBD_GUIDE_DESKTOP="/usr/share/APPLaunch/applications/keyboard-guide.desktop"
    say "Patching Keyboard-Guide desktop entry for CardputerQ keyboard node"
    sed -i "s|^Exec=.*\$|Exec=/usr/bin/env KEYBOARD_GUIDE_KEYBOARD_DEVICE=${KEYBOARD_GUIDE_DEVICE} /usr/share/APPLaunch/bin/M5CardputerZero-Keyboard-Guide|" \
        "$KBD_GUIDE_DESKTOP" || fail "failed to patch Keyboard-Guide desktop entry"
    KBD_GUIDE_EXEC="$(grep -m1 '^Exec=' "$KBD_GUIDE_DESKTOP" || true)"
    [ "$KBD_GUIDE_EXEC" = "Exec=/usr/bin/env KEYBOARD_GUIDE_KEYBOARD_DEVICE=${KEYBOARD_GUIDE_DEVICE} /usr/share/APPLaunch/bin/M5CardputerZero-Keyboard-Guide" ] ||
        fail "unexpected Keyboard-Guide desktop Exec after patch: ${KBD_GUIDE_EXEC:-missing}"

    # The second dpkg -i must not have disturbed the launcher package files or
    # its first-release hold.
    [ -x /usr/share/APPLaunch/bin/M5CardputerZero-APPLaunch ] &&
        [ -x /usr/share/APPLaunch/bin/LaunchWizard ] &&
        [ -f "$SERVICE_FILE" ] ||
        fail "applaunch files changed after installing Keyboard-Guide"
    APPLAUNCH_STATUS_AFTER_KBD="$(dpkg-query -W -f='${Status}' applaunch 2>/dev/null || true)"
    [ "$APPLAUNCH_STATUS_AFTER_KBD" = "hold ok installed" ] ||
        fail "applaunch is no longer held after Keyboard-Guide install (status: ${APPLAUNCH_STATUS_AFTER_KBD:-missing})"

    rm -f "$KEYBOARD_GUIDE_PACKAGE"
    say "Keyboard-Guide $KEYBOARD_GUIDE_VERSION installed"
else
    say "LAUNCHER_KIOSK=no: skipping Keyboard-Guide installation"
fi

# --- CardputerZero applications --------------------------------------------

# The manifest is generated on the host from stages/27-launcher/apps.tsv after
# resolving each repository's latest release and verifying/downloading each
# deb. Re-validate inside the chroot, preflight the
# payload against applaunch/Keyboard-Guide files, then let apt resolve the
# runtime dependencies (libcamera0.8 from trixie-backports, libfmt10,
# libcjson1, ffmpeg, FactoryTest tools, ...) while installing the local debs.
APP_PACKAGES=()
APP_VERSIONS=()
APP_FILES=()
APP_SHAS=()
APP_BINARIES=()
APP_DESKTOPS=()
APP_COUNT=0
app_line_no=0
while IFS=$'\t' read -r app_pkg app_ver app_file app_sha app_bin app_desktop app_extra ||
    [ -n "${app_pkg:-}" ]; do
    app_line_no=$((app_line_no + 1))
    [ -n "$app_pkg" ] || continue
    [ -z "${app_extra:-}" ] ||
        fail "apps manifest:$app_line_no: expected 6 tab-separated columns"
    [ -n "$app_ver" ] && [ -n "$app_file" ] && [ -n "$app_sha" ] &&
        [ -n "$app_bin" ] && [ -n "$app_desktop" ] ||
        fail "apps manifest:$app_line_no: incomplete manifest row"
    case "$app_pkg" in
        applaunch | "$KEYBOARD_GUIDE_PKG_NAME" | "$LAUNCHER_APPS_COMPAT_PACKAGE")
            fail "apps manifest:$app_line_no: reserved package name: $app_pkg"
            ;;
    esac
    case "$app_file" in
        '' | */* | *..*) fail "apps manifest:$app_line_no: invalid app filename: $app_file" ;;
    esac
    [[ "$app_sha" =~ ^[0-9a-fA-F]{64}$ ]] ||
        fail "apps manifest:$app_line_no: malformed SHA256 for $app_pkg"
    app_sha="$(printf '%s' "$app_sha" | tr '[:upper:]' '[:lower:]')"
    [[ "$app_bin" =~ ^[A-Za-z0-9._+@/-]+$ ]] && [ "${app_bin#/}" = "$app_bin" ] &&
        [[ "$app_bin" != *..* ]] ||
        fail "apps manifest:$app_line_no: invalid binary path: $app_bin"
    [[ "$app_desktop" =~ ^[A-Za-z0-9._+@/-]+$ ]] && [ "${app_desktop#/}" = "$app_desktop" ] &&
        [[ "$app_desktop" != *..* ]] ||
        fail "apps manifest:$app_line_no: invalid desktop path: $app_desktop"

    app_path="$LAUNCHER_APPS_DIR/$app_file"
    [ -f "$app_path" ] || fail "staged app package not found: $app_path"
    actual_app_sha="$(sha256sum "$app_path" | awk '{print $1}')"
    [ "$actual_app_sha" = "$app_sha" ] ||
        fail "staged app package sha256 mismatch for $app_pkg: expected $app_sha, got $actual_app_sha"
    dpkg-deb --info "$app_path" >/dev/null 2>&1 ||
        fail "not a valid Debian package: $app_path"
    app_name="$(dpkg-deb -f "$app_path" Package)"
    app_version="$(dpkg-deb -f "$app_path" Version)"
    app_arch="$(dpkg-deb -f "$app_path" Architecture)"
    [ "$app_name" = "$app_pkg" ] ||
        fail "app package name '$app_name' does not match manifest package '$app_pkg'"
    [ "$app_version" = "$app_ver" ] ||
        fail "app package version '$app_version' does not match manifest version '$app_ver' for $app_pkg"
    [ "$app_arch" = "arm64" ] ||
        fail "unexpected app package architecture '$app_arch' for $app_pkg (expected arm64)"

    # Never let an app overwrite applaunch or Keyboard-Guide-owned files.
    while IFS= read -r app_member; do
        [ -n "$app_member" ] || continue
        app_owner="$(dpkg-query -S "/$app_member" 2>/dev/null || true)"
        case "$app_owner" in
            applaunch:* | "$KEYBOARD_GUIDE_PKG_NAME":*)
                fail "app package $app_pkg would overwrite $app_owner: /$app_member"
                ;;
        esac
    done < <(dpkg-deb -c "$app_path" |
        awk '$1 !~ /^d/ { sub(/^\.\//, "", $NF); print $NF }')

    APP_PACKAGES+=("$app_pkg")
    APP_VERSIONS+=("$app_ver")
    APP_FILES+=("$app_file")
    APP_SHAS+=("$app_sha")
    APP_BINARIES+=("$app_bin")
    APP_DESKTOPS+=("$app_desktop")
    APP_COUNT=$((APP_COUNT + 1))
done <"$LAUNCHER_APPS_MANIFEST"
[ "$APP_COUNT" -gt 0 ] || fail "CardputerZero apps manifest is empty"

snapshot_installed_packages() {
    dpkg-query -W -f='${Package}\t${Version}\t${Status}\n' 2>/dev/null |
        awk -F'\t' '$3 == "install ok installed" { print $1 "\t" $2 }' |
        LC_ALL=C sort >"$1"
}

snapshot_installed_packages "$WORK_DIR/pkgs-before"
{
    printf '%s\n' "${APP_PACKAGES[@]}"
    printf '%s\n' "$LAUNCHER_APPS_COMPAT_PACKAGE"
} | LC_ALL=C sort -u >"$WORK_DIR/apps-allowed"

# The two Cap-CC1101 apps declare Raspberry Pi-only raspi-utils-* packages
# that do not exist on UNO Q; their binaries only use libgpiod. A tiny
# provider satisfies the metadata so apt/dpkg stay consistent without
# installing Raspberry Pi utilities or granting extra privileges.
say "Installing raspi-utils compatibility provider: $LAUNCHER_APPS_COMPAT_PACKAGE $LAUNCHER_APPS_COMPAT_VERSION"
compat_dir="$WORK_DIR/raspi-utils-compat"
install -d -m 0755 "$compat_dir/DEBIAN"
cat >"$compat_dir/DEBIAN/control" <<EOF
Package: $LAUNCHER_APPS_COMPAT_PACKAGE
Version: $LAUNCHER_APPS_COMPAT_VERSION
Architecture: all
Maintainer: CardputerZeroQ image pipeline <noreply@cardputerzeroq.invalid>
Section: misc
Priority: optional
Provides: raspi-utils-dt, raspi-utils-core
Description: UNO Q compatibility provider for CardputerZero Cap-CC1101 apps
 The Cap-CC1101 application packages declare Raspberry Pi-only
 raspi-utils-dt and raspi-utils-core dependencies. Their binaries on UNO Q
 only use libgpiod; this empty provider satisfies the package metadata
 without installing Raspberry Pi utilities.
EOF
chmod 0644 "$compat_dir/DEBIAN/control"
compat_deb="$WORK_DIR/${LAUNCHER_APPS_COMPAT_PACKAGE}_${LAUNCHER_APPS_COMPAT_VERSION}_all.deb"
dpkg-deb --build "$compat_dir" "$compat_deb" >/dev/null ||
    fail "failed to build raspi-utils compatibility provider"
dpkg -i "$compat_deb" ||
    fail "failed to install raspi-utils compatibility provider"

say "Refreshing apt package lists for CardputerZero app dependencies"
if ! DEBIAN_FRONTEND=noninteractive apt-get update; then
    fail "apt-get update failed while preparing CardputerZero app dependencies"
fi

# Camera and FactoryTest link libcamera0.8. Pair it with the matching
# libcamera-ipa from trixie-backports (the image has no libcamera-ipa); using
# the suite-qualified package avoids upgrading unrelated preinstalled
# packages and keeps the IPA ABI aligned with libcamera0.8.
say "Installing libcamera-ipa from trixie-backports for Camera/FactoryTest"
if ! DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends --no-upgrade \
    libcamera-ipa/trixie-backports; then
    fail "failed to install libcamera0.8/libcamera-ipa from trixie-backports"
fi

app_debs=()
for ((app_i = 0; app_i < APP_COUNT; app_i++)); do
    app_debs+=("$LAUNCHER_APPS_DIR/${APP_FILES[$app_i]}")
done
say "Installing CardputerZero apps ($APP_COUNT packages) with apt"
if ! DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    -o APT::Sandbox::User=root \
    -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold \
    "${app_debs[@]}"; then
    warn "CardputerZero app installation failed; collecting diagnostics"
    dpkg --audit || true
    apt-get check || true
    for ((app_i = 0; app_i < APP_COUNT; app_i++)); do
        dep_status="$(dpkg-query -W -f='${Status}' "${APP_PACKAGES[$app_i]}" 2>/dev/null || true)"
        say "app package ${APP_PACKAGES[$app_i]}: ${dep_status:-not installed}"
    done
    fail "failed to install CardputerZero app packages"
fi
apt-get clean >/dev/null 2>&1 || true

snapshot_installed_packages "$WORK_DIR/pkgs-after"
removed_pkgs="$(comm -23 <(cut -f1 "$WORK_DIR/pkgs-before") <(cut -f1 "$WORK_DIR/pkgs-after"))"
[ -z "$removed_pkgs" ] ||
    fail "app installation removed preinstalled packages: $(printf '%s' "$removed_pkgs" | tr '\n' ' ')"
join -t $'\t' "$WORK_DIR/pkgs-before" "$WORK_DIR/pkgs-after" >"$WORK_DIR/pkgs-joined"
unexpected_changes="$(awk -F'\t' '
    NR == FNR { allowed[$1] = 1; next }
    !($1 in allowed) && $2 != $3 { print $1 " " $2 " -> " $3 }
' "$WORK_DIR/apps-allowed" "$WORK_DIR/pkgs-joined")"
[ -z "$unexpected_changes" ] ||
    fail "app installation changed preinstalled package versions: $unexpected_changes"

for ((app_i = 0; app_i < APP_COUNT; app_i++)); do
    app_pkg="${APP_PACKAGES[$app_i]}"
    app_ver="${APP_VERSIONS[$app_i]}"
    app_bin="${APP_BINARIES[$app_i]}"
    app_desktop="${APP_DESKTOPS[$app_i]}"
    app_status="$(dpkg-query -W -f='${Status}' "$app_pkg" 2>/dev/null || true)"
    [ "$app_status" = "install ok installed" ] ||
        fail "$app_pkg is not installed/configured (status: ${app_status:-missing})"
    app_installed_ver="$(dpkg-query -W -f='${Version}' "$app_pkg" 2>/dev/null || true)"
    [ "$app_installed_ver" = "$app_ver" ] ||
        fail "$app_pkg version '$app_installed_ver' does not match expected '$app_ver'"
    [ -x "/$app_bin" ] ||
        fail "missing executable for $app_pkg: /$app_bin"
    [ -f "/$app_desktop" ] && [ ! -L "/$app_desktop" ] ||
        fail "missing regular desktop entry for $app_pkg: /$app_desktop"
    app_exec="$(grep -m1 '^Exec=' "/$app_desktop" || true)"
    case "$app_exec" in
        *"$app_bin"*) ;;
        *) fail "desktop entry for $app_pkg does not reference /$app_bin: ${app_exec:-missing Exec}" ;;
    esac
done

[ -x /usr/share/APPLaunch/bin/M5CardputerZero-APPLaunch ] &&
    [ -x /usr/share/APPLaunch/bin/LaunchWizard ] ||
    fail "applaunch files changed after installing CardputerZero apps"
APPLAUNCH_STATUS_AFTER_APPS="$(dpkg-query -W -f='${Status}' applaunch 2>/dev/null || true)"
[ "$APPLAUNCH_STATUS_AFTER_APPS" = "hold ok installed" ] ||
    fail "applaunch is no longer held after app install (status: ${APPLAUNCH_STATUS_AFTER_APPS:-missing})"
[ -z "$(dpkg --audit 2>/dev/null || true)" ] ||
    fail "dpkg audit reports an unfinished or broken package state after installing CardputerZero apps"
if ! DEBIAN_FRONTEND=noninteractive apt-get check >/dev/null 2>&1; then
    apt-get check || true
    fail "apt-get check reports broken dependencies after installing CardputerZero apps"
fi
say "CardputerZero apps installed: $APP_COUNT packages"

# --- Groups: Q wireless authorization and upstream device groups -----------

say "Configuring Q groups and $LAUNCHER_USER memberships"
for group in audio video input gpiod; do
    require_group "$group"
done
for group in audio video input gpiod; do
    add_user_to_group "$LAUNCHER_USER" "$group"
done
# The released apps carry Raspberry Pi group expectations:
#   - Cap-CC1101-NFC, Cap-CC1101-SubG-Chat and Cap-LoRa-1262-GPS ship sudoers
#     rules for %gpio (root for those three binaries only), so their `sudo -n`
#     desktop entries need a gpio group on UNO Q;
#   - FactoryTest's polkit rules grant Wi-Fi/power actions to factory-test
#     (or sudo/netdev/local-active) users, and its postinst leaves membership
#     to image provisioning.
# Both groups contain only the launcher user and grant no broader rights than
# the packages already request.
for group in gpio factory-test; do
    if ! getent group "$group" >/dev/null 2>&1; then
        groupadd --system "$group" || fail "failed to create system group: $group"
    fi
    require_group "$group"
    members="$(group_members "$group")"
    if [ -n "$members" ]; then
        while IFS= read -r member; do
            [ -n "$member" ] || continue
            [ "$member" = "$LAUNCHER_USER" ] ||
                fail "group $group has unexpected member '$member' (only $LAUNCHER_USER is allowed)"
        done < <(printf '%s\n' "$members" | tr ',' '\n')
    fi
    add_user_to_group "$LAUNCHER_USER" "$group"
done
for group in cpq-network cpq-rfkill; do
    if ! getent group "$group" >/dev/null 2>&1; then
        groupadd --system "$group" || fail "failed to create system group: $group"
    fi
    require_group "$group"
    members="$(group_members "$group")"
    if [ -n "$members" ]; then
        while IFS= read -r member; do
            [ -n "$member" ] || continue
            [ "$member" = "$LAUNCHER_USER" ] ||
                fail "group $group has unexpected member '$member' (only $LAUNCHER_USER is allowed)"
        done < <(printf '%s\n' "$members" | tr ',' '\n')
    fi
    add_user_to_group "$LAUNCHER_USER" "$group"
done
for group in audio video input gpiod gpio factory-test cpq-network cpq-rfkill; do
    user_in_group "$LAUNCHER_USER" "$group" ||
        fail "$LAUNCHER_USER is not a member of required group: $group"
done
say "$LAUNCHER_USER groups: $(id -nG "$LAUNCHER_USER")"

# --- Managed rules, tmpfiles and audio drop-in -----------------------------

say "Installing udev, polkit, tmpfiles and audio timeout files"
ensure_dir /etc/udev/rules.d 0755
install_managed_file "$HELPERS/files/10-cardputerzeroq-backlight.rules" \
    /etc/udev/rules.d/10-cardputerzeroq-backlight.rules 0644
install_managed_file "$HELPERS/files/99-cardputerq-rfkill.rules" \
    /etc/udev/rules.d/99-cardputerq-rfkill.rules 0644
ensure_dir /etc/polkit-1 0755
ensure_dir /etc/polkit-1/rules.d 0755
install_managed_file "$HELPERS/files/49-cpq-network.rules" \
    /etc/polkit-1/rules.d/49-cpq-network.rules 0644

if [ -f /etc/systemd/system/cpq-audio-gpio.service ] &&
    [ ! -L /etc/systemd/system/cpq-audio-gpio.service ]; then
    [ -x /usr/local/bin/cpq-audio-gpio.sh ] ||
        fail "missing executable: /usr/local/bin/cpq-audio-gpio.sh"
    audio_wants=/etc/systemd/system/multi-user.target.wants/cpq-audio-gpio.service
    [ -L "$audio_wants" ] ||
        fail "missing cpq-audio-gpio.service enable link: $audio_wants"
    [ "$(readlink "$audio_wants")" = "../cpq-audio-gpio.service" ] ||
        fail "$audio_wants points to $(readlink "$audio_wants"), expected ../cpq-audio-gpio.service"
    ensure_dir /etc/systemd/system 0755
    ensure_dir /etc/systemd/system/cpq-audio-gpio.service.d 0755
    install_managed_file "$HELPERS/files/40-cpq-timeout.conf" \
        /etc/systemd/system/cpq-audio-gpio.service.d/40-cpq-timeout.conf 0644
else
    if [ "$LAUNCHER_KIOSK" = yes ]; then
        fail "cpq-audio-gpio.service missing (stage 25-cardputerzeroq must install it)"
    fi
    warn "cpq-audio-gpio.service not installed; skipping TimeoutStartSec drop-in"
fi

# --- Per-user APPLaunch enable link ----------------------------------------

say "Repairing per-user APPLaunch.service enable link"
"$HELPERS/user-service-link.sh" apply --root / --user "$LAUNCHER_USER" ||
    fail "failed to repair per-user APPLaunch.service enable link"

# Never enable APPLaunch globally: only the launcher user's manager should
# start it (a global link would also start it in root or greeter sessions).
find /etc/systemd/user -type l -name 'APPLaunch.service' -delete 2>/dev/null || true
rm -f /etc/systemd/user/default.target.wants/APPLaunch.service

# Drop a stale system-level APPLaunch service/link (for example from an older
# manual kiosk install); this image runs the package's user unit for UID 1000.
find /etc/systemd/system -type l -name 'APPLaunch.service' -delete 2>/dev/null || true
rm -f /etc/systemd/system/APPLaunch.service

# --- Kiosk startup ----------------------------------------------------------

configure_default_target() {
    local vendor=/usr/lib/systemd/system/multi-user.target
    local link=/etc/systemd/system/default.target cur
    local resolved cur_ok=0

    if [ ! -f "$vendor" ]; then
        if [ -f /lib/systemd/system/multi-user.target ]; then
            vendor=/lib/systemd/system/multi-user.target
        else
            fail "multi-user.target unit not found"
        fi
    fi
    ensure_dir /etc/systemd/system 0755
    if [ -L "$link" ]; then
        cur="$(readlink "$link")"
        case "$cur" in
            multi-user.target | graphical.target)
                cur_ok=1
                ;;
            *)
                # Resolve relative targets lexically against /etc/systemd/system
                # (e.g. ../../../usr/lib/systemd/system/multi-user.target), and
                # reject wrong relative paths such as ../usr/lib/... or paths
                # pointing outside the vendor unit directory.
                resolved="$(root_lexical_target /etc/systemd/system/default.target "$cur" 2>/dev/null || true)"
                case "$resolved" in
                    /usr/lib/systemd/system/multi-user.target | \
                    /lib/systemd/system/multi-user.target | \
                    /usr/lib/systemd/system/graphical.target | \
                    /lib/systemd/system/graphical.target)
                        cur_ok=1
                        ;;
                esac
                ;;
        esac
        [ "$cur_ok" -eq 1 ] ||
            fail "refusing to overwrite unexpected /etc/systemd/system/default.target -> $cur"
        ln -sfn -- "$vendor" "$link" || fail "failed to update default.target"
    elif [ -e "$link" ] || [ -d "$link" ]; then
        fail "/etc/systemd/system/default.target exists but is not a symlink"
    else
        ln -s -- "$vendor" "$link" || fail "failed to create default.target"
    fi
    [ -L "$link" ] && [ "$(readlink "$link")" = "$vendor" ] ||
        fail "default.target does not point at $vendor"
    say "default.target -> $vendor"
}

apply_lightdm_state() {
    local out key val

    out="$("$HELPERS/lightdm-state.sh" apply --root / \
        --kiosk "$LAUNCHER_KIOSK" --mask "$LAUNCHER_MASK_LIGHTDM")" ||
        fail "LightDM state machine failed"
    LIGHTDM_STATE=""
    LIGHTDM_PREMASKED=""
    while IFS='=' read -r key val; do
        case "$key" in
            LIGHTDM_STATE) LIGHTDM_STATE="$val" ;;
            LIGHTDM_PREMASKED) LIGHTDM_PREMASKED="$val" ;;
        esac
    done <<<"$out"
    case "$LIGHTDM_STATE" in
        disabled | masked | absent | unchanged) ;;
        *) fail "unexpected LIGHTDM_STATE: '${LIGHTDM_STATE:-empty}'" ;;
    esac
    case "$LIGHTDM_PREMASKED" in
        yes | no) ;;
        *) fail "unexpected LIGHTDM_PREMASKED: '${LIGHTDM_PREMASKED:-empty}'" ;;
    esac
    if [ "$LAUNCHER_KIOSK" = no ] && [ "$LIGHTDM_STATE" != unchanged ]; then
        fail "LAUNCHER_KIOSK=no must leave LightDM unchanged (got $LIGHTDM_STATE)"
    fi
    if [ "$LAUNCHER_KIOSK" = yes ] && [ "$LIGHTDM_STATE" = unchanged ]; then
        fail "LAUNCHER_KIOSK=yes must apply LightDM policy (got unchanged)"
    fi
    say "LightDM state: $LIGHTDM_STATE (premasked=$LIGHTDM_PREMASKED)"
}

if [ "$LAUNCHER_KIOSK" = yes ]; then
    say "Enabling APPLaunch for $LAUNCHER_USER and disabling the desktop"
    ensure_dir /var/lib/systemd/linger 0755
    LINGER_FILE="/var/lib/systemd/linger/$LAUNCHER_USER"
    if [ -L "$LINGER_FILE" ] || [ -d "$LINGER_FILE" ]; then
        fail "unexpected linger path: $LINGER_FILE"
    fi
    install -m 0644 -o 0 -g 0 /dev/null "$LINGER_FILE" ||
        fail "failed to create linger file: $LINGER_FILE"

    # Start the user manager only after local filesystems (including the
    # separate /home/arduino partition) and the audio GPIO service are ready.
    ensure_dir /etc/systemd/system 0755
    ensure_dir /etc/systemd/system/user@1000.service.d 0755
    {
        printf '[Unit]\n'
        printf 'After=local-fs.target\n'
        printf 'After=cpq-audio-gpio.service\n'
        printf 'After=cardputerq-console-gui.service\n'
        printf 'Wants=cpq-audio-gpio.service\n'
        printf 'Wants=cardputerq-console-gui.service\n'
    } >"$WORK_DIR/10-cardputerzeroq.conf"
    install_managed_file "$WORK_DIR/10-cardputerzeroq.conf" \
        /etc/systemd/system/user@1000.service.d/10-cardputerzeroq.conf 0644

    configure_default_target
else
    say "LAUNCHER_KIOSK=no: leaving default.target, linger and user manager ordering unchanged"
fi

# The LightDM helper also records state=unchanged for kiosk=no; run it for
# both modes so the buildinfo state always reflects the actual image policy.
apply_lightdm_state

# --- LaunchWizard first-boot flow (CardputerQ) ------------------------------

setup_launchwizard_firstboot() {
    local passwd_status="" ps_state="" chage_out="" last_line="" shadow_entry=""
    local s_name="" s_hash="" s_last="" s_min="" s_max="" s_warn=""
    local s_inact="" s_expire="" owner="" mode="" extra_lw="" p=""
    local marker="" stale="" pi_artifact=""
    local cg_unit="" cg_link="" cg_extra="" app_user_unit="" app_dev_dropin=""

    [ "$LAUNCHER_USER" = "arduino" ] ||
        fail "CardputerQ LaunchWizard first-boot flow requires LAUNCHER_USER=arduino, got: $LAUNCHER_USER"
    [ "$LAUNCHER_DEFAULT_PASSWORD" = "arduino" ] ||
        fail "CardputerQ LaunchWizard first-boot flow requires LAUNCHER_DEFAULT_PASSWORD=arduino, got: ${LAUNCHER_DEFAULT_PASSWORD:-empty}"
    [ -x /usr/share/APPLaunch/bin/LaunchWizard ] ||
        fail "missing executable: /usr/share/APPLaunch/bin/LaunchWizard"
    [ -f "$HELPERS/files/LaunchWizard.service" ] ||
        fail "missing staged unit: $HELPERS/files/LaunchWizard.service"

    # Factory credentials: LaunchWizard's CardputerQ detection only treats the
    # fixed arduino account with password arduino as an unconfigured device; the
    # wizard then lets the user set a new password for that account.
    say "Configuring LaunchWizard first-boot factory credentials for $LAUNCHER_USER"
    if ! printf '%s:%s\n' "$LAUNCHER_USER" "$LAUNCHER_DEFAULT_PASSWORD" |
        chpasswd -c SHA512; then
        fail "chpasswd failed for $LAUNCHER_USER"
    fi
    # The upstream rootfs ships sp_lstchg=0, which makes user@1000 PAM fail with
    # "expired password for user arduino (root enforced)". chpasswd's default
    # last-change day is the build date, which can be later than the device's
    # first-boot clock; pin it to day 1 (1970-01-02) and clear the aging limits
    # so the account is never expired or forced to change before the wizard.
    chage -d 1 -M 99999 -I -1 -E -1 "$LAUNCHER_USER" ||
        fail "chage normalization failed for $LAUNCHER_USER"

    passwd_status="$(passwd -S "$LAUNCHER_USER" 2>&1)" ||
        fail "passwd -S failed for $LAUNCHER_USER: $passwd_status"
    read -r _ ps_state _ <<<"$passwd_status" || true
    [ "$ps_state" = "P" ] ||
        fail "passwd -S $LAUNCHER_USER does not report a usable password (P): $passwd_status"

    chage_out="$(chage -l "$LAUNCHER_USER" 2>&1)" ||
        fail "chage -l failed for $LAUNCHER_USER: $chage_out"
    if grep -Eiq 'must be changed' <<<"$chage_out"; then
        fail "chage -l reports the password must be changed for $LAUNCHER_USER: $chage_out"
    fi
    last_line="$(grep -m1 -Ei '^Last password change' <<<"$chage_out" || true)"
    [ -n "$last_line" ] ||
        fail "chage -l did not report a last password change for $LAUNCHER_USER: $chage_out"
    case "$last_line" in
        *never*) fail "chage -l reports no last password change for $LAUNCHER_USER: $last_line" ;;
    esac

    if [ ! -f /etc/shadow ] || [ -L /etc/shadow ]; then
        fail "missing regular /etc/shadow"
    fi
    shadow_entry="$(awk -F: -v u="$LAUNCHER_USER" '$1 == u { print; exit }' /etc/shadow)" ||
        fail "failed to read /etc/shadow"
    [ -n "$shadow_entry" ] || fail "no /etc/shadow entry for $LAUNCHER_USER"
    IFS=: read -r s_name s_hash s_last s_min s_max s_warn s_inact s_expire <<<"$shadow_entry" ||
        true
    case "$s_hash" in
        '$'*) ;;
        *) fail "shadow hash for $LAUNCHER_USER is not a usable crypt hash" ;;
    esac
    case "$s_last" in
        '' | *[!0-9]*) fail "shadow last-change field for $LAUNCHER_USER is not numeric: '$s_last'" ;;
    esac
    [ "$s_last" -gt 0 ] ||
        fail "shadow last-change field for $LAUNCHER_USER is $s_last; expected > 0 (must not force a password change)"
    case "$s_max" in
        '' | *[!0-9]*) fail "shadow max-days field for $LAUNCHER_USER is not numeric: '$s_max'" ;;
    esac
    [ "$s_max" -gt 0 ] ||
        fail "shadow max-days field for $LAUNCHER_USER is $s_max; expected a positive value"
    case "$s_inact" in
        '' | -1) ;;
        *) fail "shadow inactive field for $LAUNCHER_USER is '$s_inact'; expected empty or -1" ;;
    esac
    case "$s_expire" in
        '' | -1) ;;
        *) fail "shadow expire field for $LAUNCHER_USER is '$s_expire'; expected empty or -1" ;;
    esac
    say "LaunchWizard first-boot flow: ${LAUNCHER_USER} factory credentials installed (${LAUNCHER_USER}/${LAUNCHER_DEFAULT_PASSWORD})"

    # Restore the pre-OOBE CardputerQ console startup method: switch to VT9 and
    # set KD_GRAPHICS before the user manager / LaunchWizard / APPLaunch draw.
    # This is the same chvt 9 + KDSETMODE(0x4B3A, KD_GRAPHICS) pair the old Q
    # APPLaunch system unit ran, and it keeps the kernel VT keyboard handler and
    # fbcon cursor/terminal away from the panel while evdev still receives keys.
    say "Installing CardputerQ graphical console setup (VT9 + KD_GRAPHICS)"
    [ -x /usr/bin/chvt ] || fail "missing executable: /usr/bin/chvt"
    [ -x /usr/bin/python3 ] || fail "missing executable: /usr/bin/python3"
    cg_unit=/usr/lib/systemd/system/cardputerq-console-gui.service
    cg_link=/etc/systemd/system/multi-user.target.wants/cardputerq-console-gui.service
    [ -f "$HELPERS/files/cardputerq-console-gui.service" ] ||
        fail "missing staged unit: $HELPERS/files/cardputerq-console-gui.service"
    if [ -e /etc/systemd/system/cardputerq-console-gui.service ] ||
        [ -L /etc/systemd/system/cardputerq-console-gui.service ]; then
        fail "unexpected /etc/systemd/system/cardputerq-console-gui.service override or mask"
    fi
    cg_extra="$(find /etc/systemd/system /run/systemd/system /usr/local/lib/systemd/system \
        -mindepth 1 -maxdepth 2 -name 'cardputerq-console-gui.service' -print 2>/dev/null |
        while IFS= read -r p; do
            [ "$p" = "$cg_link" ] || printf '%s\n' "$p"
        done || true)"
    [ -z "$cg_extra" ] ||
        fail "unexpected cardputerq-console-gui.service override/link: $cg_extra"
    if [ ! -L /lib ] &&
        { [ -e /lib/systemd/system/cardputerq-console-gui.service ] ||
            [ -L /lib/systemd/system/cardputerq-console-gui.service ]; }; then
        fail "unexpected duplicate cardputerq-console-gui.service under /lib/systemd/system"
    fi
    ensure_dir /usr/lib/systemd/system 0755
    install_managed_file "$HELPERS/files/cardputerq-console-gui.service" "$cg_unit" 0644
    [ "$(stat -c '%u:%g' "$cg_unit" 2>/dev/null || true)" = "0:0" ] &&
        [ "$(stat -c '%a' "$cg_unit" 2>/dev/null || true)" = "644" ] ||
        fail "unexpected cardputerq-console-gui.service owner/mode after install"
    ensure_dir /etc/systemd/system 0755
    ensure_dir /etc/systemd/system/multi-user.target.wants 0755
    if [ -L "$cg_link" ]; then
        [ "$(readlink "$cg_link")" = "$cg_unit" ] ||
            fail "$cg_link points to $(readlink "$cg_link"), expected $cg_unit"
    elif [ -e "$cg_link" ]; then
        fail "$cg_link exists but is not a symlink"
    else
        ln -s -- "$cg_unit" "$cg_link" ||
            fail "failed to enable cardputerq-console-gui.service"
    fi
    [ -L "$cg_link" ] && [ "$(readlink "$cg_link")" = "$cg_unit" ] ||
        fail "cardputerq-console-gui.service enable link is missing or wrong"
    [ "$(readlink -f "$cg_link" 2>/dev/null || true)" = "$cg_unit" ] ||
        fail "cardputerq-console-gui.service enable link does not resolve to $cg_unit"
    [ ! -e /etc/systemd/system/cardputerq-console-gui.service ] &&
        [ ! -L /etc/systemd/system/cardputerq-console-gui.service ] ||
        fail "cardputerq-console-gui.service must not be masked or overridden"

    # Old Q APPLaunch startup exported the panel and keyboard nodes. Keep the
    # same environment on the Q user APPLaunch service (the launcher otherwise
    # auto-detects, but the old proven unit set both explicitly).
    app_user_unit=/usr/lib/systemd/user/APPLaunch.service
    [ -f "$app_user_unit" ] && [ ! -L "$app_user_unit" ] ||
        fail "missing regular APPLaunch user unit before device drop-in: $app_user_unit"
    ensure_dir /usr/lib/systemd/user/APPLaunch.service.d 0755
    app_dev_dropin=/usr/lib/systemd/user/APPLaunch.service.d/10-cardputerq-device.conf
    [ ! -L "$app_dev_dropin" ] ||
        fail "refusing symlinked APPLaunch device drop-in: $app_dev_dropin"
    {
        printf '[Service]\n'
        printf 'Environment=LV_LINUX_FBDEV_DEVICE=/dev/fb0\n'
        printf 'Environment=LV_LINUX_KEYBOARD_DEVICE=%s\n' "$KEYBOARD_GUIDE_DEVICE"
    } >"$WORK_DIR/10-cardputerq-device.conf"
    install_managed_file "$WORK_DIR/10-cardputerq-device.conf" "$app_dev_dropin" 0644
    grep -Fq "Environment=LV_LINUX_FBDEV_DEVICE=/dev/fb0" "$app_dev_dropin" ||
        fail "APPLaunch device drop-in missing fbdev environment"
    grep -Fq "Environment=LV_LINUX_KEYBOARD_DEVICE=$KEYBOARD_GUIDE_DEVICE" "$app_dev_dropin" ||
        fail "APPLaunch device drop-in missing keyboard environment"
    say "Graphical console setup installed (VT9 + KD_GRAPHICS; APPLaunch fb0/TCA8418 env)"

    # Q-specific unit: no Plymouth/LightDM on UNO Q. It runs after user@1000 so
    # LaunchWizard can stop the user APPLaunch before drawing and hand the
    # display back on completion. Never mask the unit.
    say "Installing LaunchWizard.service"
    if [ -e /etc/systemd/system/LaunchWizard.service ] ||
        [ -L /etc/systemd/system/LaunchWizard.service ]; then
        fail "unexpected /etc/systemd/system/LaunchWizard.service override or mask"
    fi
    extra_lw="$(find /etc/systemd/system /run/systemd/system /usr/local/lib/systemd/system \
        -mindepth 1 -maxdepth 2 -name 'LaunchWizard.service' -print 2>/dev/null |
        while IFS= read -r p; do
            [ "$p" = "$LW_WANTS_LINK" ] || printf '%s\n' "$p"
        done || true)"
    [ -z "$extra_lw" ] || fail "unexpected LaunchWizard.service override/link: $extra_lw"
    if [ ! -L /lib ] &&
        { [ -e /lib/systemd/system/LaunchWizard.service ] ||
            [ -L /lib/systemd/system/LaunchWizard.service ]; }; then
        fail "unexpected duplicate LaunchWizard.service under /lib/systemd/system"
    fi
    ensure_dir /usr/lib/systemd/system 0755
    install_managed_file "$HELPERS/files/LaunchWizard.service" "$LW_UNIT" 0644
    [ "$(stat -c '%u:%g' "$LW_UNIT" 2>/dev/null || true)" = "0:0" ] &&
        [ "$(stat -c '%a' "$LW_UNIT" 2>/dev/null || true)" = "644" ] ||
        fail "unexpected LaunchWizard.service owner/mode after install"

    ensure_dir /etc/systemd/system 0755
    ensure_dir /etc/systemd/system/multi-user.target.wants 0755
    if [ -L "$LW_WANTS_LINK" ]; then
        [ "$(readlink "$LW_WANTS_LINK")" = "$LW_UNIT" ] ||
            fail "$LW_WANTS_LINK points to $(readlink "$LW_WANTS_LINK"), expected $LW_UNIT"
    elif [ -e "$LW_WANTS_LINK" ]; then
        fail "$LW_WANTS_LINK exists but is not a symlink"
    else
        ln -s -- "$LW_UNIT" "$LW_WANTS_LINK" || fail "failed to enable LaunchWizard.service"
    fi
    [ -L "$LW_WANTS_LINK" ] && [ "$(readlink "$LW_WANTS_LINK")" = "$LW_UNIT" ] ||
        fail "LaunchWizard.service enable link is missing or wrong"
    [ "$(readlink -f "$LW_WANTS_LINK" 2>/dev/null || true)" = "$LW_UNIT" ] ||
        fail "LaunchWizard.service enable link does not resolve to $LW_UNIT"
    [ ! -e /etc/systemd/system/LaunchWizard.service ] &&
        [ ! -L /etc/systemd/system/LaunchWizard.service ] ||
        fail "LaunchWizard.service must not be masked or overridden in /etc/systemd/system"

    # First-boot state markers: LaunchWizard runs OOBE and the one-shot keyboard
    # guide (which it consumes on success). Remove stale expansion/migration
    # journals so the Q image never expands the partition or runs Zero's
    # account migration, and never install Raspberry Pi OOBE markers.
    say "Writing LaunchWizard first-boot markers"
    if [ -L "$LW_STATE_DIR" ]; then
        fail "refusing symlinked LaunchWizard state directory: $LW_STATE_DIR"
    fi
    if [ -e "$LW_STATE_DIR" ] && [ ! -d "$LW_STATE_DIR" ]; then
        fail "$LW_STATE_DIR exists but is not a directory"
    fi
    install -d -m 0700 -o 0 -g 0 -- "$LW_STATE_DIR" ||
        fail "failed to create $LW_STATE_DIR"
    chown 0:0 -- "$LW_STATE_DIR" || fail "failed to chown $LW_STATE_DIR"
    chmod 0700 -- "$LW_STATE_DIR" || fail "failed to chmod $LW_STATE_DIR"
    [ "$(stat -c '%u:%g' "$LW_STATE_DIR" 2>/dev/null || true)" = "0:0" ] &&
        [ "$(stat -c '%a' "$LW_STATE_DIR" 2>/dev/null || true)" = "700" ] ||
        fail "unexpected ownership/mode for $LW_STATE_DIR: $(stat -c '%u:%g %a' "$LW_STATE_DIR" 2>/dev/null || true)"
    for marker in run-oobe run-keyboard-guide; do
        p="$LW_STATE_DIR/$marker"
        if [ -L "$p" ]; then
            fail "refusing symlinked LaunchWizard marker: $p"
        fi
        if [ -e "$p" ] && [ ! -f "$p" ]; then
            fail "LaunchWizard marker is not a regular file: $p"
        fi
        install -m 0600 -o 0 -g 0 /dev/null "$p" ||
            fail "failed to write LaunchWizard marker: $p"
        [ -f "$p" ] && [ ! -L "$p" ] ||
            fail "LaunchWizard marker is not a regular file: $p"
        [ "$(stat -c '%u:%g' "$p" 2>/dev/null || true)" = "0:0" ] &&
            [ "$(stat -c '%a' "$p" 2>/dev/null || true)" = "600" ] ||
            fail "LaunchWizard marker $p has owner/mode $(stat -c '%u:%g %a' "$p" 2>/dev/null || true), expected 0:0 600"
    done
    for stale in rootfs-expansion-attempted account-migration.state; do
        p="$LW_STATE_DIR/$stale"
        if [ -d "$p" ] && [ ! -L "$p" ]; then
            fail "unexpected directory at LaunchWizard state path: $p"
        fi
        rm -f -- "$p" || fail "failed to remove stale LaunchWizard state: $p"
        [ ! -e "$p" ] && [ ! -L "$p" ] ||
            fail "stale LaunchWizard state remains: $p"
    done

    # Raspberry Pi OOBE artifacts must not exist on UNO Q (LaunchWizard's Q
    # flow skips piwiz/userconfig/LightDM autologin/raspi-config).
    for pi_artifact in \
        /etc/xdg/autostart/piwiz.desktop \
        /etc/lightdm/lightdm.conf.d/99-cardputerzero-firstboot.conf \
        /etc/lightdm/lightdm.conf.d/50-launchwizard-autologin.conf \
        /usr/lib/systemd/system/userconfig.service \
        /usr/lib/userconf-pi/userconf \
        /usr/bin/piwiz \
        /usr/sbin/piwiz; do
        if [ -e "$pi_artifact" ] || [ -L "$pi_artifact" ]; then
            fail "unexpected Raspberry Pi OOBE artifact on UNO Q: $pi_artifact"
        fi
    done

    say "LaunchWizard first-boot flow installed"
}

if [ "$LAUNCHER_KIOSK" = yes ]; then
    setup_launchwizard_firstboot
else
    say "LAUNCHER_KIOSK=no: skipping LaunchWizard first-boot flow setup"
fi

# Re-check the normalized top-level ownership after package/postinst work.
for top in / /etc /usr; do
    owner="$(stat -c '%u:%g' -- "$top" 2>/dev/null || true)"
    [ "$owner" = "0:0" ] ||
        fail "$top is owned by ${owner:-unknown} after installation, expected 0:0"
done

# --- Provenance -------------------------------------------------------------

say "Recording launcher, LightDM, platform and ADB provenance in /etc/buildinfo"
BUILDINFO_TMP="$WORK_DIR/buildinfo"
buildinfo_compose /etc/buildinfo \
    "$BUILDINFO_LAUNCHER_RUNTIME_DROP" \
    "LAUNCHER_PLATFORM=cardputerq" \
    "LAUNCHER_LIGHTDM_STATE=$LIGHTDM_STATE" \
    "LAUNCHER_LIGHTDM_PREMASKED=$LIGHTDM_PREMASKED" \
    "LAUNCHER_ADBD_BEFORE=$ADBD_BEFORE" \
    "LAUNCHER_ADBD_AFTER=$ADBD_AFTER" \
    "LAUNCHER_ADB_KEYS_BEFORE=$ADB_KEYS_BEFORE" \
    "LAUNCHER_ADB_KEYS_AFTER=$ADB_KEYS_AFTER" >"$BUILDINFO_TMP" ||
    fail "failed to compose /etc/buildinfo"
install -m 0644 -o 0 -g 0 -- "$BUILDINFO_TMP" /etc/buildinfo ||
    fail "failed to install /etc/buildinfo"

say "APPLaunch installed; user=$LAUNCHER_USER home=$APP_HOME kiosk=$LAUNCHER_KIOSK mask=$LAUNCHER_MASK_LIGHTDM lightdm=$LIGHTDM_STATE platform=cardputerq"
