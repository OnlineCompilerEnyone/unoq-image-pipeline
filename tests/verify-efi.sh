#!/usr/bin/env bash
#
# Verify the EFI boot layout installed by the upstream CardputerQ installer on
# the image's EFI System Partition (disk-sdcard.img1). Loop-mounts the FAT ESP
# read-only, so this must run as root (in CI: `sudo ./tests/verify-efi.sh`).
#
# Usage: ./tests/verify-efi.sh [--allow-disabled] [ESP_IMAGE]
#
# If CPQ_ENABLE != yes in config/build.conf, verification fails unless
# --allow-disabled (or VERIFY_ALLOW_DISABLED=1) is given explicitly: a skipped
# product stage must not look like a passing verification.
#
# ESP_IMAGE defaults to work/upstream/*/disk-sdcard.img1. Checks:
#   - loader/loader.conf has active `default <CPQ_EFI_ENTRY>` and
#     `timeout <CPQ_EFI_TIMEOUT>` lines (comment lines are ignored)
#   - loader/entries/<CPQ_EFI_ENTRY> exists, its title mentions
#     CardputerZeroQ, it has an active devicetree line pointing at the merged
#     DTB, its linux/initrd targets exist on the ESP, and when CPQ_EFI_VIDEO is
#     set its active options include that token exactly once (Q 16bpp RGB565
#     fbdev; empty CPQ_EFI_VIDEO keeps the upstream 32bpp default)
#   - the stock boot-kernel entry for the pinned boot kernel (from
#     work/upstream.env or cache/info.json) exists and has no active devicetree
#     line; the stock DTB still exists
#   - the merged DTB enables SE0 SPI (spidev@0 = m5stack,m5io-hub), disables
#     SE0 I2C and the ANX7625 encoder, contains elida,jd9852, and binds the
#     battery node to m5stack,bq27220-m5 for the out-of-tree BQ27xxx driver
#   - optional fsck.vfat -n consistency check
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
            echo "usage: $0 [--allow-disabled] [ESP_IMAGE]"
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
CACHE_DIR="${CACHE_DIR:-cache}"
ESP_PARTITION="${ESP_PARTITION:-disk-sdcard.img1}"
CPQ_EFI_ENTRY="${CPQ_EFI_ENTRY:-cardputerzeroq.conf}"
CPQ_EFI_TIMEOUT="${CPQ_EFI_TIMEOUT:-0}"
CPQ_EFI_VIDEO="${CPQ_EFI_VIDEO:-}"
MERGED_DTB_REL="dtb/qcom/qrb2210-arduino-imola-cardputerzeroq.dtb"
MERGED_DTB_ABS="/$MERGED_DTB_REL"
STOCK_DTB_REL="dtb/qcom/qrb2210-arduino-imola.dtb"

case "$CPQ_EFI_ENTRY" in
    *.conf) ;;
    *) CPQ_EFI_ENTRY="$CPQ_EFI_ENTRY.conf" ;;
esac

CHECKS=0
FAILURES=0
WARNINGS=0

ok() {
    CHECKS=$((CHECKS + 1))
    printf '  [ok]   %s\n' "$*"
}

fail() {
    CHECKS=$((CHECKS + 1))
    FAILURES=$((FAILURES + 1))
    printf '  [FAIL] %s\n' "$*" >&2
}

warn() {
    WARNINGS=$((WARNINGS + 1))
    printf '  [warn] %s\n' "$*" >&2
}

note() {
    printf '  [info] %s\n' "$*"
}

check_file() {
    local rel="$1"
    if [ -f "$MNT/$rel" ]; then
        ok "/$rel"
    else
        fail "missing: /$rel"
    fi
}

# Print every active (non-comment) value of KEY from a systemd-boot entry or
# loader.conf. Paths and titles in the stock entries use column alignment.
active_values() {
    local file="$1" key="$2"
    awk -v k="$key" '!/^[[:space:]]*#/ && $1 == k { print $2 }' \
        "$file" 2>/dev/null || true
}

active_value() {
    local file="$1" key="$2"
    awk -v k="$key" '!/^[[:space:]]*#/ && $1 == k { print $2; exit }' \
        "$file" 2>/dev/null || true
}

