#!/usr/bin/env bash
#
# 40-repack: rebuild the upstream tar layout with the modified rootfs inside.
# The output name and internal directory layout are kept compatible with
# arduino-flasher-cli (it accepts a local archive or an extracted directory).
#
set -euo pipefail

# shellcheck source=../../lib/common.sh
source "$REPO_ROOT/lib/common.sh"
source_state "$WORK_DIR/upstream.env"
source_state "$WORK_DIR/image.env"

require_cmd tar zstd sha256sum find

mkdir -p "$DIST_DIR"
OUT="$DIST_DIR/${PRODUCT_NAME}-${VERSION}.tar.zst"

mapfile -t entries < <(
    find "$EXTRACT_DIR" -mindepth 1 -maxdepth 1 -printf '%f\n' | sort
)
[ "${#entries[@]}" -gt 0 ] || die "nothing to repack in $EXTRACT_DIR"

log "Repacking to $OUT (zstd level $ZSTD_LEVEL)"
tar --sort=name \
    --mtime="@${SOURCE_DATE_EPOCH:-0}" \
    --owner=0 --group=0 --numeric-owner \
    -C "$EXTRACT_DIR" -cf - "${entries[@]}" |
    zstd -T0 "-${ZSTD_LEVEL}" -f -o "$OUT"

(
    cd "$DIST_DIR"
    sha256sum "$(basename "$OUT")" >"$(basename "$OUT").sha256"
)
sha="$(awk '{print $1}' "$OUT.sha256")"

{
    printf 'ARTIFACT=%q\n' "$OUT"
    printf 'ARTIFACT_SHA256=%q\n' "$sha"
    printf 'VERSION=%q\n' "$VERSION"
} >"$WORK_DIR/artifact.env"

log "Artifact: $OUT"
log "Size: $(du -h "$OUT" | cut -f1)"
log "SHA256: $sha"
