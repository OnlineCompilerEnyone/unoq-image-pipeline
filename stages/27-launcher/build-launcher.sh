#!/usr/bin/env bash
#
# Build the CardputerZero APPLaunch .deb on the build host from a pinned
# launcher commit. Called by 27-launcher/run.sh; never runs inside the image
# chroot.
#
# Usage:
#   build-launcher.sh SRC_DIR OUT_DIR REPO_URL REF VERSION REVISION CHANNEL
#
# Environment:
#   SCONS              scons executable (default: scons)
#   LAUNCHER_GH_CACHE  directory for SDK/github_source downloads. When set,
#                      SRC_DIR/SDK/github_source is a symlink to it so CI can
#                      keep the BSP and third-party sources in cache/.
#   LAUNCHER_JOBS      parallel build jobs (default: nproc)
#   SOURCE_DATE_EPOCH  build timestamp (default: the pinned commit's time)
#
# Host requirements (installed by .github/workflows/full-build.yml):
#   git curl unzip python3 dpkg-deb pkg-config
#   aarch64-linux-gnu-gcc aarch64-linux-gnu-g++
#   libfreetype-dev libpng-dev
#   scons with Python modules parse, requests and tqdm
#
set -euo pipefail

if [ "$#" -ne 7 ]; then
    echo "usage: $0 SRC_DIR OUT_DIR REPO_URL REF VERSION REVISION CHANNEL" >&2
    exit 2
fi

SRC="$1"
OUT="$2"
REPO_URL="$3"
REF="$4"
VERSION="$5"
REVISION="$6"
CHANNEL="$7"

say() { printf '[launcher-build] %s\n' "$*"; }
fail() { printf '[launcher-build] ERROR: %s\n' "$*" >&2; exit 1; }

[ -n "$SRC" ] && [ -n "$OUT" ] && [ -n "$REPO_URL" ] && [ -n "$REF" ] &&
    [ -n "$VERSION" ] && [ -n "$REVISION" ] || fail "empty argument"

# The launcher release script resolves its OUTPUT_DIR relative to the launcher
# repository, so hand it absolute paths regardless of the caller's WORK_DIR.
case "$SRC" in
    /*) ;;
    *) SRC="$(pwd)/$SRC" ;;
esac
case "$OUT" in
    /*) ;;
    *) OUT="$(pwd)/$OUT" ;;
esac

case "$REF" in
    *[!0-9a-f]* | "") fail "REF must be a full lowercase commit hash, got: $REF" ;;
esac
[ "${#REF}" -eq 40 ] || fail "REF must be a full 40-character commit hash, got: $REF"
[[ "$CHANNEL" =~ ^[0-9A-Za-z.-]+$ ]] || fail "invalid channel: $CHANNEL"
[[ "$REVISION" =~ ^[0-9A-Za-z.+~-]+$ ]] || fail "invalid revision: $REVISION"

SCONS_BIN="${SCONS:-scons}"
case "$SCONS_BIN" in
    */*) [ -x "$SCONS_BIN" ] || fail "scons executable not found: $SCONS_BIN" ;;
    *) command -v "$SCONS_BIN" >/dev/null 2>&1 || fail "scons not found in PATH: $SCONS_BIN" ;;
esac

for cmd in git curl unzip python3 dpkg-deb pkg-config \
    aarch64-linux-gnu-gcc aarch64-linux-gnu-g++ nproc; do
    command -v "$cmd" >/dev/null 2>&1 || fail "required host command not found: $cmd"
done

# --- Fetch the pinned launcher commit --------------------------------------

if [ ! -d "$SRC/.git" ]; then
    if [ -d "$SRC" ] && [ -n "$(find "$SRC" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null)" ]; then
        fail "$SRC exists but is not a launcher git checkout; remove it or run ./build.sh --clean"
    fi
    mkdir -p "$SRC"
    git -C "$SRC" init -q
fi

if git -C "$SRC" remote get-url origin >/dev/null 2>&1; then
    if [ "$(git -C "$SRC" remote get-url origin)" != "$REPO_URL" ]; then
        git -C "$SRC" remote set-url origin "$REPO_URL"
    fi
else
    git -C "$SRC" remote add origin "$REPO_URL"
fi

# A transient GitHub error should not discard the completed driver build.
# Retry only network operations. Keep the pinned commit check mandatory.
# shellcheck source=../../lib/git-retry.sh
source "$(dirname "$0")/../../lib/git-retry.sh"
say "Fetching $REPO_URL @ $REF"
git_retry -C "$SRC" fetch -q --depth 1 origin "$REF"
git -C "$SRC" checkout -q --force FETCH_HEAD
ACTUAL_COMMIT="$(git -C "$SRC" rev-parse HEAD)"
[ "$ACTUAL_COMMIT" = "$REF" ] || fail "fetched commit $ACTUAL_COMMIT does not match pinned REF $REF"

say "Updating launcher submodules (SDK, AppStore, Calculator)"
git -C "$SRC" submodule sync --quiet
for submodule in SDK projects/AppStore projects/Calculator; do
    git_retry -C "$SRC" submodule update --init --depth 1 "$submodule" ||
        fail "failed to initialize submodule $submodule"
done

for project in APPLaunch AppStore Calculator LaunchWizard ZClaw; do
    [ -f "$SRC/projects/$project/SConstruct" ] ||
        fail "missing projects/$project/SConstruct after checkout (submodule not initialized?)"
done

# --- Reuse or populate SDK/github_source ------------------------------------

