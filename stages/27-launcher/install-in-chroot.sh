#!/usr/bin/env bash
#
# Runs inside the UNO Q image chroot from 27-launcher/run.sh as root.
#
# Installs the APPLaunch .deb, preserves Arduino's ADB configuration, writes
# the CardputerQ platform marker before dpkg so the package skips Raspberry Pi
# migration logic, and configures the persistent Q runtime:
#   - user/group access for Wi-Fi, rfkill, audio/video/input and gpiod,
#   - LightDM disable + optional persistent mask, multi-user.target and linger,
#   - per-user APPLaunch.service enable link on the mounted home partition,
#   - cpq-audio-gpio.service TimeoutStartSec drop-in and user@1000 ordering,
#   - first-release update lock (apt-mark hold applaunch; mask the applaunch
#     self-updater unit), leaving normal system security updates alone.
#
# Environment (set by run.sh):
#   LAUNCHER_PACKAGE      path of the .deb inside the chroot staging dir
#   LAUNCHER_HELPERS_DIR  private staging dir with helper scripts and files/
#   LAUNCHER_USER         launcher user (UID 1000)
#   LAUNCHER_UID          expected UID (1000)
#   LAUNCHER_KIOSK        "yes" to take over the display, "no" to keep LightDM
#   LAUNCHER_MASK_LIGHTDM "yes"/"no", effective only with LAUNCHER_KIOSK=yes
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
LAUNCHER_KIOSK="${LAUNCHER_KIOSK:-yes}"
LAUNCHER_MASK_LIGHTDM="${LAUNCHER_MASK_LIGHTDM:-yes}"
SERVICE_FILE="/usr/lib/systemd/user/APPLaunch.service"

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
[ -n "$LAUNCHER_HELPERS_DIR" ] && [ -d "$LAUNCHER_HELPERS_DIR" ] ||
    fail "LAUNCHER_HELPERS_DIR not found: ${LAUNCHER_HELPERS_DIR:-empty}"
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
    files/40-cpq-timeout.conf; do
    [ -f "$HELPERS/$rel" ] || fail "missing staged helper/file: $HELPERS/$rel"
done

# shellcheck source=/dev/null
source "$HELPERS/buildinfo.sh"
# shellcheck source=/dev/null
source "$HELPERS/rootpath.sh"

for cmd in getent groupadd usermod id install dpkg dpkg-deb dpkg-query apt-mark \
    systemctl sha256sum stat readlink find awk sed grep tr cut cp rm mv mktemp; do
    command -v "$cmd" >/dev/null 2>&1 || fail "required command not found: $cmd"
done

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

# --- Groups: Q wireless authorization and upstream device groups -----------

say "Configuring Q groups and $LAUNCHER_USER memberships"
for group in audio video input gpiod; do
    require_group "$group"
done
for group in audio video input gpiod; do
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
for group in audio video input gpiod cpq-network cpq-rfkill; do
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
        printf 'Wants=cpq-audio-gpio.service\n'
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
