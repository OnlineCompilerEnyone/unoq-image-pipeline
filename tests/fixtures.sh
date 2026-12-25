#!/usr/bin/env bash
#
# Fixture tests for the stage 27 image-side logic that must be testable
# without root, loop mounts, systemd or the upstream image:
#   - LightDM state machine (apply + verify, Debian package SysV layout,
#     LightDM autologin neutralization, TTY/serial autologin conflicts,
#     kiosk=no verify exit codes),
#   - per-user APPLaunch.service link repair (home owner, permissions,
#     conflicts/escapes),
#   - /tmp 1777 preservation and private staging (including .. traversal),
#   - /etc/buildinfo idempotent replacement and duplicate detection,
#   - platform marker valid/idempotent/NUL/CRLF/symlink handling,
#   - root path resolution helpers and disabled-verifier opt-in contracts.
#
# Runs from tests/lint.sh and standalone: ./tests/fixtures.sh
#
set -euo pipefail

cd "$(dirname "$0")/.."
REPO_ROOT="$(pwd)"
# shellcheck source=../lib/rootpath.sh
source "$REPO_ROOT/lib/rootpath.sh"
# shellcheck source=../lib/buildinfo.sh
source "$REPO_ROOT/lib/buildinfo.sh"

LIGHTDM_HELPER="$REPO_ROOT/stages/27-launcher/lightdm-state.sh"
LINK_HELPER="$REPO_ROOT/stages/27-launcher/user-service-link.sh"
STAGING_HELPER="$REPO_ROOT/stages/27-launcher/staging.sh"
PLATFORM_HELPER="$REPO_ROOT/stages/27-launcher/platform-marker.sh"

T="$(mktemp -d)"
trap 'chmod -R u+rwX "$T" 2>/dev/null || true; rm -rf "$T"' EXIT
export FAKE_SYSTEMCTL_LOG="$T/systemctl.log"
: >"$FAKE_SYSTEMCTL_LOG"

PASS=0
FAIL=0
LAST_OUT=""
LAST_RC=0

pass() {
    PASS=$((PASS + 1))
    printf 'ok   %s\n' "$*"
}

fail() {
    FAIL=$((FAIL + 1))
    printf 'FAIL %s\n' "$*" >&2
}

run() {
    LAST_OUT=""
    LAST_RC=0
    if LAST_OUT="$("$@" 2>&1)"; then
        LAST_RC=0
    else
        LAST_RC=$?
    fi
}

# Like run, but keeps stdout separate from stderr (for helpers that print one
# result line and log progress to stderr).
run_stdout() {
    LAST_OUT=""
    LAST_RC=0
    if LAST_OUT="$("$@" 2>/dev/null)"; then
        LAST_RC=0
    else
        LAST_RC=$?
    fi
}
assert_rc() {
    local desc="$1" expected="$2"
    if [ "$LAST_RC" = "$expected" ]; then
        pass "$desc"
    else
        fail "$desc (expected rc=$expected, got rc=$LAST_RC; output: $LAST_OUT)"
    fi
}

assert_eq() {
    local desc="$1" expected="$2" actual="$3"
    if [ "$expected" = "$actual" ]; then
        pass "$desc"
    else
        fail "$desc (expected '$expected', got '$actual')"
    fi
}

assert_ne() {
    local desc="$1" unexpected="$2" actual="$3"
    if [ "$unexpected" != "$actual" ]; then
        pass "$desc"
    else
        fail "$desc (did not expect '$unexpected')"
    fi
}

assert_contains() {
    local desc="$1" needle="$2"
    if grep -Fq -- "$needle" <<<"$LAST_OUT"; then
        pass "$desc"
    else
        fail "$desc (missing '$needle'; output: $LAST_OUT)"
    fi
}

assert_not_contains() {
    local desc="$1" needle="$2"
    if grep -Fq -- "$needle" <<<"$LAST_OUT"; then
        fail "$desc (unexpected '$needle'; output: $LAST_OUT)"
    else
        pass "$desc"
    fi
}

assert_link() {
    local desc="$1" path="$2" expected="$3"
    if [ -L "$path" ] && [ "$(readlink "$path")" = "$expected" ]; then
        pass "$desc"
    else
        fail "$desc (link $path -> '$(readlink "$path" 2>/dev/null || echo missing)', expected '$expected')"
    fi
}

assert_absent() {
    local desc="$1" path="$2"
    if [ -e "$path" ] || [ -L "$path" ]; then
        fail "$desc (unexpected path: $path)"
    else
        pass "$desc"
    fi
}

assert_present() {
    local desc="$1" path="$2"
    if [ -e "$path" ] || [ -L "$path" ]; then
        pass "$desc"
    else
        fail "$desc (missing path: $path)"
    fi
}

# --- shared fixtures --------------------------------------------------------

make_fake_systemctl() {
    local path="$1"
    cat >"$path" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >>"${FAKE_SYSTEMCTL_LOG:?}"
root=""
action=""
for arg in "$@"; do
    case "$arg" in
        --root=*) root="${arg#--root=}" ;;
        disable|mask) action="$arg" ;;
    esac
done
case "$action" in
    disable)
        rc="${FAKE_SYSTEMCTL_DISABLE_RC:-0}"
        [ "$rc" -eq 0 ] || exit "$rc"
        if [ "${FAKE_SYSTEMCTL_DISABLE_CLEAN:-0}" = 1 ]; then
            rm -f -- "$root/etc/systemd/system/display-manager.service"
            find "$root/etc/systemd/system" -mindepth 2 -maxdepth 2 \
                -type l -name 'lightdm.service' -delete 2>/dev/null || true
        fi
        exit 0
        ;;
    mask)
        rc="${FAKE_SYSTEMCTL_MASK_RC:-0}"
        [ "$rc" -eq 0 ] || exit "$rc"
        if [ "${FAKE_SYSTEMCTL_MASK_CREATE:-1}" = 1 ]; then
            mkdir -p "$root/etc/systemd/system"
            ln -sfn /dev/null "$root/etc/systemd/system/lightdm.service"
        fi
        exit 0
        ;;
esac
exit 0
EOF
    chmod 0755 "$path"
}

make_lightdm_fixture() {
    local r="$1"
    mkdir -p "$r/etc/systemd/system" "$r/usr/lib/systemd/system" \
        "$r/var/lib/dpkg" "$r/etc/lightdm/lightdm.conf.d"
    cat >"$r/usr/lib/systemd/system/lightdm.service" <<'EOF'
[Unit]
Description=Light Display Manager
After=systemd-user-sessions.service

[Service]
ExecStart=/usr/sbin/lightdm
Restart=always

[Install]
Alias=display-manager.service
EOF
    # Ordering-only dependencies on lightdm.service (like cpq-audio-gpio) are
    # not startup dependencies and must not trigger a conflict.
    cat >"$r/usr/lib/systemd/system/cpq-audio-gpio.service" <<'EOF'
[Unit]
Description=cpQ audio GPIO enables
After=local-fs.target
Before=lightdm.service

[Service]
Type=oneshot
ExecStart=/usr/local/bin/cpq-audio-gpio.sh
EOF
    cat >"$r/var/lib/dpkg/status" <<'EOF'
Package: lightdm
Status: install ok installed
Priority: optional
Section: x11
Architecture: arm64
Version: 1.32.0-6
Description: Light Display Manager

Package: bash
Status: install ok installed
Priority: required
Section: shells
Architecture: arm64
Version: 5.2
Description: GNU Bourne Again SHell
EOF
}

enable_lightdm_links() {
    local r="$1"
    ln -s /usr/lib/systemd/system/lightdm.service \
        "$r/etc/systemd/system/display-manager.service"
    mkdir -p "$r/etc/systemd/system/graphical.target.wants"
    ln -s /usr/lib/systemd/system/lightdm.service \
        "$r/etc/systemd/system/graphical.target.wants/lightdm.service"
}

# Real Debian trixie lightdm package layout: native unit plus package-managed
# SysV init script and update-rc.d links (K01 in rc0/1/6, S30 in rc2-5), and
# /etc/X11/default-display-manager containing "lightdm".
make_debian_lightdm_fixture() {
    local r="$1" rl
    make_lightdm_fixture "$r"
    mkdir -p "$r/etc/init.d" "$r/etc/X11" "$r/usr/share/lightdm/lightdm.conf.d"
    cat >"$r/etc/lightdm/lightdm.conf" <<'EOF'
# Debian default configuration; all autologin examples are comments.
[LightDM]
#start-default-seat=true
[Seat:*]
#autologin-user=arduino
#autologin-user-timeout=0
EOF
    cat >"$r/usr/share/lightdm/lightdm.conf.d/01_debian.conf" <<'EOF'
# Debian specific defaults
[Seat:*]
greeter-session=lightdm-greeter
greeter-hide-users=true
session-wrapper=/etc/X11/Xsession
EOF
    cat >"$r/etc/init.d/lightdm" <<'EOF'
#!/bin/sh
### BEGIN INIT INFO
# Provides:          lightdm
# Required-Start:    $local_fs $remote_fs x11-common
# Required-Stop:     $local_fs $remote_fs
# Default-Start:     2 3 4 5
# Default-Stop:      0 1 6
# Short-Description: Light Display Manager
### END INIT INFO
set -e
PATH=/sbin:/bin:/usr/sbin:/usr/bin
DAEMON=/usr/sbin/lightdm
DEFAULT_DISPLAY_MANAGER_FILE=/etc/X11/default-display-manager
start-stop-daemon --start --quiet --name lightdm --exec "$DAEMON" -b
EOF
    chmod 0755 "$r/etc/init.d/lightdm"
    for rl in 0 1 6; do
        mkdir -p "$r/etc/rc$rl.d"
        ln -s ../init.d/lightdm "$r/etc/rc$rl.d/K01lightdm"
    done
    for rl in 2 3 4 5; do
        mkdir -p "$r/etc/rc$rl.d"
        ln -s ../init.d/lightdm "$r/etc/rc$rl.d/S30lightdm"
    done
    printf '/usr/sbin/lightdm\n' >"$r/etc/X11/default-display-manager"
    chmod 0644 "$r/etc/X11/default-display-manager"
}

lightdm_links_snapshot() {
    local r="$1"
    find "$r/etc/systemd/system" "$r/run/systemd/system" \
        -mindepth 1 -printf '%P -> %l\n' 2>/dev/null | sort || true
}

make_home_fixture() {
    local r="$1" uid="$2" gid="$3"
    mkdir -p "$r/etc" "$r/home/arduino" "$r/usr/lib/systemd/user"
    printf 'arduino:x:%s:%s::/home/arduino:/bin/bash\n' "$uid" "$gid" >"$r/etc/passwd"
    printf '[Unit]\nDescription=APPLaunch\n' >"$r/usr/lib/systemd/user/APPLaunch.service"
}

link_chain_dirs() {
    local r="$1" uid="$2" gid="$3"
    install -d -m 0755 -o "$uid" -g "$gid" \
        "$r/home/arduino/.config" \
        "$r/home/arduino/.config/systemd" \
        "$r/home/arduino/.config/systemd/user" \
        "$r/home/arduino/.config/systemd/user/default.target.wants"
}

# ===========================================================================
# LightDM state machine
# ===========================================================================

echo "== LightDM state machine"
FAKE="$T/fake-systemctl"
make_fake_systemctl "$FAKE"