active_title() {
    local file="$1"
    awk '!/^[[:space:]]*#/ && $1 == "title" {
        sub(/^[[:space:]]*title[[:space:]]+/, "")
        print
        exit
    }' "$file" 2>/dev/null || true
}

check_fdtget() {
    local dtb="$1" node="$2" prop="$3" expected="$4" actual
    actual="$(fdtget "$dtb" "$node" "$prop" 2>/dev/null || true)"
    if [ "$actual" = "$expected" ]; then
        ok "$node $prop = $actual"
    else
        fail "$node $prop = '${actual:-<missing>}', expected '$expected'"
    fi
}

# --- Preconditions ----------------------------------------------------------

if [ "${CPQ_ENABLE:-yes}" != "yes" ]; then
    if [ "$ALLOW_DISABLED" -eq 1 ]; then
        echo "CPQ_ENABLE=${CPQ_ENABLE:-} in config/build.conf; EFI verification explicitly skipped (--allow-disabled / VERIFY_ALLOW_DISABLED=1)"
        exit 0
    fi
    echo "ERROR: CPQ_ENABLE=${CPQ_ENABLE:-} in config/build.conf; refusing to report a skipped EFI stage as verified." >&2
    echo "Pass --allow-disabled or VERIFY_ALLOW_DISABLED=1 to skip explicitly." >&2
    exit 1
fi

if [ "$(id -u)" -ne 0 ]; then
    echo "must run as root (loop mount): sudo $0 [ESP_IMAGE]" >&2
    exit 1
fi

IMAGE="${1:-${ESP_IMAGE:-}}"
if [ -z "$IMAGE" ]; then
    IMAGE="$(find "$WORK_DIR/upstream" -type f -name "$ESP_PARTITION" -print -quit 2>/dev/null || true)"
fi
if [ -z "$IMAGE" ] || [ ! -f "$IMAGE" ]; then
    echo "ESP image not found: ${IMAGE:-$WORK_DIR/upstream/*/$ESP_PARTITION}" >&2
    echo "usage: sudo $0 [ESP_IMAGE]" >&2
    exit 1
fi

echo "==> FAT filesystem"
FSCK=""
if command -v fsck.vfat >/dev/null 2>&1; then
    FSCK="fsck.vfat"
elif command -v fsck.fat >/dev/null 2>&1; then
    FSCK="fsck.fat"
fi
if [ -z "$FSCK" ]; then
    note "fsck.vfat not available; skipping FAT consistency check"
elif fsck_out="$("$FSCK" -n "$IMAGE" 2>&1)"; then
    ok "$FSCK -n: clean"
else
    fail "$FSCK -n reported filesystem issues"
    printf '%s\n' "$fsck_out" | sed 's/^/      /' >&2
fi

MNT="$(mktemp -d)"
cleanup() {
    umount "$MNT" 2>/dev/null || true
    rmdir "$MNT" 2>/dev/null || true
}
trap cleanup EXIT

echo "==> mounting $IMAGE read-only"
if ! mount -o loop,ro "$IMAGE" "$MNT"; then
    echo "failed to mount $IMAGE on $MNT" >&2
    exit 1
fi

# --- Boot kernel ------------------------------------------------------------

upstream_kernel=""
if [ -f "$WORK_DIR/upstream.env" ]; then
    # shellcheck source=/dev/null
    source "$WORK_DIR/upstream.env"
    upstream_kernel="${KERNEL:-}"
fi

boot_kver=""
boot_source=""
if [ -n "$upstream_kernel" ]; then
    boot_kver="${upstream_kernel#linux-image-}"
    boot_source="$WORK_DIR/upstream.env"
elif [ -f "$CACHE_DIR/info.json" ] && command -v python3 >/dev/null 2>&1; then
    kernel="$(python3 - "$CACHE_DIR/info.json" "${BOARD:-}" "${UPSTREAM_VERSION:-}" <<'PY'
import json
import sys

index, board, version = sys.argv[1:4]
try:
    with open(index, encoding="utf-8") as fh:
        data = json.load(fh)
except Exception:
    sys.exit(0)

