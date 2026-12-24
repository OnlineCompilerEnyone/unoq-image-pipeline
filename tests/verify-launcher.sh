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
#   - Q permission model: cpq-network/cpq-rfkill groups contain only the
#     launcher user; arduino is in audio/video/input/gpiod; the dedicated
#     polkit rule (four NetworkManager actions) and rfkill udev rule exist
#     with the expected content, and /etc, /run and vendor udev rules are
#     checked for later GROUP/MODE overrides; cpq-audio-gpio.service has the
#     TimeoutStartSec=30s drop-in and its multi-user.target wants link
#   - kiosk mode (LAUNCHER_KIOSK=yes): linger exists (root:root 0644),
#     default.target is multi-user.target (absolute or equivalent relative
#     target), user@1000 orders after local-fs and
#     cpq-audio-gpio (After + Wants), and the LightDM state machine's final
#     state matches buildinfo/config: exact top-level
#     /etc/systemd/system/lightdm.service -> /dev/null mask when masked,
#     no other lightdm.service link, no display-manager alias, no runtime
#     LightDM path, no unknown/custom SysV path, no other display manager;
#     Debian's package-managed SysV layout and LightDM autologin configs are
#     recorded/neutralized, while TTY/serial autologin is rejected;
#     LAUNCHER_KIOSK=no requires LIGHTDM_STATE=unchanged
#   - LaunchWizard.service unit/links, LaunchWizard Pi markers, piwiz
#     autostart, 99-cardputerzero/50-launchwizard LightDM configs and
#     Raspberry Pi userconfig are absent on UNO Q
#   - update lock: applaunch is held and applaunch-updater.service (the unit
#     that touches applaunch) is masked to /dev/null when shipped; stage 27
#     masks no normal system update units (vendor masks are reported as warnings)
#   - optional --require-q-capabilities: the package's updater service/script
#     carry the Q platform-marker fail-closed guards
#   - CardputerZero's ADB hotplug unit/links and adbd drop-in are absent;
#     Arduino's adbd enable state is consistent and /adb_keys (type, owner,
#     mode, target/content) matches the recorded before/after state
#   - /etc/buildinfo has no duplicate keys and carries the expected
#     LAUNCHER_* provenance (including platform, LightDM state/premasked and
#     the ADB before/after states); cached installed.deb is root:root 0600 in
#     a root:root 0700 updates/ directory and matches LAUNCHER_SHA256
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
LAUNCHER_KIOSK="${LAUNCHER_KIOSK:-yes}"
LAUNCHER_MASK_LIGHTDM="${LAUNCHER_MASK_LIGHTDM:-yes}"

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
for group in cpq-network cpq-rfkill; do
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
check_managed_file "etc/udev/rules.d/70-cardputerq-rfkill.rules" "644"
check_contains "etc/udev/rules.d/70-cardputerq-rfkill.rules" 'SUBSYSTEM=="misc"'
check_contains "etc/udev/rules.d/70-cardputerq-rfkill.rules" 'KERNEL=="rfkill"'
check_contains "etc/udev/rules.d/70-cardputerq-rfkill.rules" 'GROUP="cpq-rfkill"'
check_contains "etc/udev/rules.d/70-cardputerq-rfkill.rules" 'MODE="0660"'
# Check effective udev rule ordering across /etc, /run and vendor dirs. udev
# sorts rules by filename across these directories (same basename: /etc wins
# over /run, which wins over /usr/lib). A rule after ours that sets GROUP/MODE
# for rfkill would override cpq-rfkill 0660, so it is a verification failure;
# earlier rules are overridden by ours and are only reported.
OUR_RULE_NAME="70-cardputerq-rfkill.rules"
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

# --- No LaunchWizard / Raspberry Pi OOBE markers ----------------------------

echo "==> no LaunchWizard or Raspberry Pi OOBE markers"
lw_entries="$(find "$MNT/etc/systemd/system" "$MNT/usr/lib/systemd/system" \
    "$MNT/lib/systemd/system" -maxdepth 2 -name 'LaunchWizard.service' -print 2>/dev/null || true)"
if [ -z "$lw_entries" ]; then
    ok "no LaunchWizard.service unit or enable link"
else
    fail "LaunchWizard.service present on UNO Q: $lw_entries"
fi
for rel in \
    var/lib/LaunchWizard/run-oobe \
    var/lib/LaunchWizard/run-keyboard-guide \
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
    LAUNCHER_PLATFORM \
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
run_helper_verify "$STAGING_HELPER" check --root "$MNT"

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
