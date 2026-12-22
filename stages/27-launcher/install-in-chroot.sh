#!/usr/bin/env bash
#
# Runs inside the UNO Q image chroot from 27-launcher/run.sh as root.
#
# Installs the APPLaunch .deb, preserves the Arduino ADB configuration, and
# enables the launcher as a per-user systemd service for UID 1000. In kiosk
# mode it also enables linger, disables LightDM and selects
# multi-user.target so the launcher owns the panel.
#
# Environment:
#   LAUNCHER_PACKAGE  path of the .deb inside the chroot
#   LAUNCHER_USER     launcher user (UID 1000)
#   LAUNCHER_UID      expected UID (1000)
#   LAUNCHER_KIOSK    "yes" to take over the display, "no" to keep LightDM
#
set -euo pipefail

say() { printf '[launcher-chroot] %s\n' "$*"; }
fail() { printf '[launcher-chroot] ERROR: %s\n' "$*" >&2; exit 1; }

LAUNCHER_PACKAGE="${LAUNCHER_PACKAGE:-}"
LAUNCHER_USER="${LAUNCHER_USER:-arduino}"
LAUNCHER_UID="${LAUNCHER_UID:-1000}"
LAUNCHER_KIOSK="${LAUNCHER_KIOSK:-yes}"

[ -n "$LAUNCHER_PACKAGE" ] && [ -f "$LAUNCHER_PACKAGE" ] ||
    fail "launcher package not found: $LAUNCHER_PACKAGE"
case "$LAUNCHER_KIOSK" in
    yes | no) ;;
    *) fail "LAUNCHER_KIOSK must be yes or no, got: $LAUNCHER_KIOSK" ;;
esac

USER_LINE="$(getent passwd "$LAUNCHER_USER" || true)"
[ -n "$USER_LINE" ] || fail "launcher user not found in passwd: $LAUNCHER_USER"
IFS=: read -r _ _ APP_UID APP_GID _ APP_HOME _ <<<"$USER_LINE"
[ "$APP_UID" = "$LAUNCHER_UID" ] ||
    fail "$LAUNCHER_USER has UID $APP_UID, expected $LAUNCHER_UID (the package targets UID 1000)"
[ -n "$APP_HOME" ] && [ -d "$APP_HOME" ] || fail "launcher home missing: $APP_HOME"

# --- ADB preservation helpers ----------------------------------------------

# UNO Q uses Arduino's adbd stack; the applaunch postinst runs CardputerZero's
# cardputer-adb migrate helper which can touch /adb_keys and enable
# cardputer-adb-hotplug.service. Guard both states around dpkg -i and restore
# them on every exit (including a failed package install).
ADB_GUARD=/tmp/unoq-adb-guard

adbd_state() {
    if command -v systemctl >/dev/null 2>&1; then
        systemctl is-enabled adbd.service 2>/dev/null || true
    fi
}

adb_keys_state() {
    if [ -e /adb_keys ] || [ -L /adb_keys ]; then
        printf 'present\n'
    else
        printf 'absent\n'
    fi
}

restore_adb_state() {
    local rc=0
    if [ -f "$ADB_GUARD/existed" ] &&
       [ ! -e "$ADB_GUARD/adb_keys" ] && [ ! -L "$ADB_GUARD/adb_keys" ]; then
        # Never delete /adb_keys without the recorded backup to put back.
        return 1
    fi
    rm -rf /adb_keys 2>/dev/null || rc=1
    if [ -f "$ADB_GUARD/existed" ]; then
        cp -a "$ADB_GUARD/adb_keys" /adb_keys 2>/dev/null || rc=1
    fi
    if command -v systemctl >/dev/null 2>&1; then
        systemctl disable cardputer-adb-hotplug.service >/dev/null 2>&1 || true
    fi
    rm -f /etc/systemd/system/cardputer-adb-hotplug.service \
        /etc/systemd/system/multi-user.target.wants/cardputer-adb-hotplug.service \
        2>/dev/null || rc=1
    if [ "$rc" -eq 0 ]; then
        rm -rf "$ADB_GUARD" 2>/dev/null || rc=1
    fi
    return "$rc"
}

# A failed earlier run can leave the backup behind; recover it before making a
# fresh copy so the original state is never overwritten by a mutated one.
if [ -d "$ADB_GUARD" ]; then
    if [ -f "$ADB_GUARD/existed" ] || [ -f "$ADB_GUARD/absent" ]; then
        say "Recovering ADB state from an interrupted earlier run"
        restore_adb_state || fail "failed to recover ADB state from $ADB_GUARD"
    else
        # Incomplete backup (the original was never modified); discard it.
        rm -rf "$ADB_GUARD"
    fi