releases = data.get("releases") or []
match = [
    r for r in releases
    if (not board or r.get("board") == board)
    and (not version or r.get("version") == version)
]
if not match and not version:
    latest = data.get("latest") or {}
    if latest.get("kernel") and (not board or latest.get("board") == board):
        match = [latest]
if match:
    print(match[-1].get("kernel", ""))
PY
)" || true
    if [ -n "$kernel" ]; then
        boot_kver="${kernel#linux-image-}"
        boot_source="$CACHE_DIR/info.json (UPSTREAM_VERSION=${UPSTREAM_VERSION:-latest}, BOARD=${BOARD:-})"
    fi
fi

echo "==> boot kernel"
if [ -n "$boot_kver" ]; then
    note "boot kernel: $boot_kver (from $boot_source)"
else
    warn "could not determine the boot kernel from $WORK_DIR/upstream.env or $CACHE_DIR/info.json; checking stock entries generically"
fi

# --- Stock ESP layout -------------------------------------------------------

echo "==> ESP layout"
check_file "EFI/systemd/systemd-bootaa64.efi"
check_file "$STOCK_DTB_REL"

# --- loader.conf ------------------------------------------------------------

echo "==> loader/loader.conf"
loader_conf="$MNT/loader/loader.conf"
if [ ! -f "$loader_conf" ]; then
    fail "missing /loader/loader.conf"
else
    ok "/loader/loader.conf"

    defaults="$(active_values "$loader_conf" default)"
    if [ -z "$defaults" ]; then
        fail "loader.conf has no active default line"
    elif [ "$defaults" = "$CPQ_EFI_ENTRY" ]; then
        ok "active default: $defaults"
    else
        fail "loader.conf active default is '$defaults', expected '$CPQ_EFI_ENTRY'"
    fi

    timeouts="$(active_values "$loader_conf" timeout)"
    if [ -z "$timeouts" ]; then
        fail "loader.conf has no active timeout line"
    elif [ "$timeouts" = "$CPQ_EFI_TIMEOUT" ]; then
        ok "active timeout: $timeouts"
    else
        fail "loader.conf active timeout is '$timeouts', expected '$CPQ_EFI_TIMEOUT'"
    fi
fi

# --- CardputerZeroQ boot entry ----------------------------------------------

echo "==> driver boot entry /loader/entries/$CPQ_EFI_ENTRY"
entry="$MNT/loader/entries/$CPQ_EFI_ENTRY"
if [ ! -f "$entry" ]; then
    fail "missing /loader/entries/$CPQ_EFI_ENTRY"
else
    ok "/loader/entries/$CPQ_EFI_ENTRY"

    title="$(active_title "$entry")"
    if [ -z "$title" ]; then
        fail "entry has no active title line"
    else
        case "$title" in
            *CardputerZeroQ*) ok "title: $title" ;;
            *) fail "entry title does not mention CardputerZeroQ: $title" ;;
        esac
    fi

    dt="$(active_values "$entry" devicetree)"
    if [ -z "$dt" ]; then
        fail "entry has no active devicetree line"
    elif [ "$dt" = "$MERGED_DTB_ABS" ]; then
        ok "devicetree $MERGED_DTB_ABS"
    else
        fail "entry devicetree is '$dt', expected '$MERGED_DTB_ABS'"
    fi

    for key in linux initrd; do
        rel="$(active_value "$entry" "$key")"
        if [ -z "$rel" ]; then
            fail "entry has no active '$key' line"
        elif [ "${rel#/}" = "$rel" ]; then
            fail "entry '$key' path is not absolute: $rel"
        elif [ -f "$MNT$rel" ]; then
            ok "$key -> $rel"
        else
            fail "entry '$key' target missing on ESP: $rel"
        fi
    done

    if [ -n "$CPQ_EFI_VIDEO" ]; then
        entry_options="$(awk '!/^[[:space:]]*#/ && $1 == "options" { $1 = ""; print }' "$entry")"
        video_count="$(printf '%s\n' "$entry_options" |
            tr -s '[:space:]' '\n' |
            grep -c -x -F -- "$CPQ_EFI_VIDEO" || true)"
        if [ "$video_count" -eq 1 ]; then
            ok "options includes $CPQ_EFI_VIDEO"
        elif [ "$video_count" -eq 0 ]; then
            fail "entry options do not include $CPQ_EFI_VIDEO"
        else
            fail "entry options include $CPQ_EFI_VIDEO $video_count times (expected once)"
        fi
    else
        note "CPQ_EFI_VIDEO is empty; upstream fbdev default (32bpp) is kept"
    fi