# The launcher SDK downloads the SDK BSP and third-party sources into
# SDK/github_source. Keep that directory in cache/ when requested, so later
# CI builds do not refetch it. The SDK submodule also tracks some files there
# (for example github_source/lvgl and github_source/minicv2), so merge those
# into the cache instead of deleting them when the cache is incomplete.
GH_CACHE="${LAUNCHER_GH_CACHE:-}"
if [ -n "$GH_CACHE" ]; then
    mkdir -p "$GH_CACHE"
    GH_CACHE="$(cd "$GH_CACHE" && pwd)"
    if [ "$GH_CACHE" != "$SRC/SDK/github_source" ] &&
       [ ! "$GH_CACHE" -ef "$SRC/SDK/github_source" ]; then
        if [ -d "$SRC/SDK/github_source" ] && [ ! -L "$SRC/SDK/github_source" ]; then
            if [ -z "$(find "$GH_CACHE" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null)" ]; then
                rmdir "$GH_CACHE" 2>/dev/null || true
                mv "$SRC/SDK/github_source" "$GH_CACHE"
            else
                # A fresh submodule checkout only contains the SDK's tracked
                # github_source files. Overlay them (pinned by this commit)
                # onto the cache; cached downloads that are not tracked stay.
                cp -a "$SRC/SDK/github_source/." "$GH_CACHE/" ||
                    fail "failed to merge tracked SDK files into $GH_CACHE"
                rm -rf "$SRC/SDK/github_source"
            fi
        fi
        rm -rf "$SRC/SDK/github_source"
        ln -sfn "$GH_CACHE" "$SRC/SDK/github_source"
    fi
fi
[ -d "$SRC/SDK/github_source" ] || mkdir -p "$SRC/SDK/github_source"

# The launcher CI pre-downloads this archive so scons does not have to fetch
# an unpinned branch archive during the build. Pin the commit here too.
CTP_COMMIT="2b56942a7347280ea4d0ede238cefacef96db4bb"
CTP_DEST="$SRC/SDK/github_source/C-Thread-Pool"
if [ ! -f "$CTP_DEST/thpool.c" ]; then
    say "Fetching C-Thread-Pool @ $CTP_COMMIT"
    CTP_TMP="$(mktemp -d)"
    if ! curl -fsSL --retry 3 --retry-all-errors --connect-timeout 15 --max-time 300 \
        -o "$CTP_TMP/ctp.zip" \
        "https://github.com/Pithikos/C-Thread-Pool/archive/${CTP_COMMIT}.zip"; then
        rm -rf "$CTP_TMP"
        fail "failed to download C-Thread-Pool"
    fi
    unzip -q "$CTP_TMP/ctp.zip" -d "$CTP_TMP"
    CTP_DIR="$(find "$CTP_TMP" -mindepth 1 -maxdepth 1 -type d -name 'C-Thread-Pool-*' -print -quit)"
    if [ -z "$CTP_DIR" ]; then
        rm -rf "$CTP_TMP"
        fail "unexpected C-Thread-Pool archive layout"
    fi
    rm -rf "$CTP_DEST"
    mv "$CTP_DIR" "$CTP_DEST"
    rm -rf "$CTP_TMP"
fi

# --- Cross-compile and package ---------------------------------------------

BUILD_EPOCH="${SOURCE_DATE_EPOCH:-$(git -C "$SRC" show -s --format=%ct HEAD)}"
JOBS="${LAUNCHER_JOBS:-$(nproc)}"

export CardputerZero=y
export CONFIG_REPO_AUTOMATION=y
export APPLAUNCH_CHANNEL="$CHANNEL"
export SOURCE_DATE_EPOCH="$BUILD_EPOCH"
export SCONS="$SCONS_BIN"
export JOBS
# The release script derives APPLAUNCH_VERSION from VERSION by stripping a
# Debian "+suffix"; do not let an outer environment override it.
unset APPLAUNCH_VERSION || true

rm -rf "$OUT"
mkdir -p "$OUT"

say "Building APPLaunch $VERSION (revision $REVISION, channel $CHANNEL, commit ${ACTUAL_COMMIT:0:12})"
CLEAN_BUILD=1 OUTPUT_DIR="$OUT" \
    "$SRC/scripts/build_cardputerzero_release_local.sh" "$VERSION" "$REVISION"

PACKAGE="$OUT/applaunch_${VERSION}-${REVISION}_arm64.deb"
[ -f "$PACKAGE" ] || fail "expected package not found: $PACKAGE"
printf '%s\n' "$PACKAGE" >"$OUT/applaunch-package.path"
printf '%s\n' "$ACTUAL_COMMIT" >"$OUT/launcher-commit.txt"

if ! dpkg-deb -c "$PACKAGE" >"$OUT/package-contents.txt"; then
    fail "cannot list contents of $PACKAGE"
fi
if ! grep -q './usr/share/APPLaunch/bin/LaunchWizard$' "$OUT/package-contents.txt"; then
    fail "built package is missing /usr/share/APPLaunch/bin/LaunchWizard"
fi
rm -f "$OUT/package-contents.txt"
BUILT_VERSION="$(dpkg-deb -f "$PACKAGE" Version)"
[ "$BUILT_VERSION" = "$VERSION" ] || fail "built package Version '$BUILT_VERSION' does not match $VERSION"

say "Built $PACKAGE ($(stat -c '%s' "$PACKAGE") bytes, commit ${ACTUAL_COMMIT:0:12})"
