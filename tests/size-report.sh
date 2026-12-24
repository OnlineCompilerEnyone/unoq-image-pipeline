#!/usr/bin/env bash
#
# Produce a size report for the unpacked rootfs, EFI System Partition and home
# partition images. Runs on the build host (needs root for the read-only loop
# mounts) and is intended for CI.
#
set -euo pipefail

cd "$(dirname "$0")/.."
# shellcheck source=../config/build.conf
source config/build.conf

WORK_DIR="${WORK_DIR:-work}"
DIST_DIR="${DIST_DIR:-dist}"
ROOTFS_PARTITION="${ROOTFS_PARTITION:-disk-sdcard.img2}"
ESP_PARTITION="${ESP_PARTITION:-disk-sdcard.img1}"
HOME_PARTITION="${HOME_PARTITION:-disk-sdcard.img3}"

img="$(find "$WORK_DIR/upstream" -type f -name "$ROOTFS_PARTITION" -print -quit 2>/dev/null || true)"
esp_img="$(find "$WORK_DIR/upstream" -type f -name "$ESP_PARTITION" -print -quit 2>/dev/null || true)"
home_img="$(find "$WORK_DIR/upstream" -type f -name "$HOME_PARTITION" -print -quit 2>/dev/null || true)"
[ -n "$img" ] || {
    echo "rootfs image not found under $WORK_DIR/upstream" >&2
    exit 1
}

MNT="$(mktemp -d)"
ESP_MNT=""
HOME_MNT=""
cleanup() {
    if [ -n "${HOME_MNT:-}" ]; then
        umount "$HOME_MNT" 2>/dev/null || true
        rmdir "$HOME_MNT" 2>/dev/null || true
    fi
    if [ -n "${ESP_MNT:-}" ]; then
        umount "$ESP_MNT" 2>/dev/null || true
        rmdir "$ESP_MNT" 2>/dev/null || true
    fi
    umount "$MNT" 2>/dev/null || true
    rmdir "$MNT" 2>/dev/null || true
}
trap cleanup EXIT

mount -o loop,ro "$img" "$MNT"
if [ -n "$esp_img" ]; then
    esp_tmp="$(mktemp -d)"
    if mount -o loop,ro "$esp_img" "$esp_tmp"; then
        ESP_MNT="$esp_tmp"
    else
        echo "warning: could not mount ESP $esp_img" >&2
        rmdir "$esp_tmp" 2>/dev/null || true
    fi
fi
if [ -n "$home_img" ]; then
    home_tmp="$(mktemp -d)"
    if mount -o loop,ro "$home_img" "$home_tmp"; then
        HOME_MNT="$home_tmp"
    else
        echo "warning: could not mount home partition $home_img" >&2
        rmdir "$home_tmp" 2>/dev/null || true
    fi
fi
mkdir -p "$DIST_DIR"