fi

# --- Stock boot-kernel entry ------------------------------------------------

echo "==> stock boot entry"
entry_dir="$MNT/loader/entries"
stock_entries=()
if [ ! -d "$entry_dir" ]; then
    fail "missing /loader/entries on ESP"
else
    while IFS= read -r candidate; do
        base="$(basename "$candidate")"
        if [ "$base" = "$CPQ_EFI_ENTRY" ]; then
            continue
        fi
        case "$base" in
            cardputerzeroq*.conf) continue ;;
        esac
        if [ -n "$boot_kver" ]; then
            version="$(active_value "$candidate" version)"
            matched=0
            if [ "$version" = "$boot_kver" ]; then
                matched=1
            fi
            case "$base" in
                *"-$boot_kver.conf") matched=1 ;;
            esac
            if [ "$matched" -ne 1 ]; then
                continue
            fi
        fi
        stock_entries+=("$candidate")
    done < <(find "$entry_dir" -maxdepth 1 -type f -name '*.conf' -print 2>/dev/null | sort)

    if [ "${#stock_entries[@]}" -eq 0 ]; then
        if [ -n "$boot_kver" ]; then
            fail "no stock boot entry for kernel $boot_kver found in /loader/entries"
        else
            fail "no stock boot entry found in /loader/entries"
        fi
    else
        for candidate in "${stock_entries[@]}"; do
            base="$(basename "$candidate")"
            if [ -n "$boot_kver" ]; then
                ok "stock entry for $boot_kver: $base"
            else
                ok "stock entry: $base"
            fi
            stock_dt="$(active_values "$candidate" devicetree)"
            if [ -z "$stock_dt" ]; then
                ok "stock entry $base has no active devicetree"
            else
                fail "stock entry $base has an active devicetree line: $stock_dt"
            fi
        done
    fi
fi

# --- Merged DTB -------------------------------------------------------------

echo "==> merged DTB $MERGED_DTB_ABS"
merged="$MNT/$MERGED_DTB_REL"
if [ ! -f "$merged" ]; then
    fail "missing merged DTB: $MERGED_DTB_ABS"
else
    ok "found $MERGED_DTB_ABS ($(stat -c%s "$merged") bytes)"

    if ! command -v fdtget >/dev/null 2>&1; then
        fail "fdtget not found; install device-tree-compiler to validate $MERGED_DTB_ABS"
    else
        check_fdtget "$merged" "/soc@0/geniqup@4ac0000/spi@4a80000" "status" "okay"
        check_fdtget "$merged" "/soc@0/geniqup@4ac0000/i2c@4a80000" "status" "disabled"
        check_fdtget "$merged" "/soc@0/geniqup@4ac0000/i2c@4a84000/encoder@58" "status" "disabled"
        check_fdtget "$merged" "/soc@0/geniqup@4ac0000/spi@4a80000/spidev@0" "compatible" "m5stack,m5io-hub"
    fi

    if grep -a -q 'elida,jd9852' "$merged"; then
        ok "merged DTB strings include elida,jd9852"
    else
        fail "merged DTB does not contain the 'elida,jd9852' compat string"
    fi

    if grep -a -q 'm5stack,bq27220-m5' "$merged"; then
        ok "merged DTB strings include m5stack,bq27220-m5"
    else
        fail "merged DTB does not contain the 'm5stack,bq27220-m5' compat string"
    fi
fi

# --- Summary ----------------------------------------------------------------

echo
echo "==> summary"
printf 'checks: %d, passed: %d, failed: %d, warnings: %d\n' \
    "$CHECKS" "$((CHECKS - FAILURES))" "$FAILURES" "$WARNINGS"
if [ "$FAILURES" -eq 0 ]; then
    echo "PASS: EFI boot layout verified in $IMAGE"
    exit 0
else
    echo "FAIL: $FAILURES check(s) failed in $IMAGE" >&2
    exit 1
fi