# 1. Fresh unmasked install, mask=yes: disable, explicit cleanup, mask.
R="$T/ldm-fresh-yes"
make_lightdm_fixture "$R"
enable_lightdm_links "$R"
: >"$FAKE_SYSTEMCTL_LOG"
run "$LIGHTDM_HELPER" apply --root "$R" --kiosk yes --mask yes --systemctl "$FAKE"
assert_rc "mask=yes fresh: apply succeeds" 0
assert_contains "mask=yes fresh: records masked" "LIGHTDM_STATE=masked"
assert_contains "mask=yes fresh: premasked=no" "LIGHTDM_PREMASKED=no"
assert_link "mask=yes fresh: top-level mask created" "$R/etc/systemd/system/lightdm.service" "/dev/null"
assert_absent "mask=yes fresh: display-manager alias removed" "$R/etc/systemd/system/display-manager.service"
assert_absent "mask=yes fresh: graphical.target.wants/lightdm.service removed" \
    "$R/etc/systemd/system/graphical.target.wants/lightdm.service"
assert_eq "mask=yes fresh: disable then mask invoked in order" \
    "--root=$R disable lightdm.service
--root=$R mask lightdm.service" \
    "$(cat "$FAKE_SYSTEMCTL_LOG")"
run "$LIGHTDM_HELPER" verify --root "$R" --kiosk yes --mask yes --state masked --premasked no
assert_rc "mask=yes fresh: verify accepts state" 0
assert_contains "mask=yes fresh: verify reports mask" "top-level persistent LightDM mask"

# 2. Fresh unmasked install, mask=no: disable only, no mask.
R="$T/ldm-fresh-no"
make_lightdm_fixture "$R"
enable_lightdm_links "$R"
: >"$FAKE_SYSTEMCTL_LOG"
run "$LIGHTDM_HELPER" apply --root "$R" --kiosk yes --mask no --systemctl "$FAKE"
assert_rc "mask=no fresh: apply succeeds" 0
assert_contains "mask=no fresh: records disabled" "LIGHTDM_STATE=disabled"
assert_contains "mask=no fresh: premasked=no" "LIGHTDM_PREMASKED=no"
assert_absent "mask=no fresh: no persistent mask" "$R/etc/systemd/system/lightdm.service"
assert_absent "mask=no fresh: display-manager alias removed" "$R/etc/systemd/system/display-manager.service"
assert_absent "mask=no fresh: wants link removed" "$R/etc/systemd/system/graphical.target.wants/lightdm.service"
assert_eq "mask=no fresh: only disable invoked" "--root=$R disable lightdm.service" "$(cat "$FAKE_SYSTEMCTL_LOG")"
run "$LIGHTDM_HELPER" verify --root "$R" --kiosk yes --mask no --state disabled --premasked no
assert_rc "mask=no fresh: verify accepts disabled state" 0
assert_contains "mask=no fresh: verify reports disabled" "LightDM is disabled without a persistent mask"

# 3. Already masked + residual enable links, mask=yes: preserve mask, no disable/mask calls.
R="$T/ldm-premasked-yes"
make_lightdm_fixture "$R"
enable_lightdm_links "$R"
ln -s /dev/null "$R/etc/systemd/system/lightdm.service"
: >"$FAKE_SYSTEMCTL_LOG"
run "$LIGHTDM_HELPER" verify --root "$R" --kiosk yes --mask yes --state masked --premasked yes
assert_rc "premasked+links: verify rejects residual enable links" 1
assert_contains "premasked+links: verify names the residual wants link" "LightDM enable link remains: /etc/systemd/system/graphical.target.wants/lightdm.service"
run "$LIGHTDM_HELPER" apply --root "$R" --kiosk yes --mask yes --systemctl "$FAKE"
assert_rc "premasked+links: apply succeeds" 0
assert_contains "premasked+links: records masked" "LIGHTDM_STATE=masked"
assert_contains "premasked+links: records premasked=yes" "LIGHTDM_PREMASKED=yes"
assert_link "premasked+links: valid mask preserved" "$R/etc/systemd/system/lightdm.service" "/dev/null"
assert_absent "premasked+links: alias removed" "$R/etc/systemd/system/display-manager.service"
assert_absent "premasked+links: wants link removed" "$R/etc/systemd/system/graphical.target.wants/lightdm.service"
assert_eq "premasked+links: disable/mask not invoked" "" "$(cat "$FAKE_SYSTEMCTL_LOG")"
run "$LIGHTDM_HELPER" apply --root "$R" --kiosk yes --mask yes --systemctl "$FAKE"
assert_rc "premasked: second apply is idempotent" 0
run "$LIGHTDM_HELPER" verify --root "$R" --kiosk yes --mask yes --state masked --premasked yes
assert_rc "premasked: verify accepts preserved mask" 0

# 4. Already masked, mask=no: keep the upstream mask, do not create/unmask.
R="$T/ldm-premasked-no"
make_lightdm_fixture "$R"
enable_lightdm_links "$R"
ln -s /dev/null "$R/etc/systemd/system/lightdm.service"
: >"$FAKE_SYSTEMCTL_LOG"
run "$LIGHTDM_HELPER" apply --root "$R" --kiosk yes --mask no --systemctl "$FAKE"
assert_rc "premasked+mask=no: apply succeeds" 0
assert_contains "premasked+mask=no: records masked" "LIGHTDM_STATE=masked"
assert_contains "premasked+mask=no: records premasked=yes" "LIGHTDM_PREMASKED=yes"
assert_link "premasked+mask=no: upstream mask preserved" "$R/etc/systemd/system/lightdm.service" "/dev/null"
assert_eq "premasked+mask=no: no systemctl calls" "" "$(cat "$FAKE_SYSTEMCTL_LOG")"
run "$LIGHTDM_HELPER" verify --root "$R" --kiosk yes --mask no --state masked --premasked yes
assert_rc "premasked+mask=no: verify accepts preserved mask" 0
run "$LIGHTDM_HELPER" verify --root "$R" --kiosk yes --mask no --state masked --premasked no
assert_rc "premasked+mask=no: verify rejects premasked=no" 1

# 5. LightDM absent from package DB and unit dir.
R="$T/ldm-absent"
make_lightdm_fixture "$R"
rm -f "$R/usr/lib/systemd/system/lightdm.service"
cat >"$R/var/lib/dpkg/status" <<'EOF'
Package: bash
Status: install ok installed
Priority: required
Section: shells
Architecture: arm64
Version: 5.2
Description: GNU Bourne Again SHell
EOF
: >"$FAKE_SYSTEMCTL_LOG"
run "$LIGHTDM_HELPER" apply --root "$R" --kiosk yes --mask yes --systemctl "$FAKE"
assert_rc "absent: apply succeeds" 0
assert_contains "absent: records absent" "LIGHTDM_STATE=absent"
assert_contains "absent: records premasked=no" "LIGHTDM_PREMASKED=no"
assert_absent "absent: no mask created" "$R/etc/systemd/system/lightdm.service"
assert_eq "absent: no systemctl calls" "" "$(cat "$FAKE_SYSTEMCTL_LOG")"
run "$LIGHTDM_HELPER" verify --root "$R" --kiosk yes --mask yes --state absent --premasked no
assert_rc "absent: verify accepts absent" 0

# 6. kiosk=no leaves LightDM enabled/links untouched and writes nothing.
R="$T/ldm-kiosk-no"
make_lightdm_fixture "$R"
enable_lightdm_links "$R"
before="$(lightdm_links_snapshot "$R")"
: >"$FAKE_SYSTEMCTL_LOG"
run "$LIGHTDM_HELPER" apply --root "$R" --kiosk no --mask yes --systemctl "$FAKE"
assert_rc "kiosk=no: apply succeeds" 0
assert_contains "kiosk=no: records unchanged" "LIGHTDM_STATE=unchanged"
assert_contains "kiosk=no: premasked=no" "LIGHTDM_PREMASKED=no"
assert_eq "kiosk=no: links untouched" "$before" "$(lightdm_links_snapshot "$R")"
assert_eq "kiosk=no: no systemctl calls" "" "$(cat "$FAKE_SYSTEMCTL_LOG")"
run "$LIGHTDM_HELPER" verify --root "$R" --kiosk no --mask yes --state unchanged --premasked no
assert_rc "kiosk=no: verify accepts unchanged" 0
run "$LIGHTDM_HELPER" verify --root "$R" --kiosk no --mask yes --state masked --premasked no
assert_rc "kiosk=no: verify rejects non-unchanged state (nonzero exit)" 1
assert_contains "kiosk=no: verify reports required unchanged" "LAUNCHER_KIOSK=no requires LIGHTDM_STATE=unchanged"
run "$LIGHTDM_HELPER" verify --root "$R" --kiosk no --mask yes --state unchanged --premasked yes
assert_rc "kiosk=no: verify rejects premasked mismatch (nonzero exit)" 1
assert_contains "kiosk=no: verify reports premasked mismatch" "does not match image (premasked=no)"

# 7. Top-level lightdm.service that is not a /dev/null mask is refused.
R="$T/ldm-bad-top"
make_lightdm_fixture "$R"
echo "custom unit" >"$R/etc/systemd/system/lightdm.service"
run "$LIGHTDM_HELPER" apply --root "$R" --kiosk yes --mask yes --systemctl "$FAKE"
assert_rc "non-mask top-level unit: apply fails" 1
assert_contains "non-mask top-level unit: reports conflict" "not a persistent mask symlink"
assert_eq "non-mask top-level unit: file not overwritten" "custom unit" \
    "$(cat "$R/etc/systemd/system/lightdm.service")"
rm -f "$R/etc/systemd/system/lightdm.service"
ln -s /usr/lib/systemd/system/gdm3.service "$R/etc/systemd/system/lightdm.service"
run "$LIGHTDM_HELPER" apply --root "$R" --kiosk yes --mask yes --systemctl "$FAKE"
assert_rc "top-level symlink to another unit: apply fails" 1
assert_contains "top-level symlink to another unit: reports invalid mask" "only '/dev/null' is a valid persistent mask"

# 8. Non-LightDM display manager / unknown alias / nested alias / runtime mask.
R="$T/ldm-other-dm"
make_lightdm_fixture "$R"
ln -s /usr/lib/systemd/system/gdm3.service "$R/etc/systemd/system/display-manager.service"
run "$LIGHTDM_HELPER" apply --root "$R" --kiosk yes --mask yes --systemctl "$FAKE"
assert_rc "non-LightDM display-manager: apply fails" 1
assert_contains "non-LightDM display-manager: reports conflict" "non-LightDM or unknown target"

R="$T/ldm-other-dm-wants"
make_lightdm_fixture "$R"
mkdir -p "$R/etc/systemd/system/multi-user.target.wants"
ln -s /usr/lib/systemd/system/gdm3.service \
    "$R/etc/systemd/system/multi-user.target.wants/gdm3.service"
run "$LIGHTDM_HELPER" apply --root "$R" --kiosk yes --mask yes --systemctl "$FAKE"
assert_rc "other display manager enable link: apply fails" 1
assert_contains "other display manager enable link: reports conflict" "non-LightDM display manager"

R="$T/ldm-unknown-alias"
make_lightdm_fixture "$R"
mkdir -p "$R/etc/systemd/system/custom.target.wants"
ln -s /usr/lib/systemd/system/lightdm.service \
    "$R/etc/systemd/system/custom.target.wants/foo.service"
run "$LIGHTDM_HELPER" apply --root "$R" --kiosk yes --mask yes --systemctl "$FAKE"
assert_rc "unknown symlink to LightDM: apply fails" 1
assert_contains "unknown symlink to LightDM: reports unrecognised link" "unrecognised symlink points to LightDM"

