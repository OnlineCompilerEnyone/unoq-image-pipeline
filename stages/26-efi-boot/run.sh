#!/usr/bin/env bash
#
# 26-efi-boot: configure the systemd-boot EFI partition for CardputerZeroQ.
#
# The upstream image keeps its ESP in disk-sdcard.img1 (FAT32, mounted at
# /boot/efi) and boots through systemd-boot entries under /loader/entries.
# This stage installs the merged CardputerZeroQ DTB, adds a new boot entry
# that points at it, appends the configured kernel ``video=`` option (RGB565
# fbdev on Q) to that entry's options, switches the default entry to that
# driver scheme, and sets the boot menu timeout to 0. The stock Debian entry
# is left untouched as the default-device-tree fallback.
#
# It also installs /usr/local/bin/cardputerzeroq-boot-mode so the default
# can be switched between the driver and stock schemes on a running device.
#
set -euo pipefail

# shellcheck source=../../lib/common.sh
source "$REPO_ROOT/lib/common.sh"
# shellcheck source=../../lib/buildinfo.sh
source "$REPO_ROOT/lib/buildinfo.sh"
source_state "$WORK_DIR/upstream.env"
source_state "$WORK_DIR/image.env"

if [ "${CPQ_ENABLE:-yes}" != "yes" ]; then
    log "CPQ_ENABLE=${CPQ_ENABLE:-}; skipping EFI boot configuration"
    exit 0
fi

require_cmd mount umount install mktemp find grep sed awk basename cp cmp \
    mountpoint tail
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
    # A single kernel command-line token only: no whitespace, quotes or
    # shell/video syntax beyond the video=<conn>:<mode>[-<bpp>] alphabet.
    [[ "$CPQ_EFI_VIDEO" =~ ^video=[A-Za-z0-9_.:+,@=-]+$ ]] ||
        die "invalid CPQ_EFI_VIDEO: $CPQ_EFI_VIDEO"
fi

BOOT_KVER="${KERNEL#linux-image-}"
[ -n "$BOOT_KVER" ] || die "cannot derive the kernel version from KERNEL=$KERNEL"

# The ESP image sits next to the rootfs image; fall back to a search in case
# the upstream tar layout changes.
ESP_IMG="$(dirname "$ROOTFS_IMG")/$ESP_PARTITION"
if [ ! -f "$ESP_IMG" ]; then
    ESP_IMG="$(find "$EXTRACT_DIR" -type f -name "$ESP_PARTITION" -print -quit 2>/dev/null || true)"
fi
[ -n "$ESP_IMG" ] && [ -f "$ESP_IMG" ] || die "ESP image not found: $ESP_PARTITION"

MERGED_DTB="$WORK_DIR/cardputerzeroq-efi/qrb2210-arduino-imola-cardputerzeroq.dtb"
[ -f "$MERGED_DTB" ] || die "merged DTB not found: $MERGED_DTB (run 25-cardputerzeroq first)"

BOOT_MODE_SRC="$STAGE_DIR/files/usr/local/bin/cardputerzeroq-boot-mode"
[ -f "$BOOT_MODE_SRC" ] || die "missing boot-mode script: $BOOT_MODE_SRC"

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
    # Unmount in reverse mount order (rootfs, then ESP). A failed umount is
    # reported instead of being hidden; retry lazily so no loop mount is left.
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
log "Mounting ESP $ESP_IMG on $ESP_MNT"
"${SUDO[@]}" mount -o loop "$ESP_IMG" "$ESP_MNT"
log "Mounting rootfs $ROOTFS_IMG on $ROOTFS_MNT"
"${SUDO[@]}" mount -o loop "$ROOTFS_IMG" "$ROOTFS_MNT"

ENTRY_DIR="$ESP_MNT/loader/entries"
LOADER_CONF="$ESP_MNT/loader/loader.conf"
DTB_DIR="$ESP_MNT/dtb/qcom"
[ -d "$ENTRY_DIR" ] || die "systemd-boot entries directory not found on ESP"
[ -f "$LOADER_CONF" ] || die "systemd-boot loader.conf not found on ESP"
[ -d "$DTB_DIR" ] || die "ESP DTB directory not found: /dtb/qcom"