report="$DIST_DIR/size-report.txt"
{
    echo "# UNO Q image size report"
    echo "generated: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
    echo "image: $(basename "$img")"
    ls -lh "$img"

    echo
    echo "## ext4"
    dumpe2fs -h "$img" 2>/dev/null |
        grep -E '^(Filesystem volume name|Filesystem UUID|Block count|Free blocks|Block size|Inode count|Filesystem features):'
    df -h "$MNT" | tail -1
    echo "rootfs sha256: $(sha256sum "$img" 2>/dev/null | awk '{print $1}')"

    echo
    echo "## top-level directories (du -xhd1)"
    du -xhd1 "$MNT" 2>/dev/null | sort -h

    echo
    echo "## largest files (du -xah, top 60)"
    du -xah "$MNT" 2>/dev/null | sort -h | tail -60

    echo
    echo "## selected subtrees"
    for dir in var/lib/docker var/lib/containerd opt/arduino usr/lib/modules usr/share/doc var/cache; do
        if [ -d "$MNT/$dir" ]; then
            du -sh "$MNT/$dir" 2>/dev/null
        fi
    done

    echo
    echo "## largest installed packages (Installed-Size KB)"
    if chroot "$MNT" /usr/bin/dpkg-query -Wf '${Installed-Size}\t${Package}\n' 2>/dev/null |
        sort -n | tail -50; then
        :
    else
        echo "dpkg-query unavailable; parsing /var/lib/dpkg/status"
        awk '
            /^Package:/ {pkg=$2}
            /^Installed-Size:/ {print $2 "\t" pkg}
        ' "$MNT/var/lib/dpkg/status" | sort -n | tail -50
    fi

    echo
    echo "## CardputerZeroQ"
    echo "-- /etc/buildinfo"
    if [ -f "$MNT/etc/buildinfo" ]; then
        grep -E '^(PRODUCT|UPSTREAM_VERSION|CPQ_REPO|CPQ_COMMIT|CPQ_KVERS|CPQ_PATCHES)=' \
            "$MNT/etc/buildinfo" 2>/dev/null | sort || true
    else
        echo "missing /etc/buildinfo"
    fi

    echo "-- modules (extra/ and updates/)"
    find "$MNT/lib/modules" -type f -name '*.ko' \
        \( -path '*/extra/*' -o -path '*/updates/*' \) \
        -printf '%P\n' 2>/dev/null | sort || true

    echo "-- DT overlays"
    find "$MNT/boot/firmware/overlays" -maxdepth 1 -type f -name '*.dtbo' \
        -printf '%f\n' 2>/dev/null | sort || true

    echo "-- flash devcfg / programming XML"
    FLASH_DIR="$(dirname "$img")/flash"
    if [ -d "$FLASH_DIR" ]; then
        for f in devcfg.mbn devcfg_SPI.mbn; do
            if [ -f "$FLASH_DIR/$f" ]; then
                printf 'present %8s  flash/%s sha256=%s\n' \
                    "$(stat -c '%s' "$FLASH_DIR/$f" 2>/dev/null || echo '?')" \
                    "$f" "$(sha256sum "$FLASH_DIR/$f" 2>/dev/null | awk '{print $1}')"
            else
                echo "missing flash/$f"
            fi
        done
        for xml in "$FLASH_DIR"/rawprogram*.xml; do
            [ -f "$xml" ] || continue
            echo "rawprogram: $(basename "$xml")"
            grep -E 'label="devcfg_(a|b)"' "$xml" 2>/dev/null |
                sed -E 's/.*filename="([^"]+)".*label="([^"]+)".*/filename=\1 label=\2/' || true
        done
    else
        echo "missing flash directory: $FLASH_DIR"
    fi

    echo "-- userspace files"
    for rel in \
        etc/systemd/system/cpq-audio-gpio.service \
        etc/systemd/system/multi-user.target.wants/cpq-audio-gpio.service \
        etc/udev/rules.d/99-cardputer-keyboard.rules \
        etc/udev/rules.d/99-cardputerq-keyboard.rules \
        etc/udev/rules.d/99-cardputerq-lcd.rules \
        etc/wireplumber/wireplumber.conf.d/50-cpq-s16.conf \
        lib/firmware/bmi270-init-data.fw \
        usr/include/linux/m5io-hub-uapi.h \
        usr/local/bin/cpq-audio-gpio.sh \
        usr/local/bin/m5hub_main_probe.py \
        usr/local/bin/m5io_hubdev.py \
        usr/local/bin/m5io_hub_ota.py \
        usr/share/alsa/ucm2/Qualcomm/qcm2290/Arduino-Imola-HiFi.conf \
        usr/share/alsa/ucm2/conf.d/qcm2290/Arduino-Imola-1.0.conf \
        usr/share/keymaps/tca8418_keypad_m5stack_keymap.map; do
        if [ -e "$MNT/$rel" ]; then
            size="$(stat -Lc '%s' "$MNT/$rel" 2>/dev/null || echo '?')"
            printf 'present %8s  %s\n' "$size" "$rel"
        else
            printf 'missing %8s  %s\n' '-' "$rel"
        fi
    done | sort -k3 || true

    echo
    echo "## APPLaunch launcher"
    echo "-- /etc/buildinfo (launcher)"
    if [ -f "$MNT/etc/buildinfo" ]; then
        grep -E '^LAUNCHER_' "$MNT/etc/buildinfo" 2>/dev/null | sort || true
    else
        echo "missing /etc/buildinfo"
    fi
    echo "-- launcher files"
    for rel in \
        usr/share/APPLaunch/bin/M5CardputerZero-APPLaunch \
        usr/share/APPLaunch/bin/LaunchWizard \
        usr/lib/systemd/user/APPLaunch.service \
        etc/systemd/system/user@1000.service.d/10-cardputerzeroq.conf \
        etc/systemd/system/cpq-audio-gpio.service.d/40-cpq-timeout.conf \
        etc/udev/rules.d/10-cardputerzeroq-backlight.rules \
        etc/udev/rules.d/99-cardputerq-rfkill.rules \
        etc/polkit-1/rules.d/49-cpq-network.rules \
        etc/tmpfiles.d/applaunch-power.conf \
        etc/applaunch/platform \
        var/lib/systemd/linger/arduino \
        var/cache/APPLaunch/updates/installed.deb; do
        if [ -e "$MNT/$rel" ]; then
            size="$(stat -Lc '%s' "$MNT/$rel" 2>/dev/null || echo '?')"
            printf 'present %8s  %s\n' "$size" "$rel"
        else
            printf 'missing %8s  %s\n' '-' "$rel"
        fi
    done | sort -k3 || true
    echo "-- platform marker"
    if [ -f "$MNT/etc/applaunch/platform" ]; then
        printf 'content=%s owner=%s mode=%s\n' \
            "$(tr -d '\n' <"$MNT/etc/applaunch/platform" 2>/dev/null || true)" \
            "$(stat -c '%u:%g' "$MNT/etc/applaunch/platform" 2>/dev/null || echo '?')" \
            "$(stat -c '%a' "$MNT/etc/applaunch/platform" 2>/dev/null || echo '?')"
    else
        echo "missing /etc/applaunch/platform"
    fi
    echo "-- Q groups (audio video input gpiod cpq-network cpq-rfkill)"
    if [ -f "$MNT/etc/group" ]; then
        awk -F: '$1 == "audio" || $1 == "video" || $1 == "input" || $1 == "gpiod" ||
                 $1 == "cpq-network" || $1 == "cpq-rfkill" {
                     printf "%s gid=%s members=%s\n", $1, $3, $4
                 }' "$MNT/etc/group" | sort
    else
        echo "missing /etc/group"
    fi
    echo "-- update lock"
    if [ -f "$MNT/var/lib/dpkg/status" ]; then
        awk 'BEGIN { RS = "" } index($0, "Package: applaunch\n") == 1 {
                 n = split($0, lines, "\n")
                 for (i = 1; i <= n; i++) if (lines[i] ~ /^Status: /) print lines[i]
                 exit
             }' "$MNT/var/lib/dpkg/status"
    else
        echo "missing /var/lib/dpkg/status"
    fi
    for rel in etc/systemd/system/applaunch-updater.service \
        etc/systemd/system/applaunch-apps-updater.service \
        etc/systemd/system/applaunch-apt-update.service; do
        if [ -L "$MNT/$rel" ]; then
            printf '%s -> %s\n' "$rel" "$(readlink "$MNT/$rel")"
        elif [ -e "$MNT/$rel" ]; then
            printf '%s (regular file)\n' "$rel"
        else
            printf '%s absent\n' "$rel"
        fi
    done
    echo "-- LightDM targets and links"
    for rel in etc/systemd/system/lightdm.service \
        etc/systemd/system/display-manager.service \
        etc/systemd/system/default.target; do
        if [ -L "$MNT/$rel" ]; then
            printf '%s -> %s\n' "$rel" "$(readlink "$MNT/$rel")"
        elif [ -e "$MNT/$rel" ]; then
            printf '%s (regular file)\n' "$rel"
        else
            printf '%s absent\n' "$rel"
        fi
    done
    if [ -d "$MNT/etc/systemd/system" ]; then
        find "$MNT/etc/systemd/system" -mindepth 1 -maxdepth 2 -type l \
            \( -name 'lightdm.service' -o -name 'display-manager.service' \
            -o -name 'applaunch-updater.service' \) -printf '%P -> %l\n' 2>/dev/null |
            sort || true
    fi
    echo "-- LaunchWizard and Raspberry Pi OOBE markers"
    for rel in \
        etc/systemd/system/LaunchWizard.service \
        usr/lib/systemd/system/LaunchWizard.service \
        etc/systemd/system/multi-user.target.wants/LaunchWizard.service \
        var/lib/LaunchWizard/run-oobe \
        var/lib/LaunchWizard/run-keyboard-guide \
        var/lib/applaunch/run-oobe \
        etc/xdg/autostart/piwiz.desktop \
        etc/lightdm/lightdm.conf.d/99-cardputerzero-firstboot.conf \
        etc/lightdm/lightdm.conf.d/50-launchwizard-autologin.conf \
        etc/systemd/system/userconfig.service \
        usr/lib/systemd/system/userconfig.service \
        usr/lib/userconf-pi/userconf; do
        if [ -e "$MNT/$rel" ] || [ -L "$MNT/$rel" ]; then
            printf 'present %s\n' "$rel"
        else
            printf 'absent  %s\n' "$rel"
        fi
    done
    echo "-- /tmp"
    if [ -d "$MNT/tmp" ]; then
        stat -c '%u:%g %a %F' "$MNT/tmp" 2>/dev/null || true
        find "$MNT/tmp" -mindepth 1 -maxdepth 1 \
            \( -name 'unoq-launcher*' -o -name 'unoq-applaunch*' -o -name 'unoq-adb-guard' \) \
            -printf 'leftover %f\n' 2>/dev/null | sort || true
    else
        echo "missing /tmp"
    fi
    if [ -n "${HOME_MNT:-}" ]; then
        echo "-- home partition: $(basename "$home_img")"
        ls -lh "$home_img" 2>/dev/null || true
        home_link="$HOME_MNT/.config/systemd/user/default.target.wants/APPLaunch.service"
        if [ -L "$home_link" ]; then
            printf 'present %8s  %s -> %s\n' "$(stat -c '%s' "$home_link" 2>/dev/null || echo '?')" \
                ".config/systemd/user/default.target.wants/APPLaunch.service" "$(readlink "$home_link")"
        else
            echo "missing - .config/systemd/user/default.target.wants/APPLaunch.service"
        fi
    else
        echo "-- home partition not found or not mounted (${HOME_PARTITION:-disk-sdcard.img3})"
    fi

    echo
    echo "## EFI boot"
    if [ -n "${ESP_MNT:-}" ]; then
        echo "-- ESP image: $(basename "$esp_img")"
        ls -lh "$esp_img" 2>/dev/null || true
        echo "-- loader/loader.conf"
        if [ -f "$ESP_MNT/loader/loader.conf" ]; then
            cat "$ESP_MNT/loader/loader.conf" 2>/dev/null || true
        else
            echo "missing /loader/loader.conf"
        fi
        echo "-- loader/entries"
        find "$ESP_MNT/loader/entries" -maxdepth 1 -type f -name '*.conf' \
            -printf '%f\n' 2>/dev/null | sort || true
        echo "-- dtb/qcom/qrb2210-arduino-imola*.dtb*"
        find "$ESP_MNT/dtb/qcom" -maxdepth 1 -type f \
            -name 'qrb2210-arduino-imola*.dtb*' -printf '%f\n' 2>/dev/null | sort || true
        echo "-- merged DTB properties"
        dtb="$ESP_MNT/dtb/qcom/qrb2210-arduino-imola-cardputerzeroq.dtb"
        if [ -f "$dtb" ]; then
            if command -v fdtget >/dev/null 2>&1; then
                while IFS='|' read -r node prop; do
                    [ -n "$node" ] || continue
                    val="$(fdtget "$dtb" "$node" "$prop" 2>/dev/null || echo '(error)')"
                    printf '%s %s = %s\n' "$node" "$prop" "$val"
                done <<'EOF'