R="$T/ldm-nested-alias"
make_lightdm_fixture "$R"
ln -s /usr/lib/systemd/system/lightdm.service "$R/etc/systemd/system/display-manager.service"
ln -s /etc/systemd/system/display-manager.service "$R/etc/systemd/system/sneaky.service"
run "$LIGHTDM_HELPER" apply --root "$R" --kiosk yes --mask yes --systemctl "$FAKE"
assert_rc "nested alias to LightDM: apply fails" 1
assert_contains "nested alias to LightDM: reports unrecognised link" "unrecognised symlink points to LightDM"

R="$T/ldm-runtime-mask"
make_lightdm_fixture "$R"
mkdir -p "$R/run/systemd/system"
ln -s /dev/null "$R/run/systemd/system/lightdm.service"
run "$LIGHTDM_HELPER" apply --root "$R" --kiosk yes --mask yes --systemctl "$FAKE"
assert_rc "runtime/temporary mask: apply fails" 1
assert_contains "runtime/temporary mask: reports temporary mask" "temporary mask or link"

# 9. Corrupt/inconsistent installations.
R="$T/ldm-corrupt-unit"
make_lightdm_fixture "$R"
: >"$R/usr/lib/systemd/system/lightdm.service"
run "$LIGHTDM_HELPER" apply --root "$R" --kiosk yes --mask yes --systemctl "$FAKE"
assert_rc "corrupt lightdm unit: apply fails" 1
assert_contains "corrupt lightdm unit: reports malformed" "unit is malformed"

R="$T/ldm-unit-missing"
make_lightdm_fixture "$R"
rm -f "$R/usr/lib/systemd/system/lightdm.service"
run "$LIGHTDM_HELPER" apply --root "$R" --kiosk yes --mask yes --systemctl "$FAKE"
assert_rc "package installed without unit: apply fails" 1
assert_contains "package installed without unit: reports missing unit" "lightdm.service is missing"

R="$T/ldm-pkg-missing"
make_lightdm_fixture "$R"
cat >"$R/var/lib/dpkg/status" <<'EOF'
Package: bash
Status: install ok installed
Architecture: arm64
Version: 5.2
Description: GNU Bourne Again SHell
EOF
run "$LIGHTDM_HELPER" apply --root "$R" --kiosk yes --mask yes --systemctl "$FAKE"
assert_rc "unit present without package: apply fails" 1
assert_contains "unit present without package: reports inconsistency" "package is not installed"

R="$T/ldm-no-status"
make_lightdm_fixture "$R"
rm -f "$R/var/lib/dpkg/status"
run "$LIGHTDM_HELPER" apply --root "$R" --kiosk yes --mask yes --systemctl "$FAKE"
assert_rc "missing dpkg status: apply fails" 1
assert_contains "missing dpkg status: reports missing status" "cannot determine whether lightdm is installed"

# 10. systemctl failures are not ignored.
R="$T/ldm-disable-fail"
make_lightdm_fixture "$R"
enable_lightdm_links "$R"
: >"$FAKE_SYSTEMCTL_LOG"
run env FAKE_SYSTEMCTL_DISABLE_RC=1 \
    "$LIGHTDM_HELPER" apply --root "$R" --kiosk yes --mask yes --systemctl "$FAKE"
assert_rc "disable failure: apply fails" 1
assert_contains "disable failure: reports disable failure" "disable lightdm.service failed"
assert_absent "disable failure: no mask created" "$R/etc/systemd/system/lightdm.service"
assert_link "disable failure: existing alias not silently removed" \
    "$R/etc/systemd/system/display-manager.service" "/usr/lib/systemd/system/lightdm.service"

R="$T/ldm-mask-fail"
make_lightdm_fixture "$R"
enable_lightdm_links "$R"
: >"$FAKE_SYSTEMCTL_LOG"
run env FAKE_SYSTEMCTL_MASK_RC=1 \
    "$LIGHTDM_HELPER" apply --root "$R" --kiosk yes --mask yes --systemctl "$FAKE"
assert_rc "mask failure: apply fails" 1
assert_contains "mask failure: reports failed mask" "mask lightdm.service failed"
assert_absent "mask failure: no mask created" "$R/etc/systemd/system/lightdm.service"
assert_absent "mask failure: enable links were cleaned before failing" "$R/etc/systemd/system/display-manager.service"

R="$T/ldm-mask-silent"
make_lightdm_fixture "$R"
run env FAKE_SYSTEMCTL_MASK_CREATE=0 \
    "$LIGHTDM_HELPER" apply --root "$R" --kiosk yes --mask yes --systemctl "$FAKE"
assert_rc "mask without symlink: apply fails" 1
assert_contains "mask without symlink: reports verification failure" "did not create /etc/systemd/system/lightdm.service -> /dev/null"

# 11. Autologin policy and strong external dependencies.
# LightDM autologin is neutralized by disabling/masking LightDM; TTY/serial
# autologin is an independent boot path and remains a hard conflict.
R="$T/ldm-autologin"
make_lightdm_fixture "$R"
printf '[Seat:*]\nautologin-user=arduino\n' >"$R/etc/lightdm/lightdm.conf"
run "$LIGHTDM_HELPER" apply --root "$R" --kiosk yes --mask yes --systemctl "$FAKE"
assert_rc "LightDM autologin config: apply succeeds (neutralized)" 0
assert_contains "LightDM autologin config: warns neutralized" "WARN: LightDM autologin configuration present"
assert_contains "LightDM autologin config: records masked" "LIGHTDM_STATE=masked"
assert_link "LightDM autologin config: mask created" "$R/etc/systemd/system/lightdm.service" "/dev/null"
run "$LIGHTDM_HELPER" verify --root "$R" --kiosk yes --mask yes --state masked --premasked no
assert_rc "LightDM autologin config: verify accepts neutralized state" 0
assert_contains "LightDM autologin config: verify reports neutralized warning" \
    "LightDM autologin config present (neutralized"

R="$T/ldm-autologin-mask-no"
make_lightdm_fixture "$R"
enable_lightdm_links "$R"
printf '[Seat:*]\nautologin-user=arduino\n' >"$R/etc/lightdm/lightdm.conf"
run "$LIGHTDM_HELPER" apply --root "$R" --kiosk yes --mask no --systemctl "$FAKE"
assert_rc "LightDM autologin with mask=no: apply succeeds (disabled)" 0
assert_contains "LightDM autologin with mask=no: records disabled" "LIGHTDM_STATE=disabled"
assert_contains "LightDM autologin with mask=no: warns neutralized" "WARN: LightDM autologin configuration present"
assert_absent "LightDM autologin with mask=no: no mask created" "$R/etc/systemd/system/lightdm.service"
run "$LIGHTDM_HELPER" verify --root "$R" --kiosk yes --mask no --state disabled --premasked no
assert_rc "LightDM autologin with mask=no: verify accepts disabled state" 0
assert_contains "LightDM autologin with mask=no: verify reports neutralized warning" \
    "LightDM autologin config present (neutralized"

R="$T/ldm-guest-autologin"
make_lightdm_fixture "$R"
printf '[Seat:*]\nautologin-guest=true\n' >"$R/etc/lightdm/lightdm.conf"
run "$LIGHTDM_HELPER" apply --root "$R" --kiosk yes --mask yes --systemctl "$FAKE"
assert_rc "LightDM guest autologin: apply succeeds (neutralized)" 0
assert_contains "LightDM guest autologin: warns neutralized" "WARN: LightDM autologin configuration present"
assert_link "LightDM guest autologin: mask created" "$R/etc/systemd/system/lightdm.service" "/dev/null"

R="$T/ldm-vendor-autologin"
make_lightdm_fixture "$R"
mkdir -p "$R/usr/share/lightdm/lightdm.conf.d"
printf '[Seat:*]\nautologin-user=arduino\n' \
    >"$R/usr/share/lightdm/lightdm.conf.d/50-launchwizard-autologin.conf"
run "$LIGHTDM_HELPER" apply --root "$R" --kiosk yes --mask yes --systemctl "$FAKE"
assert_rc "vendor LightDM autologin config: apply succeeds (neutralized)" 0
assert_contains "vendor LightDM autologin config: warns neutralized" "WARN: LightDM autologin configuration present"
assert_link "vendor LightDM autologin config: mask created" \
    "$R/etc/systemd/system/lightdm.service" "/dev/null"

R="$T/ldm-getty-autologin"
make_lightdm_fixture "$R"
mkdir -p "$R/etc/systemd/system/serial-getty@ttyGS0.service.d"
cat >"$R/etc/systemd/system/serial-getty@ttyGS0.service.d/autologin.conf" <<'EOF'
[Service]
ExecStart=
ExecStart=-/sbin/agetty -o '-p -f -- \\u' --keep-baud 115200 - $TERM
ExecStart=-/sbin/agetty -o '-p -f -- \\u' --autologin arduino --noclear - $TERM
EOF
run "$LIGHTDM_HELPER" apply --root "$R" --kiosk yes --mask yes --systemctl "$FAKE"
assert_rc "getty autologin drop-in: apply fails" 1
assert_contains "getty autologin drop-in: reports TTY/serial autologin" "active TTY/serial autologin configuration"
assert_absent "getty autologin drop-in: no mask created" "$R/etc/systemd/system/lightdm.service"

R="$T/ldm-vendor-getty-autologin"
make_lightdm_fixture "$R"
mkdir -p "$R/usr/lib/systemd/system/serial-getty@ttyS0.service.d"
cat >"$R/usr/lib/systemd/system/serial-getty@ttyS0.service.d/autologin.conf" <<'EOF'
[Service]
ExecStart=
ExecStart=-/sbin/agetty --autologin arduino - $TERM
EOF
run "$LIGHTDM_HELPER" apply --root "$R" --kiosk yes --mask yes --systemctl "$FAKE"
assert_rc "vendor getty autologin drop-in: apply fails" 1
assert_contains "vendor getty autologin drop-in: reports TTY/serial autologin" \
    "active TTY/serial autologin configuration"
run "$LIGHTDM_HELPER" verify --root "$R" --kiosk yes --mask yes --state masked --premasked no
assert_rc "vendor getty autologin drop-in: verify fails" 1
assert_contains "vendor getty autologin drop-in: verify reports TTY/serial autologin" \
    "active TTY/serial autologin configuration is not allowed in kiosk mode"

R="$T/ldm-external-dep"
make_lightdm_fixture "$R"
cat >"$R/usr/lib/systemd/system/needs-display.service" <<'EOF'
[Unit]
Description=Something that pulls the display manager
Wants=lightdm.service
EOF
: >"$FAKE_SYSTEMCTL_LOG"
run "$LIGHTDM_HELPER" apply --root "$R" --kiosk yes --mask no --systemctl "$FAKE"
assert_rc "external Wants=lightdm with mask=no: apply fails" 1
assert_contains "external Wants=lightdm with mask=no: names the unit" "needs-display.service"
assert_eq "external Wants=lightdm with mask=no: no systemctl call" "" "$(cat "$FAKE_SYSTEMCTL_LOG")"
run "$LIGHTDM_HELPER" apply --root "$R" --kiosk yes --mask yes --systemctl "$FAKE"
assert_rc "external Wants=lightdm with mask=yes: apply succeeds" 0
assert_contains "external Wants=lightdm with mask=yes: warns about neutralized dependency" "neutralized by the persistent mask"
assert_link "external Wants=lightdm with mask=yes: mask created" \
    "$R/etc/systemd/system/lightdm.service" "/dev/null"

