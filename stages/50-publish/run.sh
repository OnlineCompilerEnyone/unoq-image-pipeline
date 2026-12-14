#!/usr/bin/env bash
#
# 50-publish: emit an info.json index and checksums for the derived artifact.
# Point arduino-flasher-cli at it with:
#   ARDUINO_FLASHER_ADDITIONAL_URLS=http://host/path/info.json
#
set -euo pipefail

# shellcheck source=../../lib/common.sh
source "$REPO_ROOT/lib/common.sh"
source_state "$WORK_DIR/upstream.env"
source_state "$WORK_DIR/image.env"
source_state "$WORK_DIR/artifact.env"

require_cmd python3 sha256sum

log "Writing $DIST_DIR/info.json"
python3 - "$ARTIFACT" "$ARTIFACT_SHA256" "$VERSION" "$KERNEL" "$OS" "$BOARD" "${PUBLIC_BASE_URL:-}" <<'PY'
import json
import os
import sys

artifact, sha256, version, kernel, os_name, board, base_url = sys.argv[1:8]
name = os.path.basename(artifact)
url = f"{base_url.rstrip('/')}/{name}" if base_url else name

release = {
    "version": version,
    "url": url,
    "sha256": sha256,
    "kernel": kernel,
    "os": os_name,
    "board": board,
}

with open(os.path.join(os.path.dirname(artifact), "info.json"), "w", encoding="utf-8") as fh:
    json.dump({"latest": release, "releases": [release]}, fh, indent=2)
    fh.write("\n")
PY

(
    cd "$DIST_DIR"
    sha256sum ./*.tar.zst >SHA256SUMS
)

log "Published artifacts:"
ls -lh "$DIST_DIR"
log "Serve dist/ and point the flasher at it:"
log "  python3 -m http.server 8000 -d $DIST_DIR"
log "  ARDUINO_FLASHER_ADDITIONAL_URLS=http://127.0.0.1:8000/info.json arduino-flasher-cli list"