/soc@0/geniqup@4ac0000/spi@4a80000|status
/soc@0/geniqup@4ac0000/i2c@4a80000|status
/soc@0/geniqup@4ac0000/i2c@4a84000/encoder@58|status
/soc@0/geniqup@4ac0000/spi@4a80000/spidev@0|compatible
EOF
            else
                echo "fdtget unavailable"
            fi
        else
            echo "missing merged DTB: qrb2210-arduino-imola-cardputerzeroq.dtb"
        fi
        echo "-- boot-mode script"
        if [ -x "$MNT/usr/local/bin/cardputerzeroq-boot-mode" ]; then
            size="$(stat -c '%s' "$MNT/usr/local/bin/cardputerzeroq-boot-mode" 2>/dev/null || echo '?')"
            printf 'present %8s  %s\n' "$size" "usr/local/bin/cardputerzeroq-boot-mode"
        else
            echo "missing or not executable: /usr/local/bin/cardputerzeroq-boot-mode"
        fi
        echo "-- /etc/buildinfo (EFI)"
        grep -E '^(CPQ_EFI_DTB|CPQ_EFI_ENTRY|CPQ_BOOT_TIMEOUT|CPQ_STOCK_ENTRY)=' \
            "$MNT/etc/buildinfo" 2>/dev/null | sort || true
    else
        echo "ESP image not found or not mounted (${ESP_PARTITION:-disk-sdcard.img1})"
    fi

    echo
    echo "## file count"
    find "$MNT" -xdev | wc -l
} >"$report"

echo "size report written to $report"
