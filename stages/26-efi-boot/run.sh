#!/usr/bin/env bash
#
# 26-efi-boot: verify the CardputerZeroQ boot configuration installed by the
# upstream CardputerQ installer, and record EFI boot provenance.
#
# Stage 25 mounts the rootfs + ESP and runs modules/CardputerQ/install.sh,
# which owns the merged DTB, systemd-boot driver entry, video= kernel option
# and cardputerzeroq-boot-mode installation. This stage mounts the images
# read-only for the ESP, verifies the resulting layout, keeps the stock entry
# untouched, and writes the CPQ_EFI_* keys to /etc/buildinfo. It does not
# modify the ESP.
#
set -euo pipefail

# shellcheck source=../../lib/common.sh
source "$REPO_ROOT/lib/common.sh"
# shellcheck source=../../lib/buildinfo.sh
source "$REPO_ROOT/lib/buildinfo.sh"
source_state "$WORK_DIR/upstream.env"
source_state "$WORK_DIR/image.env"

if [ "${CPQ_ENABLE:-yes}" != "yes" ]; then
    log "CPQ_ENABLE=${CPQ_ENABLE:-}; skipping EFI boot verification"
    exit 0
fi

require_cmd mount umount install mktemp find grep awk basename cmp cp \
    mountpoint fdtget tr
[ -n "${ESP_PARTITION:-}" ] || die "ESP_PARTITION is not set"
[ -n "${CPQ_EFI_ENTRY:-}" ] || die "CPQ_EFI_ENTRY is not set"
[ -n "${CPQ_EFI_TIMEOUT:-}" ] || die "CPQ_EFI_TIMEOUT is not set"

case "$CPQ_EFI_ENTRY" in
    *.conf) ;;
    *) CPQ_EFI_ENTRY="$CPQ_EFI_ENTRY.conf" ;;
esac
[[ "$CPQ_EFI_ENTRY" =~ ^[A-Za-z0-9][A-Za-z0-9._+-]*\.conf$ ]] ||
    die "invalid CPQ_EFI_ENTRY: $CPQ_EFI_ENTRY"
[[ "$CPQ_EFI_TIMEOUT" =~ ^(menu-force|menu-hidden|menu-disabled|[0-9]+)$ ]] ||
    die "invalid CPQ_EFI_TIMEOUT: $CPQ_EFI_TIMEOUT"

CPQ_EFI_VIDEO="${CPQ_EFI_VIDEO:-}"
if [ -n "$CPQ_EFI_VIDEO" ]; then
    [[ "$CPQ_EFI_VIDEO" =~ ^video=[A-Za-z0-9_.:+,@=-]+$ ]] ||
        die "invalid CPQ_EFI_VIDEO: $CPQ_EFI_VIDEO"
fi

BOOT_KVER="${KERNEL#linux-image-}"
[ -n "$BOOT_KVER" ] || die "cannot derive the kernel version from KERNEL=$KERNEL"

ESP_IMG="$(dirname "$ROOTFS_IMG")/$ESP_PARTITION"
if [ ! -f "$ESP_IMG" ]; then
    ESP_IMG="$(find "$EXTRACT_DIR" -type f -name "$ESP_PARTITION" -print -quit 2>/dev/null || true)"
fi
[ -n "$ESP_IMG" ] && [ -f "$ESP_IMG" ] || die "ESP image not found: $ESP_PARTITION"

SUDO=()
if [ "$(id -u)" -ne 0 ]; then
    SUDO=(sudo)
fi

ESP_MNT="$WORK_DIR/esp"
ROOTFS_MNT="$WORK_DIR/rootfs"
TMP_DIR="$(mktemp -d)"

cleanup() {
    local rc=0
    local mnt
    set +e
    rm -rf "$TMP_DIR"
    for mnt in "$ROOTFS_MNT" "$ESP_MNT"; do
        if mountpoint -q "$mnt" 2>/dev/null; then
            "${SUDO[@]}" umount "$mnt" || {
                warn "failed to unmount $mnt; trying lazy unmount"
                "${SUDO[@]}" umount -l "$mnt" 2>/dev/null || rc=1
            }
        fi
        rmdir "$mnt" 2>/dev/null
    done
    return "$rc"
}
trap 'rc=$?; cleanup || true; exit "$rc"' EXIT

mkdir -p "$ESP_MNT" "$ROOTFS_MNT"
log "Mounting ESP $ESP_IMG read-only on $ESP_MNT"
"${SUDO[@]}" mount -o loop,ro "$ESP_IMG" "$ESP_MNT"
log "Mounting rootfs $ROOTFS_IMG on $ROOTFS_MNT"
"${SUDO[@]}" mount -o loop "$ROOTFS_IMG" "$ROOTFS_MNT"

ENTRY_DIR="$ESP_MNT/loader/entries"
LOADER_CONF="$ESP_MNT/loader/loader.conf"
DTB_DIR="$ESP_MNT/dtb/qcom"
MERGED_DTB_REL="qrb2210-arduino-imola-cardputerzeroq.dtb"
ESP_MERGED_DTB="$DTB_DIR/$MERGED_DTB_REL"