fi

ADBD_BEFORE="$(adbd_state)"
ADBD_BEFORE="${ADBD_BEFORE:-unknown}"
ADB_KEYS_BEFORE="$(adb_keys_state)"
install -d -m 0700 "$ADB_GUARD"
if [ -e /adb_keys ] || [ -L /adb_keys ]; then
    cp -a /adb_keys "$ADB_GUARD/adb_keys"
    : >"$ADB_GUARD/existed"
else
    : >"$ADB_GUARD/absent"
fi

# --- Dependencies -----------------------------------------------------------

XDG_STATUS="$(dpkg-query -W -f='${Status}' xdg-user-dirs 2>/dev/null || true)"
if [ "$XDG_STATUS" != "install ok installed" ]; then
    say "Installing missing dependency: xdg-user-dirs"
    apt-get update
    apt-get install -y --no-install-recommends xdg-user-dirs
fi

# --- Install the package ----------------------------------------------------

say "Installing $(dpkg-deb -f "$LAUNCHER_PACKAGE" Package) $(dpkg-deb -f "$LAUNCHER_PACKAGE" Version)"
trap 'rc=$?; restore_adb_state || true; exit "$rc"' EXIT
dpkg -i "$LAUNCHER_PACKAGE"
restore_adb_state || fail "failed to restore ADB state after installing applaunch"
trap - EXIT

ADBD_AFTER="$(adbd_state)"
ADBD_AFTER="${ADBD_AFTER:-unknown}"
ADB_KEYS_AFTER="$(adb_keys_state)"
[ "$ADBD_BEFORE" = "$ADBD_AFTER" ] ||
    fail "adbd.service state changed from '$ADBD_BEFORE' to '$ADBD_AFTER'"
[ "$ADB_KEYS_BEFORE" = "$ADB_KEYS_AFTER" ] ||
    fail "/adb_keys state changed from '$ADB_KEYS_BEFORE' to '$ADB_KEYS_AFTER'"

if [ -n "$(dpkg --audit 2>/dev/null || true)" ]; then
    fail "dpkg audit reports an unfinished package state after installing applaunch"
fi
APPLAUNCH_STATUS="$(dpkg-query -W -f='${Status}' applaunch 2>/dev/null || true)"
if [ "$APPLAUNCH_STATUS" != "install ok installed" ]; then
    fail "applaunch package is not installed/configured"
fi

install -d -m 0700 /var/cache/APPLaunch/updates
install -m 0600 "$LAUNCHER_PACKAGE" /var/cache/APPLaunch/updates/installed.deb
rm -f "$LAUNCHER_PACKAGE"

[ -x /usr/share/APPLaunch/bin/M5CardputerZero-APPLaunch ] ||
    fail "missing executable: /usr/share/APPLaunch/bin/M5CardputerZero-APPLaunch"
[ -x /usr/share/APPLaunch/bin/LaunchWizard ] ||
    fail "missing executable: /usr/share/APPLaunch/bin/LaunchWizard"
[ -f /usr/lib/systemd/user/APPLaunch.service ] ||
    fail "missing user unit: /usr/lib/systemd/user/APPLaunch.service"

# Keep Arduino's adbd as-is; do not ship CardputerZero's USB-gadget hotplug
# monitor/unit on UNO Q.
if command -v systemctl >/dev/null 2>&1; then
    systemctl disable cardputer-adb-hotplug.service >/dev/null 2>&1 || true
fi
rm -f /etc/systemd/system/cardputer-adb-hotplug.service \
    /etc/systemd/system/multi-user.target.wants/cardputer-adb-hotplug.service

# --- Per-user enablement ----------------------------------------------------

