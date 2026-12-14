#!/usr/bin/env bash
#
# 10-extract: unpack the upstream tar and locate the ext4 rootfs partition.
# Keeps the whole upstream tree so the repack stage can preserve its layout.
#
set -euo pipefail

# shellcheck source=../../lib/common.sh
source "$REPO_ROOT/lib/common.sh"
source_state "$WORK_DIR/upstream.env"

require_cmd tar zstd find od df dumpe2fs du

EXTRACT_DIR="$WORK_DIR/upstream"

free_kb="$(df -Pk "$WORK_DIR" | awk 'NR==2 {print $4}')"
need_kb=$((MIN_FREE_GB * 1024 * 1024))
if [ "$free_kb" -lt "$need_kb" ]; then
    die "not enough free space in $WORK_DIR: need ${MIN_FREE_GB} GiB, have $((free_kb / 1024 / 1024)) GiB"
fi

rm -rf "$EXTRACT_DIR"
mkdir -p "$EXTRACT_DIR"

log "Extracting $(basename "$TARBALL") (this unpacks several GB)"
zstd -dc "$TARBALL" | tar -xf - -C "$EXTRACT_DIR"

mapfile -t entries < <(
    find "$EXTRACT_DIR" -mindepth 1 -maxdepth 1 -printf '%f\n' | sort
)
[ "${#entries[@]}" -gt 0 ] || die "archive extracted to an empty directory"

EXTRACT_TOP="$EXTRACT_DIR/${entries[0]}"

mapfile -t found < <(
    find "$EXTRACT_DIR" -type f -name "$ROOTFS_PARTITION" -print
)
case "${#found[@]}" in
    0) die "rootfs partition image not found: $ROOTFS_PARTITION" ;;
    1) ROOTFS_IMG="${found[0]}" ;;
    *) die "multiple $ROOTFS_PARTITION files found: ${found[*]}" ;;
esac

magic="$(od -An -tx1 -j 1080 -N 2 "$ROOTFS_IMG" | tr -d ' \n')"
[ "$magic" = "53ef" ] || die "$ROOTFS_IMG is not an ext4 filesystem (magic: $magic)"

ROOTFS_UUID="$(dumpe2fs -h "$ROOTFS_IMG" 2>/dev/null |
    awk -F': *' '/^Filesystem UUID:/ {print $2; exit}')"
[ -n "$ROOTFS_UUID" ] || die "could not read the filesystem UUID of $ROOTFS_IMG"

{
    printf 'EXTRACT_DIR=%q\n' "$EXTRACT_DIR"
    printf 'EXTRACT_TOP=%q\n' "$EXTRACT_TOP"
    printf 'ROOTFS_IMG=%q\n' "$ROOTFS_IMG"
    printf 'ROOTFS_UUID=%q\n' "$ROOTFS_UUID"
    printf 'VERSION=%q\n' "$VERSION"
} >"$WORK_DIR/image.env"

log "Rootfs image: $ROOTFS_IMG"
log "Filesystem UUID: $ROOTFS_UUID"
log "Unpacked size: $(du -sh "$EXTRACT_DIR" | cut -f1)"
