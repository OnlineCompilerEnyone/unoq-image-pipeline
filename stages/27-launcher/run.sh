#!/usr/bin/env bash
#
# 27-launcher: build or fetch the CardputerZero APPLaunch (launcher) arm64
# .deb and install it into the UNO Q rootfs.
#
# The launcher repository cross-compiles its five aarch64 projects on the
# x86_64 build host with aarch64-linux-gnu-gcc and packages them with
# scripts/build_cardputerzero_release_local.sh. This stage pins the launcher
# source (LAUNCHER_REF) and its package version (LAUNCHER_VERSION), or accepts
# a prebuilt package through LAUNCHER_DEB_FILE / LAUNCHER_DEB_URL+SHA256.
#
# The package is installed inside the arm64 chroot while the separate
# /home/arduino partition (HOME_PARTITION) is mounted at its real mountpoint,
# so the per-user systemd enable link and the launcher settings live on the
# home partition. Before dpkg the installer writes /etc/applaunch/platform
# (cardputerq) so the shared package skips Raspberry Pi migration logic. It
# also normalizes the upstream 1001:1001 ownership of /, /etc and /usr to
# root:root (systemd-tmpfiles/urm.service reject the unsafe path transition).
# In kiosk mode the Q first-boot flow is installed: the pinned Keyboard-Guide
# release deb (KEYBOARD_GUIDE_*) and LaunchWizard.service with the run-oobe /
# run-keyboard-guide markers, plus the arduino/arduino factory credentials that
# LaunchWizard's Q factory detection expects. The Q image policy is:
#   - ADB: preserve Arduino's adbd and /adb_keys byte/metadata-identically;
#     remove only CardputerZero's cardputer-adb-hotplug unit and links,
#   - first-release update lock: apt-mark hold applaunch and mask
#     applaunch-updater.service (normal system security updates stay on),
#   - dedicated cpq-network/cpq-rfkill groups and udev/polkit rules, plus the
#     upstream audio/video/input/gpiod groups for the launcher user,
#   - cpq-audio-gpio.service TimeoutStartSec=30s drop-in,
#   - kiosk mode (LAUNCHER_KIOSK=yes): LaunchWizard first boot (keyboard guide
#     -> account/password setup -> APPLaunch handoff), Keyboard-Guide deb
#     installation, disable LightDM and optionally mask it persistently
#     (LAUNCHER_MASK_LIGHTDM=yes, the default), set default.target to
#     multi-user.target, enable linger and order user@1000 after local-fs and
#     cpq-audio-gpio,
#   - LAUNCHER_KIOSK=no leaves LightDM, default.target, linger and the desktop
#     boot path untouched and skips LaunchWizard/Keyboard-Guide; the Q
#     markers/groups/rules/update lock still apply.
#
# In both kiosk and desktop mode the CardputerZero application release debs
# listed in stages/27-launcher/apps.tsv are installed (Recorder, Compass,
# Camera, FactoryTest, Files, Music, IR-Chat, Piano, IR-Remote, Cap CC1101
# SubG-Chat/NFC, Cap LoRa-1262/GPS). Each build resolves each repository's
# latest non-prerelease GitHub release, selects the single m5stack1 arm64 deb
# matching the manifest's asset prefix, verifies the GitHub SHA256 digest when
# provided and the package metadata, and records the resolved versions in
# LAUNCHER_APPS. GH_TOKEN/GITHUB_TOKEN (if set) authenticates the release API
# calls. Missing runtime dependencies are installed with apt inside the
# chroot; the Cap CC1101 packages' Raspberry Pi-only raspi-utils-*
# dependencies are satisfied by a local compatibility provider because their
# binaries only use libgpiod.
#
# The rootfs /tmp stays mode 1777; the package and helper scripts are staged
# in a private 0700 directory under it and removed on success and failure.
#
# Provenance is rewritten in /etc/buildinfo as LAUNCHER_* keys (idempotent on
# rerun; see lib/buildinfo.sh), including LAUNCHER_FIRSTBOOT and
# LAUNCHER_KEYBOARD_GUIDE_VERSION, plus LAUNCHER_APPS,
# LAUNCHER_APPS_MANIFEST_SHA256 and LAUNCHER_APPS_COMPAT.
#
set -euo pipefail

# shellcheck source=../../lib/common.sh
source "$REPO_ROOT/lib/common.sh"
# shellcheck source=../../lib/chroot.sh
source "$REPO_ROOT/lib/chroot.sh"
# shellcheck source=../../lib/buildinfo.sh
source "$REPO_ROOT/lib/buildinfo.sh"
source_state "$WORK_DIR/upstream.env"
source_state "$WORK_DIR/image.env"

if [ "${LAUNCHER_ENABLE:-yes}" != "yes" ]; then
    log "LAUNCHER_ENABLE=${LAUNCHER_ENABLE:-}; skipping APPLaunch launcher"
    exit 0
fi

require_cmd mount umount chroot mountpoint dpkg-deb sha256sum dumpe2fs awk sed find \
    install mktemp readlink tr cat dirname basename rm mkdir stat

LAUNCHER_USER="${LAUNCHER_USER:-arduino}"
LAUNCHER_DEFAULT_PASSWORD="${LAUNCHER_DEFAULT_PASSWORD:-}"
LAUNCHER_KIOSK="${LAUNCHER_KIOSK:-yes}"
LAUNCHER_MASK_LIGHTDM="${LAUNCHER_MASK_LIGHTDM:-yes}"
KEYBOARD_GUIDE_ENABLE="${KEYBOARD_GUIDE_ENABLE:-yes}"
KEYBOARD_GUIDE_VERSION="${KEYBOARD_GUIDE_VERSION:-}"
KEYBOARD_GUIDE_URL="${KEYBOARD_GUIDE_URL:-}"
KEYBOARD_GUIDE_SHA256="${KEYBOARD_GUIDE_SHA256:-}"
KEYBOARD_GUIDE_DEB_FILE="${KEYBOARD_GUIDE_DEB_FILE:-}"
KEYBOARD_GUIDE_DEVICE="${KEYBOARD_GUIDE_DEVICE:-}"
HOME_PARTITION="${HOME_PARTITION:-}"
[ -n "$LAUNCHER_USER" ] || die "LAUNCHER_USER is not set"
[ -n "${LAUNCHER_VERSION:-}" ] || die "LAUNCHER_VERSION is not set"
[ -n "$HOME_PARTITION" ] ||
    die "HOME_PARTITION is not set (needed for the launcher user's home and systemd link)"