# The merged DTB was built from the rootfs kernel package's stock DTB and
# video/sound overlay. The stock ESP carries its own copies; require them to
# be byte-identical so the merged DTB matches the ESP boot base.
ROOTFS_QCOM="$ROOTFS_MNT/usr/lib/linux-image-$BOOT_KVER/qcom"
ESP_BASE_DTB="$DTB_DIR/qrb2210-arduino-imola.dtb"
ESP_VIDEO_DTBO="$DTB_DIR/qrb2210-arduino-imola-video_sound-usbc.dtbo"
[ -f "$ESP_BASE_DTB" ] || die "stock DTB not found on ESP: /dtb/qcom/qrb2210-arduino-imola.dtb"
[ -f "$ESP_VIDEO_DTBO" ] || die "video/sound overlay not found on ESP: /dtb/qcom/qrb2210-arduino-imola-video_sound-usbc.dtbo"
cmp -s "$ESP_BASE_DTB" "$ROOTFS_QCOM/qrb2210-arduino-imola.dtb" ||
    die "ESP stock DTB differs from rootfs /usr/lib/linux-image-$BOOT_KVER/qcom/qrb2210-arduino-imola.dtb"
cmp -s "$ESP_VIDEO_DTBO" "$ROOTFS_QCOM/qrb2210-arduino-imola-video_sound-usbc.dtbo" ||
    die "ESP video/sound overlay differs from rootfs /usr/lib/linux-image-$BOOT_KVER/qcom"

# Find the stock entry for the boot kernel. The image uses a fixed
# /etc/kernel/entry-token (not the per-device machine-id), so prefer the
# "<entry-token>-<kver>.conf" name and fall back to scanning entry contents.
ENTRY_TOKEN=""
if [ -f "$ROOTFS_MNT/etc/kernel/entry-token" ]; then
    ENTRY_TOKEN="$(tr -d '[:space:]' <"$ROOTFS_MNT/etc/kernel/entry-token")"
fi

STOCK_ENTRY=""
if [ -n "$ENTRY_TOKEN" ] && [ -f "$ENTRY_DIR/$ENTRY_TOKEN-$BOOT_KVER.conf" ]; then
    STOCK_ENTRY="$ENTRY_DIR/$ENTRY_TOKEN-$BOOT_KVER.conf"
else
    while IFS= read -r candidate; do
        base="$(basename "$candidate")"
        case "$base" in
            "$CPQ_EFI_ENTRY" | cardputerzeroq*.conf) continue ;;
        esac
        candidate_dt="$(awk '!/^[[:space:]]*#/ && $1 == "devicetree" { print $2; exit }' "$candidate")"
        [ -z "$candidate_dt" ] || continue
        entry_version="$(awk '$1 == "version" { print $2; exit }' "$candidate")"
        if [ "$base" = "$ENTRY_TOKEN-$BOOT_KVER.conf" ] ||
            [ "$entry_version" = "$BOOT_KVER" ]; then
            STOCK_ENTRY="$candidate"
            break
        fi
    done < <(find "$ENTRY_DIR" -maxdepth 1 -type f -name '*.conf' | sort)
fi
[ -n "$STOCK_ENTRY" ] || die "stock boot entry for kernel $BOOT_KVER not found in $ENTRY_DIR"
STOCK_ID="$(basename "$STOCK_ENTRY")"
[ "$CPQ_EFI_ENTRY" != "$STOCK_ID" ] ||
    die "CPQ_EFI_ENTRY ($CPQ_EFI_ENTRY) would overwrite the stock boot entry"
STOCK_DT="$(awk '!/^[[:space:]]*#/ && $1 == "devicetree" { print $2; exit }' "$STOCK_ENTRY")"
[ -z "$STOCK_DT" ] || die "stock entry $STOCK_ID unexpectedly has a devicetree line: $STOCK_DT"
log "Stock device-tree entry: $STOCK_ID"

log "Installing merged DTB on ESP"
"${SUDO[@]}" cp "$MERGED_DTB" "$DTB_DIR/qrb2210-arduino-imola-cardputerzeroq.dtb"