# 12. Verify rejects invalid final states even if the buildinfo says masked.
R="$T/ldm-verify-bad"
make_lightdm_fixture "$R"
enable_lightdm_links "$R"
run "$LIGHTDM_HELPER" verify --root "$R" --kiosk yes --mask yes --state masked --premasked no
assert_rc "verify: rejects enable links with no mask" 1
assert_contains "verify: reports enable links" "LightDM enable link remains"
run "$LIGHTDM_HELPER" verify --root "$R" --kiosk yes --mask no --state masked --premasked no
assert_rc "verify: rejects masked state when mask is absent" 1

# 12b. Real Debian trixie lightdm package SysV layout. The package ships
# /etc/init.d/lightdm and update-rc.d links; with the native unit present,
# systemd-sysv-generator skips generation, so the managed SysV files are
# recognised and verified instead of blocking kiosk mode.
R="$T/ldm-debian-sysv-yes"
make_debian_lightdm_fixture "$R"
enable_lightdm_links "$R"
: >"$FAKE_SYSTEMCTL_LOG"
run "$LIGHTDM_HELPER" apply --root "$R" --kiosk yes --mask yes --systemctl "$FAKE"
assert_rc "Debian SysV layout mask=yes: apply succeeds" 0
assert_not_contains "Debian SysV layout mask=yes: no false autologin warning" "autologin configuration present"
assert_contains "Debian SysV layout mask=yes: records masked" "LIGHTDM_STATE=masked"
assert_contains "Debian SysV layout mask=yes: reports managed SysV" "managed Debian SysV LightDM files present"
assert_link "Debian SysV layout mask=yes: mask created" "$R/etc/systemd/system/lightdm.service" "/dev/null"
assert_present "Debian SysV layout mask=yes: init script preserved" "$R/etc/init.d/lightdm"
assert_link "Debian SysV layout mask=yes: rc2 link preserved" "$R/etc/rc2.d/S30lightdm" "../init.d/lightdm"
assert_link "Debian SysV layout mask=yes: rc0 link preserved" "$R/etc/rc0.d/K01lightdm" "../init.d/lightdm"
assert_eq "Debian SysV layout mask=yes: disable then mask invoked" \
    "--root=$R disable lightdm.service
--root=$R mask lightdm.service" "$(cat "$FAKE_SYSTEMCTL_LOG")"
run "$LIGHTDM_HELPER" verify --root "$R" --kiosk yes --mask yes --state masked --premasked no
assert_rc "Debian SysV layout mask=yes: verify accepts" 0
assert_contains "Debian SysV layout mask=yes: verify reports managed SysV" \
    "managed Debian SysV LightDM files present: /etc/init.d/lightdm + 7 rc links"

R="$T/ldm-debian-sysv-no"
make_debian_lightdm_fixture "$R"
enable_lightdm_links "$R"
: >"$FAKE_SYSTEMCTL_LOG"
run "$LIGHTDM_HELPER" apply --root "$R" --kiosk yes --mask no --systemctl "$FAKE"
assert_rc "Debian SysV layout mask=no: apply succeeds" 0
assert_contains "Debian SysV layout mask=no: records disabled" "LIGHTDM_STATE=disabled"
assert_contains "Debian SysV layout mask=no: reports managed SysV" "managed Debian SysV LightDM files present"
assert_absent "Debian SysV layout mask=no: no mask created" "$R/etc/systemd/system/lightdm.service"
assert_present "Debian SysV layout mask=no: init script preserved" "$R/etc/init.d/lightdm"
run "$LIGHTDM_HELPER" verify --root "$R" --kiosk yes --mask no --state disabled --premasked no
assert_rc "Debian SysV layout mask=no: verify accepts" 0

R="$T/ldm-debian-sysv-premasked"
make_debian_lightdm_fixture "$R"
enable_lightdm_links "$R"
ln -s /dev/null "$R/etc/systemd/system/lightdm.service"
: >"$FAKE_SYSTEMCTL_LOG"
run "$LIGHTDM_HELPER" apply --root "$R" --kiosk yes --mask yes --systemctl "$FAKE"
assert_rc "Debian SysV layout pre-masked: apply succeeds" 0
assert_contains "Debian SysV layout pre-masked: records premasked" "LIGHTDM_PREMASKED=yes"
assert_contains "Debian SysV layout pre-masked: records masked" "LIGHTDM_STATE=masked"
assert_eq "Debian SysV layout pre-masked: no systemctl calls" "" "$(cat "$FAKE_SYSTEMCTL_LOG")"
assert_link "Debian SysV layout pre-masked: mask preserved" "$R/etc/systemd/system/lightdm.service" "/dev/null"
assert_present "Debian SysV layout pre-masked: init script preserved" "$R/etc/init.d/lightdm"
run "$LIGHTDM_HELPER" verify --root "$R" --kiosk yes --mask yes --state masked --premasked yes
assert_rc "Debian SysV layout pre-masked: verify accepts" 0
assert_contains "Debian SysV layout pre-masked: verify reports preserved mask" \
    "pre-existing LightDM mask preserved (disable not run)"