case "$LAUNCHER_KIOSK" in
    yes | no) ;;
    *) die "LAUNCHER_KIOSK must be yes or no, got: $LAUNCHER_KIOSK" ;;
esac
case "$LAUNCHER_MASK_LIGHTDM" in
    yes | no) ;;
    *) die "LAUNCHER_MASK_LIGHTDM must be yes or no, got: $LAUNCHER_MASK_LIGHTDM" ;;
esac
case "$KEYBOARD_GUIDE_ENABLE" in
    yes | no) ;;
    *) die "KEYBOARD_GUIDE_ENABLE must be yes or no, got: $KEYBOARD_GUIDE_ENABLE" ;;
esac

# CardputerQ's LaunchWizard first-boot flow only treats the fixed arduino
# account with the arduino factory password as an unconfigured device; the
# wizard itself configures the password. Fail early instead of baking an image
# that would skip the wizard or fail its factory-credential detection.
if [ "$LAUNCHER_KIOSK" = yes ]; then
    [ "$LAUNCHER_USER" = "arduino" ] ||
        die "CardputerQ LaunchWizard first-boot flow requires LAUNCHER_USER=arduino, got: ${LAUNCHER_USER:-empty}"
    [ "$LAUNCHER_DEFAULT_PASSWORD" = "arduino" ] ||
        die "CardputerQ LaunchWizard first-boot flow requires LAUNCHER_DEFAULT_PASSWORD=arduino (LaunchWizard only treats arduino/arduino as factory state), got: ${LAUNCHER_DEFAULT_PASSWORD:-empty}"
    [ "$KEYBOARD_GUIDE_ENABLE" = "yes" ] ||
        die "CardputerQ LaunchWizard first-boot flow requires KEYBOARD_GUIDE_ENABLE=yes (use LAUNCHER_KIOSK=no to skip LaunchWizard and Keyboard-Guide), got: $KEYBOARD_GUIDE_ENABLE"
    [ -n "$KEYBOARD_GUIDE_VERSION" ] || die "KEYBOARD_GUIDE_VERSION is not set"
    [[ "$KEYBOARD_GUIDE_SHA256" =~ ^[0-9a-fA-F]{64}$ ]] ||
        die "KEYBOARD_GUIDE_SHA256 must be a 64-character hex digest"
    [[ "$KEYBOARD_GUIDE_DEVICE" =~ ^/dev/input/[A-Za-z0-9._:@+/-]+$ ]] ||
        die "KEYBOARD_GUIDE_DEVICE must be an absolute /dev/input path, got: ${KEYBOARD_GUIDE_DEVICE:-empty}"
fi

for helper in \
    "$STAGE_DIR/install-in-chroot.sh" \
    "$STAGE_DIR/lightdm-state.sh" \
    "$STAGE_DIR/user-service-link.sh" \
    "$STAGE_DIR/platform-marker.sh" \
    "$STAGE_DIR/staging.sh" \
    "$REPO_ROOT/lib/rootpath.sh" \
    "$REPO_ROOT/lib/buildinfo.sh" \
    "$STAGE_DIR/files/10-cardputerzeroq-backlight.rules" \
    "$STAGE_DIR/files/49-cpq-network.rules" \
    "$STAGE_DIR/files/99-cardputerq-rfkill.rules" \
    "$STAGE_DIR/files/applaunch-power.conf" \
    "$STAGE_DIR/files/40-cpq-timeout.conf" \
    "$STAGE_DIR/files/LaunchWizard.service" \
    "$STAGE_DIR/files/cardputerq-console-gui.service"; do
    [ -f "$helper" ] || die "missing stage 27 input: $helper"
done

# --- CardputerZero app definitions (latest release resolved per build) -------