# The deb postinst enables APPLaunch.service offline for UID 1000 through
# /home/<user>/.config/systemd/user/default.target.wants. The stage mounts the
# real home partition there, so that link survives; repair it if the chroot
# lacked runuser or the link target is wrong.
SERVICE_FILE="/usr/lib/systemd/user/APPLaunch.service"
WANTS_DIR="$APP_HOME/.config/systemd/user/default.target.wants"
WANTS_LINK="$WANTS_DIR/APPLaunch.service"
if [ ! -L "$WANTS_LINK" ] || [ "$(readlink "$WANTS_LINK")" != "$SERVICE_FILE" ]; then
    install -d -m 0755 -o "$APP_UID" -g "$APP_GID" \
        "$APP_HOME/.config" \
        "$APP_HOME/.config/systemd" \
        "$APP_HOME/.config/systemd/user" \
        "$WANTS_DIR"
    ln -sfn "$SERVICE_FILE" "$WANTS_LINK"
    chown -h "$APP_UID:$APP_GID" "$WANTS_LINK"
fi

# Never enable APPLaunch globally: only the launcher user's manager should
# start it (a global link would also start it in root or greeter sessions).
find /etc/systemd/user -type l -name 'APPLaunch.service' -delete 2>/dev/null || true
rm -f /etc/systemd/user/default.target.wants/APPLaunch.service

# Drop a stale system-level APPLaunch service/link (for example from an older
# manual kiosk install); this image runs the package's user unit for UID 1000.
find /etc/systemd/system -type l -name 'APPLaunch.service' -delete 2>/dev/null || true
rm -f /etc/systemd/system/APPLaunch.service

if [ "$LAUNCHER_KIOSK" = "yes" ]; then
    say "Enabling APPLaunch for $LAUNCHER_USER and disabling the desktop"
    install -d -m 0755 /var/lib/systemd/linger
    : >"/var/lib/systemd/linger/$LAUNCHER_USER"
    chmod 0644 "/var/lib/systemd/linger/$LAUNCHER_USER"

    # The launcher opens the panel framebuffer directly; stop LightDM so X
    # does not take over the DRM device. The unit stays installed and can be
    # re-enabled manually (systemctl enable lightdm; systemctl set-default
    # graphical.target).
    if [ -L /etc/systemd/system/display-manager.service ]; then
        display_manager="$(readlink /etc/systemd/system/display-manager.service)"
        case "$display_manager" in
            *lightdm.service) rm -f /etc/systemd/system/display-manager.service ;;
            *) say "Keeping non-LightDM display manager link: $display_manager" ;;
        esac
    fi
    find /etc/systemd/system -maxdepth 2 -type l -name 'lightdm.service' -delete 2>/dev/null || true

    if [ -e /usr/lib/systemd/system/multi-user.target ]; then
        install -d -m 0755 /etc/systemd/system
        ln -sfn /usr/lib/systemd/system/multi-user.target /etc/systemd/system/default.target
    else
        fail "multi-user.target unit not found"
    fi

    # Start the user manager only after local filesystems (including the
    # separate /home/arduino partition) and the audio GPIO service are ready.
    install -d -m 0755 /etc/systemd/system/user@1000.service.d
    {
        printf '[Unit]\n'
        printf 'After=local-fs.target\n'
        if [ -e /etc/systemd/system/cpq-audio-gpio.service ]; then
            printf 'After=cpq-audio-gpio.service\n'
            printf 'Wants=cpq-audio-gpio.service\n'
        fi
    } >/etc/systemd/system/user@1000.service.d/10-cardputerzeroq.conf
    chmod 0644 /etc/systemd/system/user@1000.service.d/10-cardputerzeroq.conf
fi

# Record what ADB state was preserved for verify-launcher.sh. Reruns replace
# these lines; run.sh keeps them when it rewrites its own LAUNCHER_* keys.
BUILDINFO_TMP=/tmp/unoq-launcher-buildinfo
if [ -f /etc/buildinfo ]; then
    awk '!/^LAUNCHER_ADB_/' /etc/buildinfo >"$BUILDINFO_TMP"
else
    : >"$BUILDINFO_TMP"
fi
{
    printf 'LAUNCHER_ADBD_BEFORE=%s\n' "$ADBD_BEFORE"
    printf 'LAUNCHER_ADBD_AFTER=%s\n' "$ADBD_AFTER"
    printf 'LAUNCHER_ADB_KEYS_BEFORE=%s\n' "$ADB_KEYS_BEFORE"
    printf 'LAUNCHER_ADB_KEYS_AFTER=%s\n' "$ADB_KEYS_AFTER"
} >>"$BUILDINFO_TMP"
chmod 0644 "$BUILDINFO_TMP"
mv -f "$BUILDINFO_TMP" /etc/buildinfo

say "APPLaunch installed; user=$LAUNCHER_USER home=$APP_HOME kiosk=$LAUNCHER_KIOSK"
