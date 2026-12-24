#!/usr/bin/env bash
#
# 28-devcfg: configure the CardputerQ SE0 (QUP0) devcfg programming payload.
#
# The stock Arduino UNO Q image programs SE0 from flash/devcfg.mbn, which
# leaves the QUP serial engine in I2C mode (the Linux SPI driver then fails
# with "Invalid proto 3").  CardputerQ wires its M5IO-HUB to SE0 as SPI, so
# the flash set must install Arduino's devcfg_SPI.mbn into devcfg_a/devcfg_b:
#   - copy stages/28-devcfg/files/devcfg_SPI.mbn to flash/devcfg_SPI.mbn
#   - point the devcfg_a/devcfg_b entries in flash/rawprogram*.xml at it
# The stock flash/devcfg.mbn is left untouched so the stock boot path and
# non-devcfg partitions stay exactly as upstream ships them.
#
# This stage only edits the flash-programming payload inside EXTRACT_DIR; it
# does not mount or modify any disk image.  40-repack includes the patched
# flash/ directory in the artifact, so arduino-flasher-cli/QDL writes the SPI
# devcfg on the next full flash.
#
set -euo pipefail

# shellcheck source=../../lib/common.sh
source "$REPO_ROOT/lib/common.sh"
source_state "$WORK_DIR/upstream.env"
source_state "$WORK_DIR/image.env"

if [ "${CPQ_ENABLE:-yes}" != "yes" ]; then
    log "CPQ_ENABLE=${CPQ_ENABLE:-}; skipping CardputerQ devcfg SPI update"
    exit 0
fi

require_cmd python3 sha256sum

[ -n "${ROOTFS_IMG:-}" ] || die "ROOTFS_IMG is not set"
FLASH_DIR="$(dirname "$ROOTFS_IMG")/flash"
[ -d "$FLASH_DIR" ] || die "upstream flash directory not found: $FLASH_DIR"

ASSET="${CPQ_DEVCFG_SPI_FILE:-$STAGE_DIR/files/devcfg_SPI.mbn}"
case "$ASSET" in
    /*) ;;
    *) ASSET="$REPO_ROOT/$ASSET" ;;
esac
[ -f "$ASSET" ] || die "devcfg SPI asset not found: $ASSET"

EXPECTED_SHA="${CPQ_DEVCFG_SPI_SHA256:-}"
[[ "$EXPECTED_SHA" =~ ^[0-9a-f]{64}$ ]] ||
    die "CPQ_DEVCFG_SPI_SHA256 is not a pinned 64-character sha256: $EXPECTED_SHA"

python3 "$STAGE_DIR/apply-devcfg.py" apply \
    --flash-dir "$FLASH_DIR" \
    --asset "$ASSET" \
    --expected-sha256 "$EXPECTED_SHA"

{
    printf 'DEVCFG_SPI_FILE=%q\n' "flash/devcfg_SPI.mbn"
    printf 'DEVCFG_SPI_SHA256=%q\n' "$EXPECTED_SHA"
    printf 'DEVCFG_FLASH_DIR=%q\n' "$FLASH_DIR"
} >"$WORK_DIR/devcfg.env"

log "CardputerQ devcfg SPI payload installed: flash/devcfg_SPI.mbn (sha256 $EXPECTED_SHA), devcfg_a/devcfg_b mapped in rawprogram*.xml"