R="$T/ldm-debian-sysv-init-only"
make_debian_lightdm_fixture "$R"
rm -f "$R"/etc/rc[0-6].d/*lightdm
run "$LIGHTDM_HELPER" apply --root "$R" --kiosk yes --mask yes --systemctl "$FAKE"
assert_rc "Debian SysV init script without rc links: apply succeeds" 0
run "$LIGHTDM_HELPER" verify --root "$R" --kiosk yes --mask yes --state masked --premasked no
assert_rc "Debian SysV init script without rc links: verify accepts" 0
assert_contains "Debian SysV init script without rc links: reports 0 rc links" \
    "managed Debian SysV LightDM files present: /etc/init.d/lightdm + 0 rc links"

R="$T/ldm-sysv-custom-init"
make_debian_lightdm_fixture "$R"
enable_lightdm_links "$R"
printf '#!/bin/sh\necho custom lightdm init\n' >"$R/etc/init.d/lightdm"
chmod 0755 "$R/etc/init.d/lightdm"
run "$LIGHTDM_HELPER" apply --root "$R" --kiosk yes --mask yes --systemctl "$FAKE"
assert_rc "custom SysV init script: apply fails" 1
assert_contains "custom SysV init script: reports unknown/custom" "unknown/custom SysV LightDM init script"
assert_absent "custom SysV init script: no mask created" "$R/etc/systemd/system/lightdm.service"
run "$LIGHTDM_HELPER" verify --root "$R" --kiosk yes --mask yes --state masked --premasked no
assert_rc "custom SysV init script: verify fails" 1

R="$T/ldm-sysv-bad-target"
make_debian_lightdm_fixture "$R"
enable_lightdm_links "$R"
printf '#!/bin/sh\necho other\n' >"$R/etc/init.d/other"
chmod 0755 "$R/etc/init.d/other"
ln -sfn ../init.d/other "$R/etc/rc2.d/S30lightdm"
run "$LIGHTDM_HELPER" apply --root "$R" --kiosk yes --mask yes --systemctl "$FAKE"
assert_rc "SysV rc link to another script: apply fails" 1
assert_contains "SysV rc link to another script: reports target" \
    "does not point to /etc/init.d/lightdm"
assert_absent "SysV rc link to another script: no mask created" "$R/etc/systemd/system/lightdm.service"

R="$T/ldm-sysv-rcs"
make_debian_lightdm_fixture "$R"
enable_lightdm_links "$R"
mkdir -p "$R/etc/rcS.d"
ln -s ../init.d/lightdm "$R/etc/rcS.d/S30lightdm"
run "$LIGHTDM_HELPER" apply --root "$R" --kiosk yes --mask yes --systemctl "$FAKE"
assert_rc "SysV rcS link: apply fails" 1
assert_contains "SysV rcS link: reports unexpected rc directory" \
    "unexpected SysV LightDM rc directory"
assert_absent "SysV rcS link: no mask created" "$R/etc/systemd/system/lightdm.service"

R="$T/ldm-sysv-bad-name"
make_debian_lightdm_fixture "$R"
enable_lightdm_links "$R"
ln -s ../init.d/lightdm "$R/etc/rc2.d/S30lightdm.bak"
run "$LIGHTDM_HELPER" apply --root "$R" --kiosk yes --mask yes --systemctl "$FAKE"
assert_rc "SysV custom rc name: apply fails" 1
assert_contains "SysV custom rc name: reports unexpected name" \
    "unexpected SysV LightDM rc name"
assert_absent "SysV custom rc name: no mask created" "$R/etc/systemd/system/lightdm.service"

R="$T/ldm-sysv-non-symlink"
make_debian_lightdm_fixture "$R"
rm -f "$R/etc/rc2.d/S30lightdm"
printf 'not a link\n' >"$R/etc/rc2.d/S30lightdm"
run "$LIGHTDM_HELPER" apply --root "$R" --kiosk yes --mask yes --systemctl "$FAKE"
assert_rc "SysV non-symlink rc entry: apply fails" 1
assert_contains "SysV non-symlink rc entry: reports not a symlink" "SysV LightDM rc entry is not a symlink"
assert_absent "SysV non-symlink rc entry: no mask created" "$R/etc/systemd/system/lightdm.service"

R="$T/ldm-sysv-missing-init"
make_debian_lightdm_fixture "$R"
rm -f "$R/etc/init.d/lightdm"
run "$LIGHTDM_HELPER" apply --root "$R" --kiosk yes --mask yes --systemctl "$FAKE"
assert_rc "SysV rc links without init script: apply fails" 1
assert_contains "SysV rc links without init script: reports unmanaged path" \
    "without a managed /etc/init.d/lightdm"
assert_absent "SysV rc links without init script: no mask created" "$R/etc/systemd/system/lightdm.service"

R="$T/ldm-sysv-orphan"
make_debian_lightdm_fixture "$R"
rm -f "$R/usr/lib/systemd/system/lightdm.service"
run "$LIGHTDM_HELPER" apply --root "$R" --kiosk yes --mask yes --systemctl "$FAKE"
assert_rc "SysV layout without native unit: apply fails" 1
assert_contains "SysV layout without native unit: reports missing native unit" \
    "without the installed native lightdm.service"
assert_absent "SysV layout without native unit: no mask created" \
    "$R/etc/systemd/system/lightdm.service"

# ===========================================================================
# Per-user APPLaunch.service link repair
# ===========================================================================

echo "== user-service-link"
CUR_UID="$(id -u)"
CUR_GID="$(id -g)"

# 13. Preserve existing .config permissions/content and a correct link.
R="$T/link-preserve"
make_home_fixture "$R" "$CUR_UID" "$CUR_GID"
link_chain_dirs "$R" "$CUR_UID" "$CUR_GID"
chmod 0700 "$R/home/arduino/.config"
chmod 0750 "$R/home/arduino/.config/systemd"
printf 'keep-me\n' >"$R/home/arduino/.config/settings.ini"
printf '{"theme":"dark"}\n' >"$R/home/arduino/settings.json"
ln -s /usr/lib/systemd/user/APPLaunch.service \
    "$R/home/arduino/.config/systemd/user/default.target.wants/APPLaunch.service"
run "$LINK_HELPER" apply --root "$R" --user arduino
assert_rc "link preserve: apply succeeds" 0
assert_eq "link preserve: .config mode 0700 preserved" "700" \
    "$(stat -c '%a' "$R/home/arduino/.config")"
assert_eq "link preserve: sibling dir mode 0750 preserved" "750" \
    "$(stat -c '%a' "$R/home/arduino/.config/systemd")"
assert_eq "link preserve: user file content preserved" "keep-me" \
    "$(cat "$R/home/arduino/.config/settings.ini")"
assert_eq "link preserve: other user file content preserved" '{"theme":"dark"}' \
    "$(cat "$R/home/arduino/settings.json")"
assert_link "link preserve: existing correct link kept" \
    "$R/home/arduino/.config/systemd/user/default.target.wants/APPLaunch.service" \
    "/usr/lib/systemd/user/APPLaunch.service"
assert_eq "link preserve: link owned by target UID:GID" "$CUR_UID:$CUR_GID" \
    "$(stat -c '%u:%g' "$R/home/arduino/.config/systemd/user/default.target.wants/APPLaunch.service")"
run "$LINK_HELPER" verify --root "$R" --user arduino
assert_rc "link preserve: verify accepts existing chain" 0

# 14. Missing directories are created with the user's ownership.
R="$T/link-create"
make_home_fixture "$R" "$CUR_UID" "$CUR_GID"
run "$LINK_HELPER" apply --root "$R" --user arduino
assert_rc "link create: apply succeeds on empty home" 0
assert_link "link create: enable link created" \
    "$R/home/arduino/.config/systemd/user/default.target.wants/APPLaunch.service" \
    "/usr/lib/systemd/user/APPLaunch.service"
assert_eq "link create: created parent dirs owned by user" \
    "$CUR_UID:$CUR_GID $CUR_UID:$CUR_GID $CUR_UID:$CUR_GID $CUR_UID:$CUR_GID" \
    "$(stat -c '%u:%g' "$R/home/arduino/.config" "$R/home/arduino/.config/systemd" \
        "$R/home/arduino/.config/systemd/user" "$R/home/arduino/.config/systemd/user/default.target.wants" | tr '\n' ' ' | sed 's/ $//')"
run "$LINK_HELPER" verify --root "$R" --user arduino
assert_rc "link create: verify accepts created chain" 0

# 15. Regular file and unknown symlink at the link path are refused.
R="$T/link-regular-file"
make_home_fixture "$R" "$CUR_UID" "$CUR_GID"
link_chain_dirs "$R" "$CUR_UID" "$CUR_GID"
echo "user content" >"$R/home/arduino/.config/systemd/user/default.target.wants/APPLaunch.service"
run "$LINK_HELPER" apply --root "$R" --user arduino
assert_rc "regular file conflict: apply fails" 1
assert_contains "regular file conflict: reports refusal" "refusing to overwrite non-symlink"
assert_eq "regular file conflict: file content preserved" "user content" \
    "$(cat "$R/home/arduino/.config/systemd/user/default.target.wants/APPLaunch.service")"
run "$LINK_HELPER" verify --root "$R" --user arduino
assert_rc "regular file conflict: verify fails" 1

R="$T/link-unknown-symlink"
make_home_fixture "$R" "$CUR_UID" "$CUR_GID"
link_chain_dirs "$R" "$CUR_UID" "$CUR_GID"
ln -s /tmp/other-app.service \
    "$R/home/arduino/.config/systemd/user/default.target.wants/APPLaunch.service"
run "$LINK_HELPER" apply --root "$R" --user arduino
assert_rc "unknown symlink conflict: apply fails" 1
assert_contains "unknown symlink conflict: reports target" "unknown APPLaunch.service symlink target"
assert_link "unknown symlink conflict: link untouched" \
    "$R/home/arduino/.config/systemd/user/default.target.wants/APPLaunch.service" "/tmp/other-app.service"

# 16. Parent symlinks escaping the home directory are refused without writes.
R="$T/link-escape-rel"
make_home_fixture "$R" "$CUR_UID" "$CUR_GID"
mkdir -p "$R/tmp/outside"
ln -s ../../tmp/outside "$R/home/arduino/.config"
run "$LINK_HELPER" apply --root "$R" --user arduino
assert_rc "relative escaping parent symlink: apply fails" 1
assert_contains "relative escaping parent symlink: reports escape" "parent symlink escapes the user home"
assert_absent "relative escaping parent symlink: no link created outside home" \
    "$R/tmp/outside/systemd/user/default.target.wants/APPLaunch.service"
assert_link "relative escaping parent symlink: symlink untouched" \
    "$R/home/arduino/.config" "../../tmp/outside"

R="$T/link-escape-abs"
make_home_fixture "$R" "$CUR_UID" "$CUR_GID"
ln -s /etc "$R/home/arduino/.config"
run "$LINK_HELPER" apply --root "$R" --user arduino
assert_rc "absolute escaping parent symlink: apply fails" 1
assert_contains "absolute escaping parent symlink: reports escape" "parent symlink escapes the user home"
assert_absent "absolute escaping parent symlink: no /etc/systemd/user created" \
    "$R/etc/systemd/user/default.target.wants/APPLaunch.service"

# 17. In-home parent symlinks are allowed and preserved.
R="$T/link-inhome"
make_home_fixture "$R" "$CUR_UID" "$CUR_GID"
mkdir -p "$R/home/arduino/dotfiles/config"
chown "$CUR_UID:$CUR_GID" "$R/home/arduino/dotfiles" "$R/home/arduino/dotfiles/config"
ln -s dotfiles/config "$R/home/arduino/.config"
run "$LINK_HELPER" apply --root "$R" --user arduino
assert_rc "in-home parent symlink: apply succeeds" 0
assert_link "in-home parent symlink: .config symlink preserved" "$R/home/arduino/.config" "dotfiles/config"
assert_link "in-home parent symlink: link created under resolved target" \
    "$R/home/arduino/dotfiles/config/systemd/user/default.target.wants/APPLaunch.service" \
    "/usr/lib/systemd/user/APPLaunch.service"
run "$LINK_HELPER" verify --root "$R" --user arduino
assert_rc "in-home parent symlink: verify succeeds" 0

# 18. Non-traversable existing directory is not chmod/chown'ed and fails.
R="$T/link-bad-mode"
make_home_fixture "$R" "$CUR_UID" "$CUR_GID"
link_chain_dirs "$R" "$CUR_UID" "$CUR_GID"
chmod 0600 "$R/home/arduino/.config"
run "$LINK_HELPER" apply --root "$R" --user arduino
assert_rc "non-traversable .config: apply fails" 1
assert_eq "non-traversable .config: mode not modified" "600" \
    "$(stat -c '%a' "$R/home/arduino/.config")"
assert_absent "non-traversable .config: link not created" \
    "$R/home/arduino/.config/systemd/user/default.target.wants/APPLaunch.service"
chmod 0700 "$R/home/arduino/.config"

# 19. verify works when the mount root itself is the home directory (HOME_MNT).
H="$T/home-mount"
mkdir -p "$H"
chown "$CUR_UID:$CUR_GID" "$H"
run "$LINK_HELPER" apply --root "$H" --uid "$CUR_UID" --gid "$CUR_GID" --home /
assert_rc "home mount root: apply with --home / succeeds" 0
run "$LINK_HELPER" verify --root "$H" --uid "$CUR_UID" --gid "$CUR_GID" --home /
assert_rc "home mount root: verify with --home / succeeds" 0
assert_link "home mount root: link at root .config" \
    "$H/.config/systemd/user/default.target.wants/APPLaunch.service" \
    "/usr/lib/systemd/user/APPLaunch.service"

R="$T/link-home-owner"
make_home_fixture "$R" "$CUR_UID" "$CUR_GID"
chmod 0755 "$R/home/arduino"
run "$LINK_HELPER" verify --root "$R" \
    --uid "$((CUR_UID + 1))" --gid "$((CUR_GID + 1))" --home /home/arduino
assert_rc "home owner mismatch: verify fails" 1
assert_contains "home owner mismatch: verify reports home owner" \
    "home directory /home/arduino is owned by $CUR_UID:$CUR_GID, expected $((CUR_UID + 1)):$((CUR_GID + 1))"
run "$LINK_HELPER" apply --root "$R" \
    --uid "$((CUR_UID + 1))" --gid "$((CUR_GID + 1))" --home /home/arduino
assert_rc "home owner mismatch: apply fails" 1
assert_contains "home owner mismatch: apply refuses wrong owner" "home directory is owned by"
assert_absent "home owner mismatch: no link written" \
    "$R/home/arduino/.config/systemd/user/default.target.wants/APPLaunch.service"

# ===========================================================================
# /tmp preservation and private staging
# ===========================================================================

echo "== staging /tmp"
R="$T/staging-existing"
mkdir -p "$R/tmp"
chmod 1777 "$R/tmp"
run_stdout "$STAGING_HELPER" prepare --root "$R"
assert_rc "existing /tmp 1777: prepare succeeds" 0
STAGE_PATH="$LAST_OUT"
assert_eq "existing /tmp 1777: mode preserved" "1777" "$(stat -c '%a' "$R/tmp")"
assert_eq "staging dir: private 0700" "700" "$(stat -c '%a' "$STAGE_PATH")"
case "$STAGE_PATH" in
    "$R"/tmp/unoq-launcher.*) pass "staging dir: lives under image /tmp" ;;
    *) fail "staging dir: unexpected path $STAGE_PATH" ;;
esac
printf 'payload\n' >"$STAGE_PATH/payload"
run "$STAGING_HELPER" cleanup --root "$R" --dir "$STAGE_PATH"
assert_rc "staging cleanup: succeeds" 0
assert_absent "staging cleanup: directory removed" "$STAGE_PATH"
assert_eq "staging cleanup: /tmp still mode 1777" "1777" "$(stat -c '%a' "$R/tmp")"

R="$T/staging-missing"
mkdir -p "$R"
run_stdout "$STAGING_HELPER" prepare --root "$R"
assert_rc "missing /tmp: prepare creates it" 0
STAGE_PATH="$LAST_OUT"
assert_eq "missing /tmp: created with mode 1777" "1777" "$(stat -c '%a' "$R/tmp")"
assert_eq "missing /tmp: staging mode 0700" "700" "$(stat -c '%a' "$STAGE_PATH")"
run "$STAGING_HELPER" cleanup --root "$R" --dir "$STAGE_PATH"
assert_rc "missing /tmp: cleanup succeeds" 0
assert_eq "missing /tmp: /tmp stays 1777 after cleanup" "1777" "$(stat -c '%a' "$R/tmp")"

R="$T/staging-stale"
mkdir -p "$R/tmp/unoq-launcher.stale" "$R/tmp/unoq-launcher-work.stale" \
    "$R/tmp/unoq-adb-guard"
chmod 1777 "$R/tmp"
echo stale >"$R/tmp/unoq-applaunch.deb"
run_stdout "$STAGING_HELPER" prepare --root "$R"
assert_rc "stale staging entries: prepare succeeds" 0
STAGE_PATH="$LAST_OUT"
assert_absent "stale staging entries: old stage dir removed" "$R/tmp/unoq-launcher.stale"
assert_absent "stale staging entries: old work dir removed" "$R/tmp/unoq-launcher-work.stale"
assert_absent "stale staging entries: legacy deb copy removed" "$R/tmp/unoq-applaunch.deb"
assert_present "stale staging entries: ADB recovery guard preserved" "$R/tmp/unoq-adb-guard"
run "$STAGING_HELPER" cleanup --root "$R" --dir "$STAGE_PATH"
assert_rc "stale staging entries: cleanup succeeds" 0
assert_present "stale staging entries: ADB recovery guard still preserved" "$R/tmp/unoq-adb-guard"

R="$T/staging-bad-mode"
mkdir -p "$R/tmp"
chmod 0755 "$R/tmp"
run "$STAGING_HELPER" prepare --root "$R"
assert_rc "existing /tmp 0755: prepare fails" 1
assert_contains "existing /tmp 0755: reports expected mode" "expected 1777"
assert_eq "existing /tmp 0755: mode not modified" "755" "$(stat -c '%a' "$R/tmp")"

R="$T/staging-symlink"
mkdir -p "$R/real-tmp"
ln -s real-tmp "$R/tmp"
before_tmp_mode="$(stat -c '%a' "$R/real-tmp")"
run "$STAGING_HELPER" prepare --root "$R"
assert_rc "/tmp symlink: prepare fails" 1
assert_contains "/tmp symlink: reports symlink" "/tmp is a symlink"
assert_eq "/tmp symlink: target untouched" "$before_tmp_mode" "$(stat -c '%a' "$R/real-tmp")"

R="$T/staging-cleanup-guard"
mkdir -p "$R/tmp" "$R/important"
chmod 1777 "$R/tmp"
echo keep >"$R/important/file"
run "$STAGING_HELPER" cleanup --root "$R" --dir "$R/important"
assert_rc "cleanup refuses path outside staging prefix" 1
assert_present "cleanup refusal: directory untouched" "$R/important/file"

R="$T/staging-cleanup-traversal"
mkdir -p "$R/tmp/unoq-launcher.keep" "$R/victim/unoq-launcher.victim"
chmod 1777 "$R/tmp"
echo keep >"$R/victim/unoq-launcher.victim/file"
run "$STAGING_HELPER" cleanup --root "$R" \
    --dir "$R/tmp/unoq-launcher.keep/../../victim/unoq-launcher.victim"
assert_rc "cleanup refuses .. traversal through staging prefix" 1
assert_contains "cleanup traversal: reports non-direct child" "non-direct child"
assert_present "cleanup traversal: victim directory untouched" "$R/victim/unoq-launcher.victim/file"
assert_present "cleanup traversal: staging prefix dir untouched" "$R/tmp/unoq-launcher.keep"

# ===========================================================================
# /etc/buildinfo idempotency and duplicate detection
# ===========================================================================

echo "== buildinfo"
B="$T/buildinfo"
cat >"$B" <<'EOF'
PRODUCT=unoq-product
UPSTREAM_VERSION=20261109-806
CPQ_REPO=old-repo
CPQ_COMMIT=old-commit
CPQ_KVERS=old-kver
CPQ_PATCHES=old-patch
CPQ_EFI_DTB=/dtb/old.dtb
CPQ_EFI_ENTRY=old.conf
CPQ_EFI_VIDEO=video=old
CPQ_BOOT_TIMEOUT=0
CPQ_STOCK_ENTRY=old-stock.conf
LAUNCHER_ADBD_BEFORE=enabled
LAUNCHER_ADBD_AFTER=enabled
LAUNCHER_ADB_KEYS_BEFORE=absent
LAUNCHER_ADB_KEYS_AFTER=absent
LAUNCHER_PLATFORM=cardputerq
LAUNCHER_LIGHTDM_STATE=disabled
LAUNCHER_LIGHTDM_PREMASKED=no
LAUNCHER_PACKAGE=applaunch
LAUNCHER_KIOSK=yes
LAUNCHER_MASK_LIGHTDM=yes
LAUNCHER_FIRSTBOOT=old-firstboot
LAUNCHER_KEYBOARD_GUIDE_VERSION=old-keyboard-guide
LAUNCHER_APPS=old-apps
LAUNCHER_APPS_MANIFEST_SHA256=old-manifest-sha
LAUNCHER_APPS_COMPAT=old-compat
EOF
# Simulate stage 25 rerun: replace only CPQ driver keys, preserve CPQ_EFI_*.
buildinfo_compose "$B" "$BUILDINFO_CPQ_DRIVER_DROP" \
    "CPQ_REPO=new-repo" "CPQ_COMMIT=new-commit" "CPQ_KVERS=new-kver" "CPQ_PATCHES=none" >"$B.tmp"
mv -f "$B.tmp" "$B"
assert_eq "CPQ_* rerun: CPQ_REPO replaced once" "1" "$(grep -c '^CPQ_REPO=' "$B")"
assert_eq "CPQ_* rerun: CPQ_COMMIT updated" "new-commit" "$(buildinfo_value "$B" CPQ_COMMIT)"
assert_eq "CPQ_* rerun: CPQ_EFI_DTB preserved" "/dtb/old.dtb" "$(buildinfo_value "$B" CPQ_EFI_DTB)"
assert_eq "CPQ_* rerun: CPQ_EFI_VIDEO preserved" "video=old" "$(buildinfo_value "$B" CPQ_EFI_VIDEO)"
assert_eq "CPQ_* rerun: no duplicate keys" "" "$(buildinfo_duplicate_keys "$B")"

# Simulate stage 26 rerun from a file with duplicated EFI keys: replace the
# EFI group, keep the driver keys and leave one copy of each EFI key.
cat >>"$B" <<'EOF'
CPQ_EFI_DTB=/dtb/old2.dtb
CPQ_EFI_VIDEO=video=DSI-1:320x170-16
EOF
buildinfo_compose "$B" "$BUILDINFO_CPQ_EFI_DROP" \
    "CPQ_EFI_DTB=/dtb/qcom/qrb2210-arduino-imola-cardputerzeroq.dtb" \
    "CPQ_EFI_ENTRY=cardputerzeroq.conf" \
    "CPQ_EFI_VIDEO=video=DSI-1:320x170-16" \
    "CPQ_BOOT_TIMEOUT=0" \
    "CPQ_STOCK_ENTRY=old-stock.conf" >"$B.tmp"
mv -f "$B.tmp" "$B"
assert_eq "EFI rerun: duplicated CPQ_EFI_DTB replaced once" "1" "$(grep -c '^CPQ_EFI_DTB=' "$B")"
assert_eq "EFI rerun: duplicated CPQ_EFI_VIDEO replaced once" "1" "$(grep -c '^CPQ_EFI_VIDEO=' "$B")"
assert_eq "EFI rerun: new DTB recorded" "/dtb/qcom/qrb2210-arduino-imola-cardputerzeroq.dtb" "$(buildinfo_value "$B" CPQ_EFI_DTB)"
assert_eq "EFI rerun: video option recorded" "video=DSI-1:320x170-16" "$(buildinfo_value "$B" CPQ_EFI_VIDEO)"
assert_eq "EFI rerun: driver key preserved" "new-commit" "$(buildinfo_value "$B" CPQ_COMMIT)"
assert_eq "EFI rerun: no duplicate keys" "" "$(buildinfo_duplicate_keys "$B")"

# Simulate install-in-chroot rerun: replace both ADBD_* and ADB_KEYS_* plus platform/LightDM.
buildinfo_compose "$B" "$BUILDINFO_LAUNCHER_RUNTIME_DROP" \
    "LAUNCHER_PLATFORM=cardputerq" \
    "LAUNCHER_LIGHTDM_STATE=masked" \
    "LAUNCHER_LIGHTDM_PREMASKED=no" \
    "LAUNCHER_ADBD_BEFORE=enabled" \
    "LAUNCHER_ADBD_AFTER=enabled" \
    "LAUNCHER_ADB_KEYS_BEFORE=absent" \
    "LAUNCHER_ADB_KEYS_AFTER=absent" >"$B.tmp"
mv -f "$B.tmp" "$B"
buildinfo_compose "$B" "$BUILDINFO_LAUNCHER_RUNTIME_DROP" \
    "LAUNCHER_PLATFORM=cardputerq" \
    "LAUNCHER_LIGHTDM_STATE=masked" \
    "LAUNCHER_LIGHTDM_PREMASKED=no" \
    "LAUNCHER_ADBD_BEFORE=enabled" \
    "LAUNCHER_ADBD_AFTER=enabled" \
    "LAUNCHER_ADB_KEYS_BEFORE=absent" \
    "LAUNCHER_ADB_KEYS_AFTER=absent" >"$B.tmp"
mv -f "$B.tmp" "$B"
assert_eq "runtime rerun: ADBD key appears once" "1" "$(grep -c '^LAUNCHER_ADBD_BEFORE=' "$B")"
assert_eq "runtime rerun: ADB_KEYS key appears once" "1" "$(grep -c '^LAUNCHER_ADB_KEYS_AFTER=' "$B")"
assert_eq "runtime rerun: LightDM key appears once" "1" "$(grep -c '^LAUNCHER_LIGHTDM_STATE=' "$B")"
assert_eq "runtime rerun: updated state recorded" "masked" "$(buildinfo_value "$B" LAUNCHER_LIGHTDM_STATE)"
assert_eq "runtime rerun: platform recorded" "cardputerq" "$(buildinfo_value "$B" LAUNCHER_PLATFORM)"
assert_eq "runtime rerun: host firstboot key preserved" "old-firstboot" "$(buildinfo_value "$B" LAUNCHER_FIRSTBOOT)"
assert_eq "runtime rerun: host keyboard-guide key preserved" "old-keyboard-guide" "$(buildinfo_value "$B" LAUNCHER_KEYBOARD_GUIDE_VERSION)"
assert_eq "runtime rerun: no duplicate keys" "" "$(buildinfo_duplicate_keys "$B")"

# Simulate run.sh rerun: replace host keys, preserve runtime keys.
buildinfo_compose "$B" "$BUILDINFO_LAUNCHER_HOST_DROP" \
    "LAUNCHER_PACKAGE=applaunch" \
    "LAUNCHER_VERSION=0.6.112+cpq.2b9281f" \
    "LAUNCHER_KIOSK=yes" \
    "LAUNCHER_MASK_LIGHTDM=no" \
    "LAUNCHER_FIRSTBOOT=launchwizard" \
    "LAUNCHER_KEYBOARD_GUIDE_VERSION=1.0.1" \
    "LAUNCHER_APPS=camera=1.0.4-m5stack1" \
    "LAUNCHER_APPS_MANIFEST_SHA256=new-manifest-sha" \
    "LAUNCHER_APPS_COMPAT=cardputerq-raspi-utils-compat=0~unoq1" >"$B.tmp"
mv -f "$B.tmp" "$B"
assert_eq "host rerun: mask key updated" "no" "$(buildinfo_value "$B" LAUNCHER_MASK_LIGHTDM)"
assert_eq "host rerun: firstboot key updated once" "1" "$(grep -c '^LAUNCHER_FIRSTBOOT=' "$B")"
assert_eq "host rerun: firstboot updated" "launchwizard" "$(buildinfo_value "$B" LAUNCHER_FIRSTBOOT)"
assert_eq "host rerun: keyboard-guide key updated once" "1" "$(grep -c '^LAUNCHER_KEYBOARD_GUIDE_VERSION=' "$B")"
assert_eq "host rerun: keyboard-guide updated" "1.0.1" "$(buildinfo_value "$B" LAUNCHER_KEYBOARD_GUIDE_VERSION)"
assert_eq "host rerun: apps updated once" "1" "$(grep -c '^LAUNCHER_APPS=' "$B")"
assert_eq "host rerun: apps updated" "camera=1.0.4-m5stack1" "$(buildinfo_value "$B" LAUNCHER_APPS)"
assert_eq "host rerun: apps manifest sha updated" "new-manifest-sha" "$(buildinfo_value "$B" LAUNCHER_APPS_MANIFEST_SHA256)"
assert_eq "host rerun: apps compat updated" "cardputerq-raspi-utils-compat=0~unoq1" "$(buildinfo_value "$B" LAUNCHER_APPS_COMPAT)"
assert_eq "host rerun: runtime LightDM state preserved" "masked" "$(buildinfo_value "$B" LAUNCHER_LIGHTDM_STATE)"
assert_eq "host rerun: ADB state preserved" "enabled" "$(buildinfo_value "$B" LAUNCHER_ADBD_BEFORE)"
assert_eq "host rerun: CPQ keys preserved" "new-commit" "$(buildinfo_value "$B" CPQ_COMMIT)"
assert_eq "host rerun: no duplicate keys" "" "$(buildinfo_duplicate_keys "$B")"

# Duplicate detection reports every repeated key.
cat >"$B.dup" <<'EOF'
PRODUCT=unoq-product
LAUNCHER_LIGHTDM_STATE=masked
LAUNCHER_LIGHTDM_STATE=disabled
LAUNCHER_ADBD_BEFORE=enabled
LAUNCHER_ADBD_BEFORE=enabled
EOF
assert_eq "duplicate detection: lists duplicated keys" \
    "LAUNCHER_ADBD_BEFORE
LAUNCHER_LIGHTDM_STATE" "$(buildinfo_duplicate_keys "$B.dup")"
assert_eq "duplicate detection: clean file has none" "" "$(buildinfo_duplicate_keys "$B")"

# Missing file is treated as empty.
buildinfo_compose "$T/no-such-file" "$BUILDINFO_LAUNCHER_RUNTIME_DROP" "LAUNCHER_PLATFORM=cardputerq" >"$B.new"
assert_eq "missing buildinfo: compose writes new lines" "LAUNCHER_PLATFORM=cardputerq" "$(cat "$B.new")"

# ===========================================================================
# Platform marker symlink refusal
# ===========================================================================

echo "== platform marker"
R="$T/platform-dir-symlink"
mkdir -p "$R/etc" "$R/tmp/real"
ln -s ../tmp/real "$R/etc/applaunch"
run "$PLATFORM_HELPER" apply --root "$R"
assert_rc "platform parent symlink: apply fails" 1
assert_contains "platform parent symlink: reports symlink" "/etc/applaunch is a symlink"
assert_absent "platform parent symlink: target directory untouched" "$R/tmp/real/platform"

R="$T/platform-file-symlink"
mkdir -p "$R/etc/applaunch"
ln -s /tmp/evil "$R/etc/applaunch/platform"
run "$PLATFORM_HELPER" apply --root "$R"
assert_rc "platform marker symlink: apply fails" 1
assert_contains "platform marker symlink: reports symlink" "/etc/applaunch/platform is a symlink"
assert_link "platform marker symlink: link untouched" "$R/etc/applaunch/platform" "/tmp/evil"
assert_absent "platform marker symlink: no marker file written" "$R/etc/applaunch/platform.new"

# Valid apply/verify/idempotency using the fixture-only expected-owner override
# (production default remains root:root 0:0).
R="$T/platform-valid"
mkdir -p "$R/etc"
chmod 0755 "$R" "$R/etc"
run env PLATFORM_TEST_OWNER="$CUR_UID:$CUR_GID" "$PLATFORM_HELPER" apply --root "$R"
assert_rc "platform valid: apply succeeds" 0
assert_contains "platform valid: reports written" "wrote /etc/applaunch/platform=cardputerq"
assert_eq "platform valid: marker owner" "$CUR_UID:$CUR_GID" \
    "$(stat -c '%u:%g' "$R/etc/applaunch/platform")"
assert_eq "platform valid: marker mode" "644" "$(stat -c '%a' "$R/etc/applaunch/platform")"
assert_eq "platform valid: marker content" "cardputerq" "$(cat "$R/etc/applaunch/platform")"
assert_eq "platform valid: marker is one line" "1" "$(wc -l <"$R/etc/applaunch/platform" | tr -d ' ')"
assert_eq "platform valid: /etc/applaunch mode" "755" "$(stat -c '%a' "$R/etc/applaunch")"
run env PLATFORM_TEST_OWNER="$CUR_UID:$CUR_GID" "$PLATFORM_HELPER" verify --root "$R"
assert_rc "platform valid: verify succeeds" 0
assert_contains "platform valid: verify reports expected owner" "owned by $CUR_UID:$CUR_GID"
assert_contains "platform valid: verify reports content" "content is the single line 'cardputerq'"
marker_before="$(stat -c '%i:%s:%Y' "$R/etc/applaunch/platform")"
run env PLATFORM_TEST_OWNER="$CUR_UID:$CUR_GID" "$PLATFORM_HELPER" apply --root "$R"
assert_rc "platform valid: second apply succeeds" 0
assert_contains "platform valid: second apply is idempotent" "existing platform marker is valid"
assert_eq "platform valid: marker unchanged on rerun" "$marker_before" \
    "$(stat -c '%i:%s:%Y' "$R/etc/applaunch/platform")"

# Both "cardputerq" and "cardputerq\n" are accepted by the launcher validators.
printf 'cardputerq' >"$R/etc/applaunch/platform"
chmod 0644 "$R/etc/applaunch/platform"
run env PLATFORM_TEST_OWNER="$CUR_UID:$CUR_GID" "$PLATFORM_HELPER" apply --root "$R"
assert_rc "platform no-newline: apply accepts canonical content" 0
run env PLATFORM_TEST_OWNER="$CUR_UID:$CUR_GID" "$PLATFORM_HELPER" verify --root "$R"
assert_rc "platform no-newline: verify accepts canonical content" 0

# NUL padding must be rejected: Bash command substitution alone would drop it.
printf 'cardputerq\0\n' >"$R/etc/applaunch/platform"
chmod 0644 "$R/etc/applaunch/platform"
run env PLATFORM_TEST_OWNER="$CUR_UID:$CUR_GID" "$PLATFORM_HELPER" apply --root "$R"
assert_rc "platform NUL: apply refuses to overwrite" 1
assert_contains "platform NUL: reports unexpected content" "unexpected content; refusing to overwrite"
assert_eq "platform NUL: marker bytes untouched" "12" "$(stat -c '%s' "$R/etc/applaunch/platform")"
assert_eq "platform NUL: marker still contains NUL" "1" \
    "$(LC_ALL=C tr -cd '\000' <"$R/etc/applaunch/platform" | wc -c | tr -d ' ')"
run env PLATFORM_TEST_OWNER="$CUR_UID:$CUR_GID" "$PLATFORM_HELPER" verify --root "$R"
assert_rc "platform NUL: verify fails" 1
assert_contains "platform NUL: verify reports content failure" "content is not the single line"

# CRLF is not accepted by the launcher C++/shell validators either.
printf 'cardputerq\r\n' >"$R/etc/applaunch/platform"
chmod 0644 "$R/etc/applaunch/platform"
run env PLATFORM_TEST_OWNER="$CUR_UID:$CUR_GID" "$PLATFORM_HELPER" apply --root "$R"
assert_rc "platform CRLF: apply refuses to overwrite" 1
assert_contains "platform CRLF: reports unexpected content" "unexpected content; refusing to overwrite"
run env PLATFORM_TEST_OWNER="$CUR_UID:$CUR_GID" "$PLATFORM_HELPER" verify --root "$R"
assert_rc "platform CRLF: verify fails" 1

# ===========================================================================
# LaunchWizard first-boot unit and config invariants
# ===========================================================================

echo "== LaunchWizard first-boot unit"
LW_UNIT_SRC="$REPO_ROOT/stages/27-launcher/files/LaunchWizard.service"
assert_present "LaunchWizard unit fixture exists" "$LW_UNIT_SRC"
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
    "Environment=LV_LINUX_KEYBOARD_DEVICE=/dev/input/by-path/platform-4a80000.spi-cs-0-platform-4a80000.spi:spidev@0:i2c-event" \
    "ExecStart=/usr/share/APPLaunch/bin/LaunchWizard" \
    "WorkingDirectory=/usr/share/APPLaunch" \
    "Restart=on-failure" \
    "RestartSec=1" \
    "StartLimitInterval=0" \
    "WantedBy=multi-user.target"; do
    if grep -Fq -- "$needle" "$LW_UNIT_SRC"; then
        pass "LaunchWizard unit contains: $needle"
    else
        fail "LaunchWizard unit missing: $needle"
    fi
done
if grep -Eiq 'plymouth|lightdm|display-manager' "$LW_UNIT_SRC"; then
    fail "LaunchWizard unit references Plymouth/LightDM/display-manager"
else
    pass "LaunchWizard unit has no Plymouth/LightDM/display-manager reference"
fi
if [ "$(stat -c '%a' "$LW_UNIT_SRC" 2>/dev/null || true)" = "644" ]; then
    pass "LaunchWizard unit fixture mode is 0644"
else
    fail "LaunchWizard unit fixture mode is $(stat -c '%a' "$LW_UNIT_SRC" 2>/dev/null || echo unknown), expected 644"
fi

echo "== CardputerQ graphical console unit"
CG_UNIT_SRC="$REPO_ROOT/stages/27-launcher/files/cardputerq-console-gui.service"
assert_present "console-gui unit fixture exists" "$CG_UNIT_SRC"
for needle in \
    "[Unit]" \
    "Description=CardputerQ graphical console setup (VT9 + KD_GRAPHICS)" \
    "After=local-fs.target" \
    "Before=user@1000.service LaunchWizard.service" \
    "[Service]" \
    "Type=oneshot" \
    "RemainAfterExit=yes" \
    "ExecStart=/usr/bin/chvt 9" \
    "ExecStart=/usr/bin/python3 -c 'import fcntl,os; fcntl.ioctl(os.open(\"/dev/tty9\", os.O_RDWR), 0x4B3A, 1)'" \
    "WantedBy=multi-user.target"; do
    if grep -Fq -- "$needle" "$CG_UNIT_SRC"; then
        pass "console-gui unit contains: $needle"
    else
        fail "console-gui unit missing: $needle"
    fi
done
if [ "$(stat -c '%a' "$CG_UNIT_SRC" 2>/dev/null || true)" = "644" ]; then
    pass "console-gui unit fixture mode is 0644"
else
    fail "console-gui unit fixture mode is $(stat -c '%a' "$CG_UNIT_SRC" 2>/dev/null || echo unknown), expected 644"
fi

echo "== LaunchWizard config invariants"
CFG_PROBE="$(bash -c '
set -euo pipefail
source "$1"
[ "$LAUNCHER_USER" = "arduino" ]
[ "$LAUNCHER_DEFAULT_PASSWORD" = "arduino" ]
[ "$KEYBOARD_GUIDE_ENABLE" = "yes" ]
[ -n "$KEYBOARD_GUIDE_VERSION" ]
[[ "$KEYBOARD_GUIDE_SHA256" =~ ^[0-9a-f]{64}$ ]]
[ "$KEYBOARD_GUIDE_DEVICE" = "/dev/input/by-path/platform-4a80000.spi-cs-0-platform-4a80000.spi:spidev@0:i2c-event" ]
case "$KEYBOARD_GUIDE_URL" in
    *"/v${KEYBOARD_GUIDE_VERSION}/m5cardputerzero-keyboard-guide_${KEYBOARD_GUIDE_VERSION}_m5stack1_arm64.deb") ;;
    *) exit 1 ;;
esac
printf "ok\n"
' _ "$REPO_ROOT/config/build.conf" 2>&1 || true)"
assert_eq "config once: LaunchWizard Q account and Keyboard-Guide pin are consistent" \
    "ok" "$CFG_PROBE"

# ===========================================================================
# Root path helpers
# ===========================================================================

echo "== rootpath"
R="$T/rootpath"
mkdir -p "$R/home/arduino/dotfiles" "$R/etc"
ln -s dotfiles "$R/home/arduino/.config"
assert_eq "root_resolve_path follows relative in-root symlink" \
    "/home/arduino/dotfiles" "$(root_resolve_path "$R" "/home/arduino/.config")"
ln -s /etc "$R/home/arduino/abs"
assert_eq "root_resolve_path keeps absolute guest target inside ROOT" \
    "/etc" "$(root_resolve_path "$R" "/home/arduino/abs")"
ln -s ../../../etc "$R/home/arduino/escape"
if root_resolve_path "$R" "/home/arduino/escape" >/dev/null 2>&1; then
    fail "root_resolve_path rejects escaping above root"
else
    pass "root_resolve_path rejects escaping above root"
fi
if root_path_under /home/arduino /etc; then
    fail "root_path_under rejects outside path"
else
    pass "root_path_under rejects outside path"
fi
if root_path_under /home/arduino /home/arduino/.config; then
    pass "root_path_under accepts child path"
else
    fail "root_path_under accepts child path"
fi
assert_eq "default.target relative path resolves to vendor target" \
    "/usr/lib/systemd/system/multi-user.target" \
    "$(root_lexical_target /etc/systemd/system/default.target \
        ../../../usr/lib/systemd/system/multi-user.target)"
assert_eq "default.target bare unit name resolves lexically under /etc" \
    "/etc/systemd/system/multi-user.target" \
    "$(root_lexical_target /etc/systemd/system/default.target multi-user.target)"

# ===========================================================================
# Disabled-stage verifier contract
# ===========================================================================

echo "== disabled verifier contract"
SB="$T/verifier-disabled"
mkdir -p "$SB/config" "$SB/lib" "$SB/tests"
sed -E -e 's/^CPQ_ENABLE=.*/CPQ_ENABLE="no"/' \
    -e 's/^LAUNCHER_ENABLE=.*/LAUNCHER_ENABLE="no"/' \
    "$REPO_ROOT/config/build.conf" >"$SB/config/build.conf"
