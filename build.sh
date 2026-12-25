#!/usr/bin/env bash
#
# UNO Q image pipeline: a small, pi-gen-style staged build that derives a
# product image from Arduino's official Debian image.
#
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export REPO_ROOT

CONFIG_FILE="${CONFIG_FILE:-$REPO_ROOT/config/build.conf}"
ONLY_STAGE=""
FROM_STAGE=""
LIST=0
PLAN=0
CLEAN=0
CLEAN_ALL=0

usage() {
    cat <<'EOF'
Usage: ./build.sh [options]

Options:
  -c, --config FILE   Use an alternative config file
      --list          List stages and exit
      --plan          Resolve the upstream release and print it (no download)
      --only STAGE    Run only one stage, e.g. 20-customize
      --from STAGE    Run stages from STAGE onwards
      --clean         Remove work/ (keep cache/ and dist/)
      --clean-all     Remove work/, cache/ and dist/
  -h, --help          Show this help

Stages:
  00-fetch       Download and verify the upstream tar
  10-extract     Unpack it and locate the rootfs ext4 image
  20-customize   Mount, chroot, install packages, apply the overlay
  25-cardputerzeroq  Mount rootfs+ESP; upstream installs drivers + boot config
  26-efi-boot    Verify the ESP boot layout and record EFI provenance
  27-launcher    Build/fetch APPLaunch + CardputerZero apps, LightDM mask, Q policy
  28-devcfg      Install SPI devcfg payload; map devcfg_a/b in flash rawprogram XML
  30-clean       Remove machine-specific state, fsck the image
  40-repack      Rebuild the tar.zst in the upstream layout
  50-publish     Emit info.json and checksums
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        -c|--config)
            CONFIG_FILE="${2:?--config needs a file}"
            shift 2
            ;;
        --list)
            LIST=1
            shift
            ;;
        --plan)
            PLAN=1
            shift
            ;;
        --only)
            ONLY_STAGE="${2:?--only needs a stage name}"
            shift 2
            ;;
        --from)
            FROM_STAGE="${2:?--from needs a stage name}"
            shift 2
            ;;
        --clean)
            CLEAN=1
            shift
            ;;
        --clean-all)
            CLEAN_ALL=1
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "unknown option: $1" >&2
            usage >&2
            exit 2
            ;;
    esac
done

[ -f "$CONFIG_FILE" ] || {
    echo "config file not found: $CONFIG_FILE" >&2
    exit 1
}

set -a
# shellcheck source=/dev/null
source "$CONFIG_FILE"
set +a

WORK_DIR="${WORK_DIR:-$REPO_ROOT/work}"
CACHE_DIR="${CACHE_DIR:-$REPO_ROOT/cache}"
DIST_DIR="${DIST_DIR:-$REPO_ROOT/dist}"
export WORK_DIR CACHE_DIR DIST_DIR

if [ "$CLEAN_ALL" -eq 1 ]; then
    rm -rf "$WORK_DIR" "$CACHE_DIR" "$DIST_DIR"
    echo "removed work/, cache/ and dist/"
    exit 0
fi

if [ "$CLEAN" -eq 1 ]; then
    rm -rf "$WORK_DIR"
    echo "removed work/"
    exit 0
fi

mkdir -p "$WORK_DIR" "$CACHE_DIR" "$DIST_DIR"

# shellcheck source=lib/common.sh
source "$REPO_ROOT/lib/common.sh"

if [ "$PLAN" -eq 1 ]; then
    require_cmd curl python3
    index_cache="$CACHE_DIR/info.json"
    log "Fetching $UPSTREAM_INDEX_URL"
    curl -fsSL --retry 3 --connect-timeout 15 -o "$index_cache" "$UPSTREAM_INDEX_URL"
    eval "$(python3 "$REPO_ROOT/lib/parse_release.py" \
        --index "$index_cache" \
        --board "$BOARD" \
        --version "${UPSTREAM_VERSION:-}")"
    if [ -n "${UPSTREAM_SHA256:-}" ] && [ "$UPSTREAM_SHA256" != "$SHA256" ]; then
        die "sha256 in info.json ($SHA256) does not match the pinned value ($UPSTREAM_SHA256)"
    fi
    printf 'board:   %s\n' "$BOARD"
    printf 'version: %s\n' "$VERSION"
    printf 'kernel:  %s\n' "$KERNEL"
    printf 'os:      %s\n' "$OS"
    printf 'url:     %s\n' "$URL"
    printf 'sha256:  %s\n' "$SHA256"
    exit 0
fi

mapfile -t ALL_STAGES < <(
    find "$REPO_ROOT/stages" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' | sort
)
[ "${#ALL_STAGES[@]}" -gt 0 ] || die "no stages found under $REPO_ROOT/stages"

if [ "$LIST" -eq 1 ]; then
    for stage in "${ALL_STAGES[@]}"; do
        suffix=""
        [ -f "$REPO_ROOT/stages/$stage/SKIP" ] && suffix=" (SKIP)"
        printf '%s%s\n' "$stage" "$suffix"
    done
    exit 0
fi

# Normalize the comma-separated skip list to a space-separated one.
SKIP_STAGES="${SKIP_STAGES//,/ }"

STAGES=()
started=0
found_only=0
[ -z "$FROM_STAGE" ] && started=1

for stage in "${ALL_STAGES[@]}"; do
    if [ -n "$FROM_STAGE" ] && [ "$stage" = "$FROM_STAGE" ]; then
        started=1
    fi
    [ "$started" -eq 1 ] || continue

    if [ -n "$ONLY_STAGE" ]; then
        [ "$stage" = "$ONLY_STAGE" ] || continue
        found_only=1
    fi

    if [ -f "$REPO_ROOT/stages/$stage/SKIP" ]; then
        log "skip $stage (SKIP marker)"
        continue
    fi

    case " ${SKIP_STAGES} " in
        *" $stage "*) log "skip $stage (SKIP_STAGES)"; continue ;;
    esac

    STAGES+=("$stage")
done

if [ -n "$ONLY_STAGE" ] && [ "$found_only" -eq 0 ]; then
    die "unknown stage: $ONLY_STAGE"
fi
[ "${#STAGES[@]}" -gt 0 ] || die "no stages selected"

for stage in "${STAGES[@]}"; do
    printf '\n==> %s\n' "$stage"
    export STAGE_DIR="$REPO_ROOT/stages/$stage"
    export WORK_DIR CACHE_DIR DIST_DIR REPO_ROOT CONFIG_FILE
    bash "$REPO_ROOT/stages/$stage/run.sh"
done
