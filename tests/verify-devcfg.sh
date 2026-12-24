#!/usr/bin/env bash
#
# Verify the CardputerQ SE0 (QUP0) SPI devcfg programming payload in the
# extracted upstream flash/ directory:
#   - flash/devcfg_SPI.mbn matches the pinned Arduino payload SHA256
#   - rawprogram*.xml maps devcfg_a/devcfg_b to devcfg_SPI.mbn (not the stock
#     devcfg.mbn), with no duplicate or missing entries
#   - the stock flash/devcfg.mbn is still present and was not overwritten
#
# Usage: ./tests/verify-devcfg.sh [--allow-disabled] [FLASH_DIR]
#
# If CPQ_ENABLE != yes in config/build.conf, verification fails unless
# --allow-disabled (or VERIFY_ALLOW_DISABLED=1) is given explicitly: a skipped
# product stage must not look like a passing verification.
#
set -euo pipefail

cd "$(dirname "$0")/.."
# shellcheck source=../config/build.conf
source config/build.conf

ALLOW_DISABLED=0
case "${VERIFY_ALLOW_DISABLED:-0}" in
    1 | yes | true) ALLOW_DISABLED=1 ;;
esac
ARGS=()
for arg in "$@"; do
    case "$arg" in
        --allow-disabled) ALLOW_DISABLED=1 ;;
        -h | --help)
            echo "usage: $0 [--allow-disabled] [FLASH_DIR]"
            exit 0
            ;;
        --*)
            echo "unknown option: $arg" >&2
            exit 2
            ;;
        *) ARGS+=("$arg") ;;
    esac
done
set -- "${ARGS[@]}"

WORK_DIR="${WORK_DIR:-work}"
STAGE_DIR="$PWD/stages/28-devcfg"
HELPER="$STAGE_DIR/apply-devcfg.py"
EXPECTED_SHA="${CPQ_DEVCFG_SPI_SHA256:?CPQ_DEVCFG_SPI_SHA256 is not set in config/build.conf}"

if [ "${CPQ_ENABLE:-yes}" != "yes" ]; then
    if [ "$ALLOW_DISABLED" -eq 1 ]; then
        echo "CPQ_ENABLE=${CPQ_ENABLE:-} in config/build.conf; devcfg verification explicitly skipped (--allow-disabled / VERIFY_ALLOW_DISABLED=1)"
        exit 0
    fi
    echo "ERROR: CPQ_ENABLE=${CPQ_ENABLE:-} in config/build.conf; refusing to report a skipped devcfg stage as verified." >&2
    echo "Pass --allow-disabled or VERIFY_ALLOW_DISABLED=1 to skip explicitly." >&2
    exit 1
fi

FLASH_DIR="${1:-${FLASH_DIR:-}}"
if [ -z "$FLASH_DIR" ] && [ -f "$WORK_DIR/devcfg.env" ]; then
    # shellcheck disable=SC1091
    source "$WORK_DIR/devcfg.env"
    FLASH_DIR="${DEVCFG_FLASH_DIR:-}"
fi
if [ -z "$FLASH_DIR" ] && [ -f "$WORK_DIR/image.env" ]; then
    # shellcheck disable=SC1091
    source "$WORK_DIR/image.env"
    if [ -n "${ROOTFS_IMG:-}" ]; then
        FLASH_DIR="$(dirname "$ROOTFS_IMG")/flash"
    fi
fi
if [ -z "$FLASH_DIR" ]; then
    mapfile -t found < <(find "$WORK_DIR/upstream" -maxdepth 3 -type d -name flash -print 2>/dev/null | sort)
    if [ "${#found[@]}" -eq 0 ]; then
        echo "ERROR: no flash/ directory under $WORK_DIR/upstream (run the build or pass FLASH_DIR)" >&2
        exit 1
    elif [ "${#found[@]}" -gt 1 ]; then
        echo "ERROR: multiple flash/ directories under $WORK_DIR/upstream: ${found[*]}" >&2
        exit 1
    fi
    FLASH_DIR="${found[0]}"
fi
[ -d "$FLASH_DIR" ] || {
    echo "ERROR: flash directory not found: $FLASH_DIR" >&2
    exit 1
}
[ -f "$HELPER" ] || {
    echo "ERROR: missing helper: $HELPER" >&2
    exit 1
}

CHECKS=0
FAILURES=0
WARNINGS=0
ok() {
    CHECKS=$((CHECKS + 1))
    echo "  [ok]   $*"
}
fail() {
    CHECKS=$((CHECKS + 1))
    FAILURES=$((FAILURES + 1))
    echo "  [FAIL] $*" >&2
}
warn() {
    WARNINGS=$((WARNINGS + 1))
    echo "  [warn] $*" >&2
}

echo "==> flash dir: $FLASH_DIR"
output="$(python3 "$HELPER" verify --flash-dir "$FLASH_DIR" --expected-sha256 "$EXPECTED_SHA" 2>&1)"
rc=$?
while IFS=$'\t' read -r level msg; do
    [ -n "$level" ] || continue
    case "$level" in
        ok) ok "$msg" ;;
        fail) fail "$msg" ;;
        *) warn "$level${msg:+: $msg}" ;;
    esac
done <<<"$output"
if [ "$rc" -ne 0 ] && ! grep -q $'^fail\t' <<<"$output"; then
    fail "apply-devcfg.py verify failed (rc=$rc): $output"
fi

echo "==> stage state"
if [ -f "$WORK_DIR/devcfg.env" ]; then
    # shellcheck disable=SC1091
    source "$WORK_DIR/devcfg.env"
    if [ "${DEVCFG_SPI_SHA256:-}" = "$EXPECTED_SHA" ]; then
        ok "work/devcfg.env records sha256 $EXPECTED_SHA"
    else
        fail "work/devcfg.env DEVCFG_SPI_SHA256=${DEVCFG_SPI_SHA256:-} != pinned $EXPECTED_SHA"
    fi
    if [ "${DEVCFG_SPI_FILE:-}" = "flash/devcfg_SPI.mbn" ]; then
        ok "work/devcfg.env records flash/devcfg_SPI.mbn"
    else
        fail "work/devcfg.env DEVCFG_SPI_FILE=${DEVCFG_SPI_FILE:-} != flash/devcfg_SPI.mbn"
    fi
else
    warn "work/devcfg.env is absent (stage 28-devcfg was not run in this work dir)"
fi

echo
echo "==> summary"
printf 'checks: %d, passed: %d, failed: %d, warnings: %d\n' \
    "$CHECKS" "$((CHECKS - FAILURES))" "$FAILURES" "$WARNINGS"
if [ "$FAILURES" -eq 0 ]; then
    echo "PASS: CardputerQ SE0 SPI devcfg payload verified in $FLASH_DIR"
    exit 0
else
    echo "FAIL: $FAILURES check(s) failed in $FLASH_DIR" >&2
    exit 1
fi