APPS_MANIFEST="${LAUNCHER_APPS_MANIFEST:-stages/27-launcher/apps.tsv}"
case "$APPS_MANIFEST" in
    /*) ;;
    *) APPS_MANIFEST="$REPO_ROOT/$APPS_MANIFEST" ;;
esac
[ -f "$APPS_MANIFEST" ] || die "CardputerZero apps manifest not found: $APPS_MANIFEST"
[ -r "$APPS_MANIFEST" ] || die "CardputerZero apps manifest is not readable: $APPS_MANIFEST"

APPS_COMPAT_PACKAGE="cardputerq-raspi-utils-compat"
APPS_COMPAT_VERSION="0~unoq1"
APPS_MANIFEST_SHA256="$(sha256sum "$APPS_MANIFEST" | awk '{print $1}')"
APPS_COUNT=0
APPS_SUMMARY=""
APP_PACKAGES=()
APP_REPOS=()
APP_PREFIXES=()
APP_VERSIONS=()
APP_SHAS=()
APP_FILES=()
APP_BINARIES=()
APP_DESKTOPS=()
declare -A seen_app_packages=()

app_line_no=0
while IFS=$'\t' read -r app_pkg app_repo app_prefix app_bin app_desktop app_extra ||
    [ -n "${app_pkg:-}" ]; do
    app_line_no=$((app_line_no + 1))
    case "$app_pkg" in
        '' | \#*) continue ;;
    esac
    [ -z "${app_extra:-}" ] ||
        die "$APPS_MANIFEST:$app_line_no: expected 5 tab-separated columns"
    [ -n "$app_repo" ] && [ -n "$app_prefix" ] &&
        [ -n "$app_bin" ] && [ -n "$app_desktop" ] ||
        die "$APPS_MANIFEST:$app_line_no: expected package, GitHub repository, asset prefix, binary, desktop"
    [[ "$app_pkg" =~ ^[a-z0-9][a-z0-9+.-]*$ ]] ||
        die "$APPS_MANIFEST:$app_line_no: invalid package name: $app_pkg"
    case "$app_pkg" in
        applaunch | m5cardputerzero-keyboard-guide | "$APPS_COMPAT_PACKAGE")
            die "$APPS_MANIFEST:$app_line_no: reserved package name in apps manifest: $app_pkg"
            ;;
    esac
    [[ "$app_repo" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] ||
        die "$APPS_MANIFEST:$app_line_no: invalid GitHub repository (owner/name): $app_repo"
    [[ "$app_prefix" =~ ^[A-Za-z0-9._+-]+$ ]] ||
        die "$APPS_MANIFEST:$app_line_no: invalid release asset prefix: $app_prefix"
    case "$app_prefix" in
        *_ ) ;;
        *) die "$APPS_MANIFEST:$app_line_no: asset prefix must end with _: $app_prefix" ;;
    esac
    [[ "$app_bin" =~ ^[A-Za-z0-9._+@/-]+$ ]] && [ "${app_bin#/}" = "$app_bin" ] &&
        [[ "$app_bin" != *..* ]] ||
        die "$APPS_MANIFEST:$app_line_no: invalid binary path: $app_bin"
    [[ "$app_desktop" =~ ^[A-Za-z0-9._+@/-]+$ ]] && [ "${app_desktop#/}" = "$app_desktop" ] &&
        [[ "$app_desktop" != *..* ]] ||
        die "$APPS_MANIFEST:$app_line_no: invalid desktop path: $app_desktop"
    [ -z "${seen_app_packages[$app_pkg]:-}" ] ||
        die "$APPS_MANIFEST:$app_line_no: duplicate package: $app_pkg"
    seen_app_packages["$app_pkg"]=1

    APP_PACKAGES+=("$app_pkg")
    APP_REPOS+=("$app_repo")
    APP_PREFIXES+=("$app_prefix")
    APP_BINARIES+=("$app_bin")
    APP_DESKTOPS+=("$app_desktop")
    APPS_COUNT=$((APPS_COUNT + 1))
done <"$APPS_MANIFEST"
[ "$APPS_COUNT" -gt 0 ] || die "CardputerZero apps manifest is empty: $APPS_MANIFEST"

SUDO=()
if [ "$(id -u)" -ne 0 ]; then
    SUDO=(sudo)
fi

if [ "$(uname -m)" != "aarch64" ] && [ ! -e /proc/sys/fs/binfmt_misc/qemu-aarch64 ]; then
    die "arm64 binfmt is not registered (needed to run the installer in the chroot)"
fi

# --- Obtain the package on the build host -----------------------------------

DEB=""
LAUNCHER_SOURCE=""
LAUNCHER_REPO="prebuilt"
LAUNCHER_COMMIT="unknown"

if [ -n "${LAUNCHER_DEB_FILE:-}" ] && [ -n "${LAUNCHER_DEB_URL:-}" ]; then
    die "set only one of LAUNCHER_DEB_FILE and LAUNCHER_DEB_URL"
fi

if [ -n "${LAUNCHER_DEB_FILE:-}" ]; then
    case "$LAUNCHER_DEB_FILE" in
        /*) DEB="$LAUNCHER_DEB_FILE" ;;
        *) DEB="$REPO_ROOT/$LAUNCHER_DEB_FILE" ;;
    esac
    [ -f "$DEB" ] || die "LAUNCHER_DEB_FILE does not exist: $LAUNCHER_DEB_FILE"
    if [ -n "${LAUNCHER_SHA256:-}" ]; then
        expected_sha="$(printf '%s' "$LAUNCHER_SHA256" | tr '[:upper:]' '[:lower:]')"
        [[ "$expected_sha" =~ ^[0-9a-f]{64}$ ]] ||
            die "LAUNCHER_SHA256 must be a 64-character hex digest"
        actual_sha="$(sha256sum "$DEB" | awk '{print $1}')"
        [ "$actual_sha" = "$expected_sha" ] ||
            die "launcher package sha256 mismatch: expected $expected_sha, got $actual_sha"
    fi
    LAUNCHER_SOURCE="file"
    log "Using prebuilt launcher package: $DEB"
elif [ -n "${LAUNCHER_DEB_URL:-}" ]; then
    require_cmd curl
    expected_sha="${LAUNCHER_SHA256:-}"
    [ -n "$expected_sha" ] ||
        die "LAUNCHER_DEB_URL requires LAUNCHER_SHA256 (refusing an unverified download)"
    expected_sha="$(printf '%s' "$expected_sha" | tr '[:upper:]' '[:lower:]')"
    [[ "$expected_sha" =~ ^[0-9a-f]{64}$ ]] ||
        die "LAUNCHER_SHA256 must be a 64-character hex digest"

    filename="${LAUNCHER_DEB_URL##*/}"
    filename="${filename%%\?*}"
    case "$filename" in
        *.deb) ;;
        *) filename="applaunch_arm64.deb" ;;
    esac
    DEB_DIR="$WORK_DIR/launcher-deb"
    mkdir -p "$DEB_DIR"
    DEB="$DEB_DIR/$filename"
    if [ -f "$DEB" ] && [ "$(sha256sum "$DEB" | awk '{print $1}')" = "$expected_sha" ]; then
        log "Using cached launcher package: $DEB"
    else
        log "Downloading launcher package: $LAUNCHER_DEB_URL"
        curl -fsSL --retry 5 --retry-all-errors --connect-timeout 15 --max-time 600 \
            -o "$DEB.tmp" -L "$LAUNCHER_DEB_URL"
        actual_sha="$(sha256sum "$DEB.tmp" | awk '{print $1}')"
        if [ "$actual_sha" != "$expected_sha" ]; then
            rm -f "$DEB.tmp"
            die "launcher package sha256 mismatch: expected $expected_sha, got $actual_sha"
        fi
        mv -f "$DEB.tmp" "$DEB"
    fi
    LAUNCHER_SOURCE="url"