cp "$REPO_ROOT/lib/buildinfo.sh" "$REPO_ROOT/lib/rootpath.sh" "$SB/lib/"
for verifier in verify-driver.sh verify-launcher.sh verify-efi.sh; do
    install -m 0755 "$REPO_ROOT/tests/$verifier" "$SB/tests/$verifier"
done
assert_eq "verifier sandbox: config disables CPQ" \
    'CPQ_ENABLE="no"' "$(grep '^CPQ_ENABLE=' "$SB/config/build.conf")"
assert_eq "verifier sandbox: config disables launcher" \
    'LAUNCHER_ENABLE="no"' "$(grep '^LAUNCHER_ENABLE=' "$SB/config/build.conf")"

for verifier in verify-driver.sh verify-launcher.sh verify-efi.sh; do
    run env -u VERIFY_ALLOW_DISABLED "$SB/tests/$verifier"
    assert_rc "$verifier: disabled stage fails by default" 1
    assert_contains "$verifier: default failure explains opt-in" \
        "refusing to report a skipped"
    run "$SB/tests/$verifier" --allow-disabled
    assert_rc "$verifier: --allow-disabled skips explicitly" 0
    assert_contains "$verifier: --allow-disabled message" "explicitly skipped"
    run env VERIFY_ALLOW_DISABLED=1 "$SB/tests/$verifier"
    assert_rc "$verifier: VERIFY_ALLOW_DISABLED=1 skips explicitly" 0