active_value() {
    local key="$1" file="$2"
    awk -v k="$key" '!/^[[:space:]]*#/ && $1 == k { print $2; exit }' "$file" 2>/dev/null || true
}

count_option() {
    local file="$1" opt="$2"
    awk '!/^[[:space:]]*#/ && $1 == "options" { $1 = ""; print }' "$file" |
        tr -s '[:space:]' '\n' |
        grep -c -x -F -- "$opt" || true
}

expect_fdtget() {
    local node="$1" prop="$2" want="$3" got
    got="$(fdtget "$ESP_MERGED_DTB" "$node" "$prop" 2>/dev/null || true)"
    [ "$got" = "$want" ] || die "merged DTB: $node $prop='${got:-<missing>}', expected '$want'"
}

[ -d "$ENTRY_DIR" ] || die "systemd-boot entries directory not found on ESP"
[ -f "$LOADER_CONF" ] || die "systemd-boot loader.conf not found on ESP"
[ -d "$DTB_DIR" ] || die "ESP DTB directory not found: /dtb/qcom"

ROOTFS_QCOM="$ROOTFS_MNT/usr/lib/linux-image-$BOOT_KVER/qcom"
ESP_BASE_DTB="$DTB_DIR/qrb2210-arduino-imola.dtb"
ESP_VIDEO_DTBO="$DTB_DIR/qrb2210-arduino-imola-video_sound-usbc.dtbo"
[ -f "$ESP_BASE_DTB" ] || die "stock DTB not found on ESP: /dtb/qcom/qrb2210-arduino-imola.dtb"
[ -f "$ESP_VIDEO_DTBO" ] || die "video/sound overlay not found on ESP: /dtb/qcom/qrb2210-arduino-imola-video_sound-usbc.dtbo"
cmp -s "$ESP_BASE_DTB" "$ROOTFS_QCOM/qrb2210-arduino-imola.dtb" ||
    die "ESP stock DTB differs from rootfs /usr/lib/linux-image-$BOOT_KVER/qcom/qrb2210-arduino-imola.dtb"
cmp -s "$ESP_VIDEO_DTBO" "$ROOTFS_QCOM/qrb2210-arduino-imola-video_sound-usbc.dtbo" ||
    die "ESP video/sound overlay differs from rootfs /usr/lib/linux-image-$BOOT_KVER/qcom"

[ -f "$ESP_MERGED_DTB" ] || die "merged DTB not installed on ESP: /dtb/qcom/$MERGED_DTB_REL"
expect_fdtget "/soc@0/geniqup@4ac0000/spi@4a80000" status okay
expect_fdtget "/soc@0/geniqup@4ac0000/i2c@4a80000" status disabled
expect_fdtget "/soc@0/geniqup@4ac0000/i2c@4a84000/encoder@58" status disabled
expect_fdtget "/soc@0/geniqup@4ac0000/spi@4a80000/spidev@0" compatible "m5stack,m5io-hub"
grep -a -q 'elida,jd9852' "$ESP_MERGED_DTB" || die "merged DTB misses the JD9852 panel"
grep -a -q 'm5stack,m5io-hub' "$ESP_MERGED_DTB" || die "merged DTB misses the M5IO-HUB node"
grep -a -q 'm5stack,bq27220-m5' "$ESP_MERGED_DTB" || die "merged DTB misses the M5Stack BQ27220 node"

# Find the stock entry for the boot kernel; the upstream installer must have
# left it untouched and without an active devicetree line.
ENTRY_TOKEN=""
if [ -f "$ROOTFS_MNT/etc/kernel/entry-token" ]; then
    ENTRY_TOKEN="$(tr -d '[:space:]' <"$ROOTFS_MNT/etc/kernel/entry-token")"
fi

STOCK_ENTRY=""
if [ -f "$ENTRY_DIR/$ENTRY_TOKEN-$BOOT_KVER.conf" ]; then
    STOCK_ENTRY="$ENTRY_DIR/$ENTRY_TOKEN-$BOOT_KVER.conf"
else
    while IFS= read -r candidate; do
        base="$(basename "$candidate")"
        case "$base" in
            "$CPQ_EFI_ENTRY" | cardputerzeroq*.conf) continue ;;
        esac
        [ -z "$(active_value devicetree "$candidate")" ] || continue
        if [ "$(active_value version "$candidate")" = "$BOOT_KVER" ]; then
            STOCK_ENTRY="$candidate"
            break
        fi
    done < <(find "$ENTRY_DIR" -maxdepth 1 -type f -name '*.conf' | sort)
fi
[ -n "$STOCK_ENTRY" ] || die "stock boot entry for kernel $BOOT_KVER not found in $ENTRY_DIR"
STOCK_ID="$(basename "$STOCK_ENTRY")"
[ "$CPQ_EFI_ENTRY" != "$STOCK_ID" ] ||
    die "CPQ_EFI_ENTRY ($CPQ_EFI_ENTRY) overwrote the stock boot entry"