else
    [ -n "${LAUNCHER_REPO_URL:-}" ] || die "LAUNCHER_REPO_URL is not set"
    [ -n "${LAUNCHER_REF:-}" ] || die "LAUNCHER_REF is not set"

    LAUNCHER_SRC="${LAUNCHER_SRC_DIR:-$WORK_DIR/launcher-src}"
    LAUNCHER_OUT="$WORK_DIR/launcher-deb"
    LAUNCHER_GH_CACHE="${LAUNCHER_GH_CACHE:-${CACHE_DIR:-$REPO_ROOT/cache}/launcher-github-source}"
    SCONS_BIN="${LAUNCHER_SCONS:-${SCONS:-scons}}"

    log "Building APPLaunch $LAUNCHER_VERSION from $LAUNCHER_REPO_URL @ $LAUNCHER_REF"
    SCONS="$SCONS_BIN" \
        LAUNCHER_GH_CACHE="$LAUNCHER_GH_CACHE" \
        LAUNCHER_JOBS="${LAUNCHER_JOBS:-}" \
        bash "$STAGE_DIR/build-launcher.sh" \
        "$LAUNCHER_SRC" "$LAUNCHER_OUT" "$LAUNCHER_REPO_URL" "$LAUNCHER_REF" \
        "$LAUNCHER_VERSION" "${LAUNCHER_REVISION:-m5stack1}" "${LAUNCHER_CHANNEL:-cpq}"

    DEB="$(cat "$LAUNCHER_OUT/applaunch-package.path")"
    LAUNCHER_COMMIT="$(cat "$LAUNCHER_OUT/launcher-commit.txt")"
    LAUNCHER_SOURCE="source"
    LAUNCHER_REPO="$LAUNCHER_REPO_URL"
fi

[ -f "$DEB" ] || die "launcher package not found: $DEB"
dpkg-deb --info "$DEB" >/dev/null 2>&1 || die "not a valid Debian package: $DEB"

PKG_NAME="$(dpkg-deb -f "$DEB" Package)"
PKG_ARCH="$(dpkg-deb -f "$DEB" Architecture)"
PKG_VERSION="$(dpkg-deb -f "$DEB" Version)"
[ "$PKG_NAME" = "applaunch" ] ||
    die "unexpected launcher package name '$PKG_NAME' (expected applaunch)"
[ "$PKG_ARCH" = "arm64" ] ||
    die "unexpected launcher package architecture '$PKG_ARCH' (expected arm64)"
if [ "$PKG_VERSION" != "$LAUNCHER_VERSION" ]; then
    die "launcher package version '$PKG_VERSION' does not match LAUNCHER_VERSION '$LAUNCHER_VERSION'"
fi
DEB_SHA256="$(sha256sum "$DEB" | awk '{print $1}')"
log "APPLaunch package: $PKG_NAME $PKG_VERSION $PKG_ARCH (sha256 $DEB_SHA256)"

# --- Obtain Keyboard-Guide on the build host --------------------------------

KBD_GUIDE_DEB=""
KBD_GUIDE_NAME=""
KBD_GUIDE_ARCH=""
KBD_GUIDE_PKG_VERSION=""
if [ "$LAUNCHER_KIOSK" = yes ]; then
    expected_sha="$(printf '%s' "$KEYBOARD_GUIDE_SHA256" | tr '[:upper:]' '[:lower:]')"
    [[ "$expected_sha" =~ ^[0-9a-f]{64}$ ]] ||
        die "KEYBOARD_GUIDE_SHA256 must be a 64-character hex digest"
    if [ -n "$KEYBOARD_GUIDE_DEB_FILE" ]; then
        case "$KEYBOARD_GUIDE_DEB_FILE" in
            /*) KBD_GUIDE_DEB="$KEYBOARD_GUIDE_DEB_FILE" ;;
            *) KBD_GUIDE_DEB="$REPO_ROOT/$KEYBOARD_GUIDE_DEB_FILE" ;;
        esac
        [ -f "$KBD_GUIDE_DEB" ] ||
            die "KEYBOARD_GUIDE_DEB_FILE does not exist: $KEYBOARD_GUIDE_DEB_FILE"
        log "Using prebuilt Keyboard-Guide package: $KBD_GUIDE_DEB"
    else
        [ -n "$KEYBOARD_GUIDE_URL" ] ||
            die "KEYBOARD_GUIDE_URL is not set (or set KEYBOARD_GUIDE_DEB_FILE)"
        require_cmd curl
        filename="${KEYBOARD_GUIDE_URL##*/}"
        filename="${filename%%\?*}"
        case "$filename" in
            *.deb) ;;
            *) filename="m5cardputerzero-keyboard-guide_${KEYBOARD_GUIDE_VERSION}_arm64.deb" ;;
        esac
        KBD_GUIDE_DIR="$WORK_DIR/keyboard-guide-deb"
        mkdir -p "$KBD_GUIDE_DIR"
        KBD_GUIDE_DEB="$KBD_GUIDE_DIR/$filename"
        if [ -f "$KBD_GUIDE_DEB" ] &&
            [ "$(sha256sum "$KBD_GUIDE_DEB" | awk '{print $1}')" = "$expected_sha" ]; then
            log "Using cached Keyboard-Guide package: $KBD_GUIDE_DEB"
        else
            log "Downloading Keyboard-Guide package: $KEYBOARD_GUIDE_URL"
            if ! curl -fsSL --retry 5 --retry-all-errors --connect-timeout 15 --max-time 600 \
                -o "$KBD_GUIDE_DEB.tmp" -L "$KEYBOARD_GUIDE_URL"; then
                rm -f "$KBD_GUIDE_DEB.tmp"
                die "failed to download Keyboard-Guide package: $KEYBOARD_GUIDE_URL"
            fi
            actual_sha="$(sha256sum "$KBD_GUIDE_DEB.tmp" | awk '{print $1}')"
            if [ "$actual_sha" != "$expected_sha" ]; then
                rm -f "$KBD_GUIDE_DEB.tmp"
                die "Keyboard-Guide package sha256 mismatch: expected $expected_sha, got $actual_sha"
            fi
            mv -f "$KBD_GUIDE_DEB.tmp" "$KBD_GUIDE_DEB"
        fi
    fi

    [ -f "$KBD_GUIDE_DEB" ] || die "Keyboard-Guide package not found: $KBD_GUIDE_DEB"
    actual_sha="$(sha256sum "$KBD_GUIDE_DEB" | awk '{print $1}')"
    [ "$actual_sha" = "$expected_sha" ] ||
        die "Keyboard-Guide package sha256 mismatch: expected $expected_sha, got $actual_sha"
    dpkg-deb --info "$KBD_GUIDE_DEB" >/dev/null 2>&1 ||
        die "not a valid Debian package: $KBD_GUIDE_DEB"
    KBD_GUIDE_NAME="$(dpkg-deb -f "$KBD_GUIDE_DEB" Package)"
    KBD_GUIDE_ARCH="$(dpkg-deb -f "$KBD_GUIDE_DEB" Architecture)"
    KBD_GUIDE_PKG_VERSION="$(dpkg-deb -f "$KBD_GUIDE_DEB" Version)"
    [ "$KBD_GUIDE_NAME" = "m5cardputerzero-keyboard-guide" ] ||
        die "unexpected Keyboard-Guide package name '$KBD_GUIDE_NAME' (expected m5cardputerzero-keyboard-guide)"
    [ "$KBD_GUIDE_ARCH" = "arm64" ] ||
        die "unexpected Keyboard-Guide package architecture '$KBD_GUIDE_ARCH' (expected arm64)"
    [ "$KBD_GUIDE_PKG_VERSION" = "$KEYBOARD_GUIDE_VERSION" ] ||
        die "Keyboard-Guide package version '$KBD_GUIDE_PKG_VERSION' does not match KEYBOARD_GUIDE_VERSION '$KEYBOARD_GUIDE_VERSION'"
    log "Keyboard-Guide package: $KBD_GUIDE_NAME $KBD_GUIDE_PKG_VERSION $KBD_GUIDE_ARCH (sha256 $actual_sha)"