done
run "$SB/tests/verify-launcher.sh" --unknown-option
assert_rc "verify-launcher: unknown option rejected" 2
assert_contains "verify-launcher: unknown option message" "unknown option"
run "$SB/tests/verify-driver.sh" --allow-disabled /no/such/image
assert_rc "verify-driver: --allow-disabled accepts positional image" 0
run "$SB/tests/verify-launcher.sh" --allow-disabled --require-q-capabilities
assert_rc "verify-launcher: --require-q-capabilities option parses" 0

# ===========================================================================
# CardputerZero app manifest (latest-release inputs)
# ===========================================================================

echo "== apps manifest"
APPS_MANIFEST="$REPO_ROOT/stages/27-launcher/apps.tsv"
assert_present "apps manifest exists" "$APPS_MANIFEST"
if [ -f "$APPS_MANIFEST" ]; then
    app_rows=0
    while IFS=$'\t' read -r app_pkg app_repo app_prefix app_bin app_desktop app_extra ||
        [ -n "${app_pkg:-}" ]; do
        case "$app_pkg" in
            '' | \#*) continue ;;
        esac
        app_rows=$((app_rows + 1))
        assert_eq "apps manifest row $app_rows: five columns" "" "${app_extra:-}"
        assert_ne "apps manifest row $app_rows: package set" "" "$app_pkg"
        if [[ "$app_repo" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]]; then
            pass "apps manifest row $app_rows: GitHub repository"
        else
            fail "apps manifest row $app_rows: bad repository: $app_repo"
        fi
        if [[ "$app_prefix" =~ ^[A-Za-z0-9._+-]+_$ ]]; then
            pass "apps manifest row $app_rows: asset prefix"
        else
            fail "apps manifest row $app_rows: bad asset prefix: $app_prefix"
        fi
        if [ -n "$app_bin" ] && [ "${app_bin#/}" = "$app_bin" ]; then
            pass "apps manifest row $app_rows: binary path"
        else
            fail "apps manifest row $app_rows: bad binary path: $app_bin"
        fi
        if [ -n "$app_desktop" ] && [ "${app_desktop#/}" = "$app_desktop" ]; then
            pass "apps manifest row $app_rows: desktop path"
        else
            fail "apps manifest row $app_rows: bad desktop path: $app_desktop"
        fi
    done <"$APPS_MANIFEST"
    assert_eq "apps manifest row count" "13" "$app_rows"