# Derive the driver entry from the stock boot-kernel entry so kernel/initrd
# paths, options and machine-id stay in sync with the upstream layout. Append
# CPQ_EFI_VIDEO to the active options line (once; the stock entry is never
# modified) so the DRM fbdev selects the requested format.
sed -e '/^devicetree[[:space:]]/d' \
    -e 's|^title[[:space:]].*|title      Debian GNU/Linux 13 (trixie) - CardputerZeroQ|' \
    "$STOCK_ENTRY" | awk -v opt="$CPQ_EFI_VIDEO" '
        /^options[[:space:]]/ {
            if (opt != "" && index(" " $0 " ", " " opt " ") == 0)
                $0 = $0 " " opt
            print
            seen = 1
            next
        }
        { print }
        END {
            if (opt != "" && !seen)
                print "options     " opt
        }
    ' >"$TMP_DIR/$CPQ_EFI_ENTRY"
if [ -n "$(tail -c 1 "$TMP_DIR/$CPQ_EFI_ENTRY")" ]; then
    printf '\n' >>"$TMP_DIR/$CPQ_EFI_ENTRY"
fi
printf 'devicetree /dtb/qcom/qrb2210-arduino-imola-cardputerzeroq.dtb\n' \
    >>"$TMP_DIR/$CPQ_EFI_ENTRY"
"${SUDO[@]}" cp "$TMP_DIR/$CPQ_EFI_ENTRY" "$ENTRY_DIR/$CPQ_EFI_ENTRY"

# Boot the driver scheme by default with no menu delay. systemd-boot still
# shows the menu when a key is held during boot, and the stock entry remains
# selectable as the default-device-tree fallback.
awk -v def="$CPQ_EFI_ENTRY" -v timeout="$CPQ_EFI_TIMEOUT" '
    /^default[[:space:]]/ { next }
    /^timeout[[:space:]]/ { next }
    { print }
    END {
        print "default " def
        print "timeout " timeout
    }
' "$LOADER_CONF" >"$TMP_DIR/loader.conf"
"${SUDO[@]}" cp "$TMP_DIR/loader.conf" "$LOADER_CONF"

log "Installing cardputerzeroq-boot-mode"
awk -v entry="$CPQ_EFI_ENTRY" -v timeout="$CPQ_EFI_TIMEOUT" '
    /^DRIVER_ENTRY=/ { print "DRIVER_ENTRY=\"" entry "\""; next }
    /^BOOT_TIMEOUT=/ { print "BOOT_TIMEOUT=\"" timeout "\""; next }
    { print }
' "$BOOT_MODE_SRC" >"$TMP_DIR/cardputerzeroq-boot-mode"
"${SUDO[@]}" install -D -m 0755 "$TMP_DIR/cardputerzeroq-boot-mode" \
    "$ROOTFS_MNT/usr/local/bin/cardputerzeroq-boot-mode"

log "Recording EFI boot provenance in /etc/buildinfo"
buildinfo_compose "$ROOTFS_MNT/etc/buildinfo" "$BUILDINFO_CPQ_EFI_DROP" \
    "CPQ_EFI_DTB=/dtb/qcom/qrb2210-arduino-imola-cardputerzeroq.dtb" \
    "CPQ_EFI_ENTRY=$CPQ_EFI_ENTRY" \
    "CPQ_EFI_VIDEO=$CPQ_EFI_VIDEO" \
    "CPQ_BOOT_TIMEOUT=$CPQ_EFI_TIMEOUT" \
    "CPQ_STOCK_ENTRY=$STOCK_ID" >"$TMP_DIR/buildinfo"
"${SUDO[@]}" cp "$TMP_DIR/buildinfo" "$ROOTFS_MNT/etc/buildinfo"

"${SUDO[@]}" sync
cleanup || die "failed to unmount ESP/rootfs"
trap - EXIT
log "EFI boot configured: default=$CPQ_EFI_ENTRY timeout=$CPQ_EFI_TIMEOUT stock=$STOCK_ID video=${CPQ_EFI_VIDEO:-<default>}"