else
    log "LAUNCHER_KIOSK=no: skipping Keyboard-Guide staging and LaunchWizard first-boot flow"
fi

# --- Resolve and obtain the latest CardputerZero app packages ---------------

# The manifest describes each app (repository, asset prefix, installed paths);
# every build resolves its repository's latest non-prerelease GitHub release.
# The resolved package version comes from the downloaded deb's control data and
# is recorded in /etc/buildinfo as LAUNCHER_APPS. The static manifest SHA256
# identifies the app definitions, not the versions chosen in a particular run.

APPS_CACHE_DIR="${LAUNCHER_APPS_CACHE_DIR:-$WORK_DIR/cardputerzero-apps}"
mkdir -p "$APPS_CACHE_DIR"
log "CardputerZero apps: $APPS_COUNT packages from $APPS_MANIFEST (sha256 $APPS_MANIFEST_SHA256; resolving latest GitHub releases)"
require_cmd curl
require_cmd python3
api_auth_args=()
api_token="${GH_TOKEN:-${GITHUB_TOKEN:-}}"
if [ -n "$api_token" ]; then
    api_auth_args=(-H "Authorization: Bearer $api_token")
fi
declare -A seen_app_files=()
for ((app_i = 0; app_i < APPS_COUNT; app_i++)); do
    app_pkg="${APP_PACKAGES[$app_i]}"
    app_repo="${APP_REPOS[$app_i]}"
    app_prefix="${APP_PREFIXES[$app_i]}"
    api_json="$APPS_CACHE_DIR/.release-$app_pkg.json"
    log "Resolving latest release: $app_pkg ($app_repo)"
    if ! curl -fsSL --retry 5 --retry-all-errors --connect-timeout 15 --max-time 120 \
        -H 'Accept: application/vnd.github+json' \
        ${api_auth_args[@]+"${api_auth_args[@]}"} \
        -o "$api_json" \
        "https://api.github.com/repos/$app_repo/releases?per_page=100"; then
        rm -f "$api_json"
        die "failed to query GitHub releases for $app_pkg ($app_repo)"
    fi
    if ! resolved="$(python3 "$STAGE_DIR/resolve-release.py" "$api_json" "$app_prefix" 2>&1)"; then
        rm -f "$api_json"
        die "failed to resolve latest release for $app_pkg: $resolved"
    fi
    rm -f "$api_json"
    IFS=$'\t' read -r app_file app_url app_sha app_tag <<<"$resolved"
    if [ "$app_sha" = "-" ]; then
        app_sha=""
    fi
    case "$app_file" in
        '' | */* | *..*) die "resolver returned an invalid asset filename for $app_pkg: $app_file" ;;
    esac
    [ -z "${seen_app_files[$app_file]:-}" ] ||
        die "duplicate resolved asset filename: $app_file"
    seen_app_files["$app_file"]=1
    case "$app_url" in
        https://github.com/*.deb) ;;
        *) die "resolver returned an unsupported download URL for $app_pkg: $app_url" ;;
    esac
    if [ -n "$app_sha" ]; then
        [[ "$app_sha" =~ ^[0-9a-f]{64}$ ]] ||
            die "resolver returned a malformed SHA256 digest for $app_pkg"
    fi

    app_deb="$APPS_CACHE_DIR/$app_file"
    if [ -f "$app_deb" ] && [ -n "$app_sha" ] &&
        [ "$(sha256sum "$app_deb" | awk '{print $1}')" = "$app_sha" ]; then
        log "Using cached app package: $app_pkg ($app_file)"
    else
        log "Downloading latest app package: $app_pkg ($app_tag; $app_url)"
        if ! curl -fsSL --retry 5 --retry-all-errors --connect-timeout 15 --max-time 600 \
            -o "$app_deb.tmp" -L "$app_url"; then
            rm -f "$app_deb.tmp"
            die "failed to download app package: $app_pkg ($app_url)"
        fi
        actual_sha="$(sha256sum "$app_deb.tmp" | awk '{print $1}')"
        if [ -n "$app_sha" ] && [ "$actual_sha" != "$app_sha" ]; then
            rm -f "$app_deb.tmp"
            die "app package sha256 mismatch for $app_pkg: GitHub digest $app_sha, downloaded $actual_sha"
        fi
        mv -f "$app_deb.tmp" "$app_deb"
    fi

    actual_sha="$(sha256sum "$app_deb" | awk '{print $1}')"
    if [ -n "$app_sha" ] && [ "$actual_sha" != "$app_sha" ]; then
        die "app package sha256 mismatch for $app_pkg: GitHub digest $app_sha, got $actual_sha"
    fi
    if [ -z "$app_sha" ]; then
        log "GitHub API returned no sha256 digest for $app_pkg; using downloaded sha256 $actual_sha"
    fi
    dpkg-deb --info "$app_deb" >/dev/null 2>&1 ||
        die "not a valid Debian package: $app_deb"
    got_pkg="$(dpkg-deb -f "$app_deb" Package)"
    got_ver="$(dpkg-deb -f "$app_deb" Version)"
    got_arch="$(dpkg-deb -f "$app_deb" Architecture)"
    [ "$got_pkg" = "$app_pkg" ] ||
        die "app package name '$got_pkg' does not match manifest package '$app_pkg'"
    [ -n "$got_ver" ] && [[ "$got_ver" =~ ^[A-Za-z0-9.+:~_-]+$ ]] ||
        die "invalid app package version '$got_ver' for $app_pkg"
    [ "$got_arch" = "arm64" ] ||
        die "unexpected app package architecture '$got_arch' for $app_pkg (expected arm64)"

    APP_VERSIONS+=("$got_ver")
    APP_SHAS+=("$actual_sha")
    APP_FILES+=("$app_file")
    [ -z "$APPS_SUMMARY" ] || APPS_SUMMARY+=","
    APPS_SUMMARY+="$app_pkg=$got_ver"
    log "Resolved app package: $app_pkg $got_ver arm64 (release ${app_tag:-unknown}; $app_file)"
done

# --- Mount rootfs and the separate home partition ---------------------------

[ "$HOME_PARTITION" != "${ROOTFS_PARTITION:-disk-sdcard.img2}" ] ||
    die "HOME_PARTITION must not be the rootfs partition (${ROOTFS_PARTITION:-disk-sdcard.img2})"
[ "$HOME_PARTITION" != "${ESP_PARTITION:-disk-sdcard.img1}" ] ||
    die "HOME_PARTITION must not be the ESP partition (${ESP_PARTITION:-disk-sdcard.img1})"
HOME_IMG="$(dirname "$ROOTFS_IMG")/$HOME_PARTITION"
if [ ! -f "$HOME_IMG" ]; then
    HOME_IMG="$(find "$EXTRACT_DIR" -type f -name "$HOME_PARTITION" -print -quit 2>/dev/null || true)"
fi
[ -n "$HOME_IMG" ] && [ -f "$HOME_IMG" ] ||
    die "home partition image not found: $HOME_PARTITION"
[ "$(readlink -f "$HOME_IMG")" != "$(readlink -f "$ROOTFS_IMG")" ] ||
    die "home partition image resolves to the rootfs image: $HOME_IMG"

MNT="$WORK_DIR/rootfs"
HOME_MOUNTED=0
HOME_MNT=""
TMP_DIR="$(mktemp -d)"
STAGE_TMP_HOST=""

cleanup() {
    local rc="$1"
    local sub
    set +e
    if [ "$HOME_MOUNTED" -eq 1 ] && mountpoint -q "$HOME_MNT" 2>/dev/null; then
        "${SUDO[@]}" umount "$HOME_MNT" || {
            warn "failed to unmount $HOME_MNT; trying lazy unmount"
            "${SUDO[@]}" umount -l "$HOME_MNT" 2>/dev/null || rc=1
        }
        if mountpoint -q "$HOME_MNT" 2>/dev/null; then
            warn "home mount is still present: $HOME_MNT"
            rc=1
        fi
    fi
    if [ -n "$STAGE_TMP_HOST" ] && [ -e "$STAGE_TMP_HOST" ]; then
        "${SUDO[@]}" bash "$STAGE_DIR/staging.sh" cleanup \
            --root "$MNT" --dir "$STAGE_TMP_HOST" || {
            warn "failed to remove staging directory: $STAGE_TMP_HOST"
            rc=1
        }
        STAGE_TMP_HOST=""
    fi
    chroot_teardown "$MNT"
    set +e
    # chroot_teardown ignores individual umount failures; verify that no
    # loop/bind mount survived so a failed run never leaks one. Check nested
    # bind mounts before the rootfs so a lazy rootfs detach cannot hide them.
    for sub in /dev/pts /dev /proc /sys ""; do
        if mountpoint -q "$MNT$sub" 2>/dev/null; then
            warn "mount still present after chroot_teardown: $MNT$sub; retrying lazy unmount"
            "${SUDO[@]}" umount -l "$MNT$sub" 2>/dev/null || rc=1
        fi
        if mountpoint -q "$MNT$sub" 2>/dev/null; then
            warn "failed to unmount $MNT$sub"
            rc=1
        fi
    done
    rm -rf "$TMP_DIR"
    return "$rc"
}
trap 'rc=$?; cleanup "$rc" || true; exit "$rc"' EXIT

chroot_setup "$ROOTFS_IMG" "$MNT"

# The package targets UID 1000; verify the image's launcher user and home
# before mounting the home image over the rootfs mountpoint.
LAUNCHER_PASSWD_UID="$(awk -F: -v u="$LAUNCHER_USER" '$1 == u {print $3; exit}' "$MNT/etc/passwd")"
LAUNCHER_PASSWD_HOME="$(awk -F: -v u="$LAUNCHER_USER" '$1 == u {print $6; exit}' "$MNT/etc/passwd")"
[ -n "$LAUNCHER_PASSWD_UID" ] || die "launcher user '$LAUNCHER_USER' not found in /etc/passwd"
[ "$LAUNCHER_PASSWD_UID" = "1000" ] ||
    die "launcher user '$LAUNCHER_USER' has UID $LAUNCHER_PASSWD_UID; expected UID 1000"
case "$LAUNCHER_PASSWD_HOME" in
    /*) [ "$LAUNCHER_PASSWD_HOME" != "/" ] ||
            die "launcher user '$LAUNCHER_USER' has home '/'" ;;
    *) die "launcher user '$LAUNCHER_USER' has a non-absolute home: '$LAUNCHER_PASSWD_HOME'" ;;
esac

# The home image is mounted over the rootfs mountpoint; require the image's
# fstab to name the same UUID so a misconfigured HOME_PARTITION cannot mount
# the wrong filesystem over /home/arduino.
FSTAB_HOME_SRC="$(awk -v m="$LAUNCHER_PASSWD_HOME" '
    { mp = $2; sub(/\/$/, "", mp) }
    mp == m { print $1; exit }
' "$MNT/etc/fstab" 2>/dev/null || true)"
[ -n "$FSTAB_HOME_SRC" ] ||
    die "no /etc/fstab entry for launcher home $LAUNCHER_PASSWD_HOME"
case "$FSTAB_HOME_SRC" in
    UUID=*)
        fstab_home_uuid="${FSTAB_HOME_SRC#UUID=}"
        home_fs_uuid="$(dumpe2fs -h "$HOME_IMG" 2>/dev/null |
            awk -F': *' '/^Filesystem UUID:/ { print $2; exit }' || true)"
        [ -n "$home_fs_uuid" ] || die "cannot read filesystem UUID of $HOME_IMG"
        [ "$fstab_home_uuid" = "$home_fs_uuid" ] ||
            die "home image UUID $home_fs_uuid does not match /etc/fstab entry $FSTAB_HOME_SRC"
        ;;
    *)
        die "unsupported /etc/fstab source for $LAUNCHER_PASSWD_HOME: $FSTAB_HOME_SRC (expected UUID=...)"
        ;;
esac

HOME_MNT="$MNT$LAUNCHER_PASSWD_HOME"
"${SUDO[@]}" mkdir -p "$HOME_MNT"

log "Mounting home partition $HOME_IMG on $HOME_MNT"
"${SUDO[@]}" mount -o loop "$HOME_IMG" "$HOME_MNT"
HOME_MOUNTED=1

# --- Stage and install in the chroot ---------------------------------------

# Prepare a private 0700 staging directory under the image's /tmp. staging.sh
# validates (never modifies) an existing 1777 /tmp and creates it only when
# missing, avoiding the old `install -d -m 0755 "$MNT/tmp"` bug.
STAGE_TMP_HOST="$("${SUDO[@]}" bash "$STAGE_DIR/staging.sh" prepare --root "$MNT")"
[ -n "$STAGE_TMP_HOST" ] && [ -d "$STAGE_TMP_HOST" ] ||
    die "failed to prepare private staging directory"
STAGE_TMP_GUEST="/tmp/$(basename "$STAGE_TMP_HOST")"
log "Private staging directory: $STAGE_TMP_GUEST (root-only, removed after install)"

"${SUDO[@]}" install -d -m 0700 "$STAGE_TMP_HOST/files"
"${SUDO[@]}" install -m 0600 "$DEB" "$STAGE_TMP_HOST/unoq-applaunch.deb"
if [ -n "$KBD_GUIDE_DEB" ]; then
    "${SUDO[@]}" install -m 0600 "$KBD_GUIDE_DEB" "$STAGE_TMP_HOST/keyboard-guide.deb"
fi
"${SUDO[@]}" install -d -m 0700 "$STAGE_TMP_HOST/apps"
: >"$TMP_DIR/apps-stage.tsv"
for ((app_i = 0; app_i < APPS_COUNT; app_i++)); do
    app_pkg="${APP_PACKAGES[$app_i]}"
    app_ver="${APP_VERSIONS[$app_i]}"
    app_sha="${APP_SHAS[$app_i]}"
    app_file="${APP_FILES[$app_i]}"
    app_bin="${APP_BINARIES[$app_i]}"
    app_desktop="${APP_DESKTOPS[$app_i]}"
    "${SUDO[@]}" install -m 0600 "$APPS_CACHE_DIR/$app_file" \
        "$STAGE_TMP_HOST/apps/$app_file"
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' \
        "$app_pkg" "$app_ver" "$app_file" "$app_sha" "$app_bin" "$app_desktop" \
        >>"$TMP_DIR/apps-stage.tsv"
done
"${SUDO[@]}" install -m 0600 "$TMP_DIR/apps-stage.tsv" "$STAGE_TMP_HOST/apps.tsv"
for script in \
    install-in-chroot.sh \
    lightdm-state.sh \
    user-service-link.sh \
    platform-marker.sh; do
    "${SUDO[@]}" install -m 0755 "$STAGE_DIR/$script" "$STAGE_TMP_HOST/$script"
done
for lib in rootpath.sh buildinfo.sh; do
    "${SUDO[@]}" install -m 0644 "$REPO_ROOT/lib/$lib" "$STAGE_TMP_HOST/$lib"
done
for f in \
    10-cardputerzeroq-backlight.rules \
    49-cpq-network.rules \
    99-cardputerq-rfkill.rules \
    applaunch-power.conf \
    40-cpq-timeout.conf \
    LaunchWizard.service \
    cardputerq-console-gui.service; do
    "${SUDO[@]}" install -m 0644 "$STAGE_DIR/files/$f" "$STAGE_TMP_HOST/files/$f"
done

log "Installing APPLaunch in the arm64 chroot"
chroot_run "$MNT" \
    LAUNCHER_PACKAGE="$STAGE_TMP_GUEST/unoq-applaunch.deb" \
    LAUNCHER_HELPERS_DIR="$STAGE_TMP_GUEST" \
    LAUNCHER_USER="$LAUNCHER_USER" \
    LAUNCHER_UID=1000 \
    LAUNCHER_DEFAULT_PASSWORD="$LAUNCHER_DEFAULT_PASSWORD" \
    LAUNCHER_KIOSK="$LAUNCHER_KIOSK" \
    LAUNCHER_MASK_LIGHTDM="$LAUNCHER_MASK_LIGHTDM" \
    KEYBOARD_GUIDE_ENABLE="$KEYBOARD_GUIDE_ENABLE" \
    KEYBOARD_GUIDE_PACKAGE="${KBD_GUIDE_DEB:+$STAGE_TMP_GUEST/keyboard-guide.deb}" \
    KEYBOARD_GUIDE_VERSION="$KEYBOARD_GUIDE_VERSION" \
    KEYBOARD_GUIDE_SHA256="$KEYBOARD_GUIDE_SHA256" \
    KEYBOARD_GUIDE_DEVICE="$KEYBOARD_GUIDE_DEVICE" \
    LAUNCHER_APPS_MANIFEST="$STAGE_TMP_GUEST/apps.tsv" \
    LAUNCHER_APPS_DIR="$STAGE_TMP_GUEST/apps" \
    LAUNCHER_APPS_COMPAT_PACKAGE="$APPS_COMPAT_PACKAGE" \
    LAUNCHER_APPS_COMPAT_VERSION="$APPS_COMPAT_VERSION" \
    /bin/bash "$STAGE_TMP_GUEST/install-in-chroot.sh"

# The installer removes its own private work directory and ADB guard; the
# staging directory is removed here before buildinfo is rewritten.
"${SUDO[@]}" bash "$STAGE_DIR/staging.sh" cleanup --root "$MNT" --dir "$STAGE_TMP_HOST"
STAGE_TMP_HOST=""

# Fail fast if the installer left its recovery work behind or skipped the
# platform marker; verify-launcher.sh checks the complete image later.
[ ! -e "$MNT/tmp/unoq-adb-guard" ] && [ ! -L "$MNT/tmp/unoq-adb-guard" ] ||
    die "ADB guard directory was left behind in the image /tmp"
leftover_work="$(find "$MNT/tmp" -mindepth 1 -maxdepth 1 -name 'unoq-launcher-work.*' -print -quit 2>/dev/null || true)"
[ -z "$leftover_work" ] ||
    die "private installer work directory left behind: ${leftover_work#"$MNT"}"
[ -f "$MNT/etc/applaunch/platform" ] && [ ! -L "$MNT/etc/applaunch/platform" ] ||
    die "installer did not write a regular /etc/applaunch/platform marker"
[ "$(cat "$MNT/etc/applaunch/platform" 2>/dev/null || true)" = "cardputerq" ] ||
    die "unexpected /etc/applaunch/platform content"
if [ "$LAUNCHER_KIOSK" = yes ]; then
    [ -f "$MNT/usr/lib/systemd/system/LaunchWizard.service" ] &&
        [ ! -L "$MNT/usr/lib/systemd/system/LaunchWizard.service" ] ||
        die "installer did not install a regular /usr/lib/systemd/system/LaunchWizard.service"
    lw_link="$MNT/etc/systemd/system/multi-user.target.wants/LaunchWizard.service"
    [ -L "$lw_link" ] &&
        [ "$(readlink "$lw_link")" = "/usr/lib/systemd/system/LaunchWizard.service" ] ||
        die "installer did not enable LaunchWizard.service in multi-user.target.wants"
    # /var/lib/LaunchWizard is root:root 0700; the host stage may run as the
    # non-root CI user with passwordless sudo, so probe the markers through
    # SUDO instead of failing with EACCES.
    "${SUDO[@]}" test -f "$MNT/var/lib/LaunchWizard/run-oobe" &&
        "${SUDO[@]}" test -f "$MNT/var/lib/LaunchWizard/run-keyboard-guide" ||
        die "installer did not create the LaunchWizard first-boot markers"
    [ -x "$MNT/usr/share/APPLaunch/bin/M5CardputerZero-Keyboard-Guide" ] ||
        die "installer did not install the Keyboard-Guide binary"
    [ -f "$MNT/usr/lib/systemd/system/cardputerq-console-gui.service" ] &&
        [ ! -L "$MNT/usr/lib/systemd/system/cardputerq-console-gui.service" ] ||
        die "installer did not install a regular cardputerq-console-gui.service"
    cg_link="$MNT/etc/systemd/system/multi-user.target.wants/cardputerq-console-gui.service"
    [ -L "$cg_link" ] &&
        [ "$(readlink "$cg_link")" = "/usr/lib/systemd/system/cardputerq-console-gui.service" ] ||
        die "installer did not enable cardputerq-console-gui.service"
fi
for ((app_i = 0; app_i < APPS_COUNT; app_i++)); do
    app_pkg="${APP_PACKAGES[$app_i]}"
    [ -x "$MNT/${APP_BINARIES[$app_i]}" ] ||
        die "installer did not install executable for $app_pkg: /${APP_BINARIES[$app_i]}"
    [ -f "$MNT/${APP_DESKTOPS[$app_i]}" ] && [ ! -L "$MNT/${APP_DESKTOPS[$app_i]}" ] ||
        die "installer did not install desktop entry for $app_pkg: /${APP_DESKTOPS[$app_i]}"
done

# --- Record provenance ------------------------------------------------------

log "Recording launcher provenance in /etc/buildinfo"
# Keep the runtime/result keys written inside the chroot (ADB states, LightDM
# state, platform) and replace only the keys this host script owns.
if [ "$LAUNCHER_KIOSK" = yes ]; then
    LAUNCHER_FIRSTBOOT="launchwizard"
    RECORDED_KEYBOARD_GUIDE_VERSION="$KEYBOARD_GUIDE_VERSION"
else
    LAUNCHER_FIRSTBOOT="none"
    RECORDED_KEYBOARD_GUIDE_VERSION="none"
fi
APPS_COMPAT="$APPS_COMPAT_PACKAGE=$APPS_COMPAT_VERSION"
buildinfo_compose "$MNT/etc/buildinfo" \
    "$BUILDINFO_LAUNCHER_HOST_DROP" \
    "LAUNCHER_PACKAGE=$PKG_NAME" \
    "LAUNCHER_VERSION=$PKG_VERSION" \
    "LAUNCHER_SHA256=$DEB_SHA256" \
    "LAUNCHER_SOURCE=$LAUNCHER_SOURCE" \
    "LAUNCHER_REPO=$LAUNCHER_REPO" \
    "LAUNCHER_COMMIT=$LAUNCHER_COMMIT" \
    "LAUNCHER_USER=$LAUNCHER_USER" \
    "LAUNCHER_KIOSK=$LAUNCHER_KIOSK" \
    "LAUNCHER_MASK_LIGHTDM=$LAUNCHER_MASK_LIGHTDM" \
    "LAUNCHER_FIRSTBOOT=$LAUNCHER_FIRSTBOOT" \
    "LAUNCHER_KEYBOARD_GUIDE_VERSION=$RECORDED_KEYBOARD_GUIDE_VERSION" \
    "LAUNCHER_APPS=$APPS_SUMMARY" \
    "LAUNCHER_APPS_MANIFEST_SHA256=$APPS_MANIFEST_SHA256" \
    "LAUNCHER_APPS_COMPAT=$APPS_COMPAT" >"$TMP_DIR/buildinfo"
"${SUDO[@]}" install -m 0644 "$TMP_DIR/buildinfo" "$MNT/etc/buildinfo"

"${SUDO[@]}" sync
cleanup 0 || die "failed to unmount home/rootfs after installing APPLaunch"
trap - EXIT
log "APPLaunch $PKG_VERSION installed ($LAUNCHER_SOURCE; kiosk=$LAUNCHER_KIOSK mask_lightdm=$LAUNCHER_MASK_LIGHTDM firstboot=$LAUNCHER_FIRSTBOOT keyboard_guide=$RECORDED_KEYBOARD_GUIDE_VERSION apps=$APPS_COUNT)"