fi

# Exercise Git retries without network access or real delays.
check_git_retry() (
    source "$REPO_ROOT/lib/git-retry.sh"
    attempts=0
    git() {
        attempts=$((attempts + 1))
        [ "$*" = "fetch origin pinned" ] || return 1
        [ "$attempts" -ge "$succeed_at" ] || return 128
    }
    sleep() { :; }
    succeed_at="$1"
    result=0
    git_retry fetch origin pinned || result=$?
    echo "$attempts:$result"
)
run_stdout check_git_retry 1
assert_eq "git retry: no extra requests on success" "1:0" "$LAST_OUT"
run_stdout check_git_retry 3
assert_eq "git retry: transient failure recovers" "3:0" "$LAST_OUT"
run_stdout check_git_retry 5
assert_eq "git retry: persistent error propagates" "4:128" "$LAST_OUT"

# --- latest release resolution ----------------------------------------------

echo "== release resolver"
RESOLVER="$REPO_ROOT/stages/27-launcher/resolve-release.py"
assert_present "release resolver exists" "$RESOLVER"
if [ -f "$RESOLVER" ]; then
    cat >"$T/releases.json" <<'EOF'
{
  "tag_name": "v2.0.0",
  "draft": false,
  "prerelease": false,
  "published_at": "2026-12-01T00:00:00Z",
  "assets": [
    {
      "name": "Camera_2.0.0_m5stack1_arm64.deb",
      "browser_download_url": "https://github.com/CardputerZero/Camera/releases/download/v2.0.0/Camera_2.0.0_m5stack1_arm64.deb",
      "digest": "sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    }
  ]
}
EOF
    run_stdout python3 "$RESOLVER" "$T/releases.json" "Camera_"
    assert_rc "release resolver: selects latest stable asset" 0
    assert_eq "release resolver: output name, URL, digest and tag" \
        "Camera_2.0.0_m5stack1_arm64.deb	https://github.com/CardputerZero/Camera/releases/download/v2.0.0/Camera_2.0.0_m5stack1_arm64.deb	aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa	v2.0.0" \
        "$LAST_OUT"

    for flag in draft prerelease; do
        sed "s/\"$flag\": false/\"$flag\": true/" "$T/releases.json" >"$T/invalid-release.json"
        run python3 "$RESOLVER" "$T/invalid-release.json" "Camera_"
        assert_rc "release resolver: rejects $flag" 2
    done
    { echo '['; cat "$T/releases.json"; echo ']'; } >"$T/history.json"
    run python3 "$RESOLVER" "$T/history.json" "Camera_"
    assert_rc "release resolver: rejects release history even with a matching asset" 2

    cat >"$T/releases-nodigest.json" <<'EOF'
{
  "tag_name": "v1.0.4",
  "draft": false,
  "prerelease": false,
  "published_at": "2026-11-01T00:00:00Z",
  "assets": [
    {
      "name": "Camera_1.0.4_m5stack1_arm64.deb",
      "browser_download_url": "https://github.com/CardputerZero/Camera/releases/download/v1.0.4/Camera_1.0.4_m5stack1_arm64.deb"
    }
  ]
}
EOF
    run_stdout python3 "$RESOLVER" "$T/releases-nodigest.json" "Camera_"
    assert_rc "release resolver: accepts a release without a digest" 0
    assert_eq "release resolver: placeholder for a missing digest" \
        "Camera_1.0.4_m5stack1_arm64.deb	https://github.com/CardputerZero/Camera/releases/download/v1.0.4/Camera_1.0.4_m5stack1_arm64.deb	-	v1.0.4" \
        "$LAST_OUT"

    cat >"$T/releases-none.json" <<'EOF'
{
  "tag_name": "v1.0.0",
  "draft": false,
  "prerelease": false,
  "published_at": "2026-11-01T00:00:00Z",
  "assets": [
    {
      "name": "Other_1.0.0_m5stack1_arm64.deb",
      "browser_download_url": "https://github.com/CardputerZero/Camera/releases/download/v1.0.0/Other_1.0.0_m5stack1_arm64.deb"
    }
  ]
}
EOF
    run python3 "$RESOLVER" "$T/releases-none.json" "Camera_"
    assert_rc "release resolver: rejects a release without a matching asset" 2
    assert_contains "release resolver: names the unmatched prefix" "latest release has no asset matching Camera_"

    cat >"$T/releases-ambiguous.json" <<'EOF'
{
  "tag_name": "v1.0.0",
  "draft": false,
  "prerelease": false,
  "published_at": "2026-11-01T00:00:00Z",
  "assets": [
    {
      "name": "Camera_1.0.0_m5stack1_arm64.deb",
      "browser_download_url": "https://github.com/CardputerZero/Camera/releases/download/v1.0.0/Camera_1.0.0_m5stack1_arm64.deb"
    },
    {
      "name": "Camera_1.0.1_m5stack1_arm64.deb",
      "browser_download_url": "https://github.com/CardputerZero/Camera/releases/download/v1.0.0/Camera_1.0.1_m5stack1_arm64.deb"
    }
  ]
}
EOF
    run python3 "$RESOLVER" "$T/releases-ambiguous.json" "Camera_"
    assert_rc "release resolver: rejects multiple matching assets" 2
    assert_contains "release resolver: reports the ambiguous release" "multiple assets matching"
fi

# --- summary ----------------------------------------------------------------

echo
echo "fixtures: passed=$PASS failed=$FAIL"
if [ "$FAIL" -ne 0 ]; then
    echo "FAIL: stage 27 fixture tests failed" >&2
    exit 1
fi
echo "PASS: stage 27 fixture tests"
