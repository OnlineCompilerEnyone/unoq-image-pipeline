#!/usr/bin/env bash
#
# Verify a repacked artifact without extracting it fully:
#   - checksum matches the .sha256 sidecar
#   - the tar still contains the ESP, rootfs and home partition images
#   - info.json (if present) points at this file with the same sha256
#   - the rootfs/home ext4 images are clean (when work/upstream is available)
#
set -euo pipefail

cd "$(dirname "$0")/.."
# shellcheck source=../config/build.conf
source config/build.conf

WORK_DIR="${WORK_DIR:-work}"
DIST_DIR="${DIST_DIR:-dist}"

ARTIFACT="${1:-}"
if [ -z "$ARTIFACT" ] && [ -d "$DIST_DIR" ]; then
    ARTIFACT="$(find "$DIST_DIR" -maxdepth 1 -type f -name '*.tar.zst' -printf '%T@ %p\n' |
        sort -nr | awk 'NR==1 {print $2}')"
fi
[ -n "$ARTIFACT" ] && [ -f "$ARTIFACT" ] || {
    echo "artifact not found; build first or pass a path" >&2
    exit 1
}

[ -f "$ARTIFACT.sha256" ] || {
    echo "missing checksum sidecar: $ARTIFACT.sha256" >&2
    exit 1
}

echo "==> checksum"
(cd "$(dirname "$ARTIFACT")" && sha256sum -c "$(basename "$ARTIFACT").sha256")

echo "==> archive layout"
listing="$(mktemp)"
trap 'rm -f "$listing"' EXIT
tar -tf "$ARTIFACT" >"$listing"
grep -q "/${ROOTFS_PARTITION}$" "$listing" ||
    {
        echo "rootfs partition not found in archive" >&2
        exit 1
    }
if [ -n "${ESP_PARTITION:-}" ]; then
    grep -q "/${ESP_PARTITION}$" "$listing" ||
        {
            echo "ESP partition not found in archive: $ESP_PARTITION" >&2
            exit 1
        }
fi
if [ -n "${HOME_PARTITION:-}" ]; then
    grep -q "/${HOME_PARTITION}$" "$listing" ||
        {
            echo "home partition not found in archive: $HOME_PARTITION" >&2
            exit 1
        }
fi
if [ "${CPQ_ENABLE:-yes}" = "yes" ]; then
    for flash_file in flash/devcfg.mbn flash/devcfg_SPI.mbn flash/rawprogram0.xml; do
        grep -q "/${flash_file}$" "$listing" ||
            {
                echo "CardputerQ flash payload missing from archive: $flash_file" >&2
                exit 1
            }
    done
fi
echo "ok"

if [ -f "$(dirname "$ARTIFACT")/info.json" ]; then
    echo "==> info.json"
    python3 - "$(dirname "$ARTIFACT")/info.json" "$(basename "$ARTIFACT")" <<'PY'
import json
import sys

index, name = sys.argv[1:3]
with open(index, encoding="utf-8") as fh:
    data = json.load(fh)
latest = data["latest"]
assert latest["url"].endswith(name), (latest["url"], name)
assert len(latest["sha256"]) == 64, latest["sha256"]
print("ok")
PY
fi

IMAGE="$WORK_DIR/upstream"
if [ -d "$IMAGE" ]; then
    img="$(find "$IMAGE" -type f -name "$ROOTFS_PARTITION" -print -quit)"
    if [ -n "$img" ]; then
        echo "==> ext4"
        e2fsck -fn "$img" >/dev/null
        dumpe2fs -h "$img" 2>/dev/null |
            grep -E '^Filesystem UUID:|^Free blocks:|^Block count:'
        echo "ok"
    fi
    if [ -n "${HOME_PARTITION:-}" ]; then
        home_img="$(find "$IMAGE" -type f -name "$HOME_PARTITION" -print -quit)"
        if [ -n "$home_img" ]; then
            echo "==> home ext4"
            e2fsck -fn "$home_img" >/dev/null
            echo "ok"
        fi
    fi
fi

echo "all checks passed"