[ -z "$(active_value devicetree "$STOCK_ENTRY")" ] ||
    die "stock entry $STOCK_ID unexpectedly has a devicetree line"

# Driver entry installed by the upstream installer.
ENTRY="$ENTRY_DIR/$CPQ_EFI_ENTRY"
[ -f "$ENTRY" ] || die "driver boot entry missing: /loader/entries/$CPQ_EFI_ENTRY"
title="$(awk '!/^[[:space:]]*#/ && $1 == "title" {
    sub(/^[[:space:]]*title[[:space:]]+/, "")
    print
    exit
}' "$ENTRY")"
case "$title" in
    *CardputerZeroQ*) ;;
    *) die "driver entry title does not mention CardputerZeroQ: $title" ;;
esac
[ "$(active_value devicetree "$ENTRY")" = "/dtb/qcom/$MERGED_DTB_REL" ] ||
    die "driver entry devicetree is not /dtb/qcom/$MERGED_DTB_REL"
for key in linux initrd; do
    rel="$(active_value "$key" "$ENTRY")"
    [ -n "$rel" ] || die "driver entry has no active '$key' line"
    case "$rel" in
        /*) [ -f "$ESP_MNT$rel" ] || die "driver entry '$key' target missing on ESP: $rel" ;;
        *) die "driver entry '$key' path is not absolute: $rel" ;;
    esac
done
if [ -n "$CPQ_EFI_VIDEO" ]; then
    video_count="$(count_option "$ENTRY" "$CPQ_EFI_VIDEO")"
    [ "$video_count" -eq 1 ] ||
        die "driver entry options include '$CPQ_EFI_VIDEO' $video_count times (expected once)"
    [ -f "$ROOTFS_MNT/etc/kernel/cmdline" ] ||
        die "missing /etc/kernel/cmdline in rootfs (upstream install did not run?)"
    cmdline_count="$(tr -s '[:space:]' '\n' <"$ROOTFS_MNT/etc/kernel/cmdline" |
        grep -c -x -F -- "$CPQ_EFI_VIDEO" || true)"
    [ "$cmdline_count" -eq 1 ] ||
        die "/etc/kernel/cmdline includes '$CPQ_EFI_VIDEO' $cmdline_count times (expected once)"
else
    # Empty CPQ_EFI_VIDEO means keep the upstream 32bpp fbdev default: reject
    # any leftover video= token from an earlier install.
    entry_video="$(awk '!/^[[:space:]]*#/ && $1 == "options" { $1 = ""; print }' \
        "$ENTRY" | tr -s '[:space:]' '\n' | grep -E '^video=' || true)"
    [ -z "$entry_video" ] ||
        die "driver entry options contain video= tokens while CPQ_EFI_VIDEO is empty: $entry_video"
    if [ -f "$ROOTFS_MNT/etc/kernel/cmdline" ]; then
        cmdline_video="$(tr -s '[:space:]' '\n' <"$ROOTFS_MNT/etc/kernel/cmdline" |
            grep -E '^video=' || true)"
        [ -z "$cmdline_video" ] ||
            die "/etc/kernel/cmdline contains video= tokens while CPQ_EFI_VIDEO is empty: $cmdline_video"
    fi
fi

[ "$(active_value default "$LOADER_CONF")" = "$CPQ_EFI_ENTRY" ] ||
    die "loader.conf default is not $CPQ_EFI_ENTRY"
[ "$(active_value timeout "$LOADER_CONF")" = "$CPQ_EFI_TIMEOUT" ] ||
    die "loader.conf timeout is not $CPQ_EFI_TIMEOUT"

[ -x "$ROOTFS_MNT/usr/local/bin/cardputerzeroq-boot-mode" ] ||
    die "missing executable /usr/local/bin/cardputerzeroq-boot-mode (upstream install did not run?)"

log "Verified upstream boot config: stock=$STOCK_ID driver=$CPQ_EFI_ENTRY video=${CPQ_EFI_VIDEO:-<none>}"

log "Recording EFI boot provenance in /etc/buildinfo"
buildinfo_compose "$ROOTFS_MNT/etc/buildinfo" "$BUILDINFO_CPQ_EFI_DROP" \
    "CPQ_EFI_DTB=/dtb/qcom/$MERGED_DTB_REL" \
    "CPQ_EFI_ENTRY=$CPQ_EFI_ENTRY" \
    "CPQ_EFI_VIDEO=$CPQ_EFI_VIDEO" \
    "CPQ_BOOT_TIMEOUT=$CPQ_EFI_TIMEOUT" \
    "CPQ_STOCK_ENTRY=$STOCK_ID" >"$TMP_DIR/buildinfo"
"${SUDO[@]}" cp "$TMP_DIR/buildinfo" "$ROOTFS_MNT/etc/buildinfo"

"${SUDO[@]}" sync
cleanup || die "failed to unmount ESP/rootfs"
trap - EXIT
log "EFI boot configured and verified: default=$CPQ_EFI_ENTRY timeout=$CPQ_EFI_TIMEOUT stock=$STOCK_ID video=${CPQ_EFI_VIDEO:-<none>}"
