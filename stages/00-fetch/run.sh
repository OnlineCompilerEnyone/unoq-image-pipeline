#!/usr/bin/env bash
#
# 00-fetch: resolve one release from info.json, download it and verify its
# sha256. Everything after this stage works from cache/ and work/ only.
#
set -euo pipefail

# shellcheck source=../../lib/common.sh
source "$REPO_ROOT/lib/common.sh"
require_cmd curl python3 sha256sum

mkdir -p "$CACHE_DIR" "$WORK_DIR"

INDEX_CACHE="$CACHE_DIR/info.json"
log "Fetching upstream index: $UPSTREAM_INDEX_URL"
curl -fsSL --retry 3 --connect-timeout 15 -o "$INDEX_CACHE.tmp" "$UPSTREAM_INDEX_URL"
mv -f "$INDEX_CACHE.tmp" "$INDEX_CACHE"

eval "$(python3 "$REPO_ROOT/lib/parse_release.py" \
    --index "$INDEX_CACHE" \
    --board "$BOARD" \
    --version "${UPSTREAM_VERSION:-}")"

if [ -n "${UPSTREAM_SHA256:-}" ] && [ "$UPSTREAM_SHA256" != "$SHA256" ]; then
    die "sha256 in info.json ($SHA256) does not match the pinned value ($UPSTREAM_SHA256)"
fi

TARBALL="$CACHE_DIR/$(basename "$URL")"
if [ -f "$TARBALL" ]; then
    log "Using cached archive: $TARBALL"
else
    log "Downloading $URL"
    if [ -s "$TARBALL.part" ]; then
        log "Resuming partial download"
        curl -fL --retry 3 --retry-delay 2 --connect-timeout 15 \
            -C - -o "$TARBALL.part" "$URL"
    else
        curl -fL --retry 3 --retry-delay 2 --connect-timeout 15 \
            -o "$TARBALL.part" "$URL"
    fi
    mv -f "$TARBALL.part" "$TARBALL"
fi

log "Verifying sha256"
echo "$SHA256  $TARBALL" | sha256sum -c -

{
    printf 'VERSION=%q\n' "$VERSION"
    printf 'URL=%q\n' "$URL"
    printf 'SHA256=%q\n' "$SHA256"
    printf 'KERNEL=%q\n' "$KERNEL"
    printf 'OS=%q\n' "$OS"
    printf 'BOARD=%q\n' "$BOARD"
    printf 'TARBALL=%q\n' "$TARBALL"
} >"$WORK_DIR/upstream.env"

log "Resolved $BOARD $VERSION (kernel $KERNEL, $OS)"
log "Archive: $TARBALL"
