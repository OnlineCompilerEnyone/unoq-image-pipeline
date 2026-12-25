#!/usr/bin/env bash
#
# Produce a size report for the unpacked rootfs, EFI System Partition and home
# partition images. Runs on the build host (needs root for the read-only loop
# mounts) and is intended for CI. The APPLaunch section includes the
# CardputerZero app manifest SHA, per-app status and the compat provider.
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
LAUNCHER_APPS_MANIFEST="${LAUNCHER_APPS_MANIFEST:-stages/27-launcher/apps.tsv}"
case "$LAUNCHER_APPS_MANIFEST" in
    /*) APPS_MANIFEST="$LAUNCHER_APPS_MANIFEST" ;;
    *) APPS_MANIFEST="$(pwd)/$LAUNCHER_APPS_MANIFEST" ;;
esac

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
        usr/lib/systemd/user/APPLaunch.service.d/10-cardputerq-device.conf \
        usr/lib/systemd/system/cardputerq-console-gui.service \
        etc/systemd/system/multi-user.target.wants/cardputerq-console-gui.service \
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
    echo "-- Q groups (audio video input gpiod gpio factory-test cpq-network cpq-rfkill)"
    if [ -f "$MNT/etc/group" ]; then
        awk -F: '$1 == "audio" || $1 == "video" || $1 == "input" || $1 == "gpiod" ||
                 $1 == "gpio" || $1 == "factory-test" ||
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
    echo "-- top-level ownership (/ /etc /usr)"
    for rel in / /etc /usr; do
        if [ "$rel" = "/" ]; then
            owner_path="$MNT/"
        else
            owner_path="$MNT$rel"
        fi
        if [ -d "$owner_path" ] && [ ! -L "$owner_path" ]; then
            printf 'top-level: %s owner=%s mode=%s\n' "$rel" \
                "$(stat -c '%u:%g' "$owner_path" 2>/dev/null || echo '?')" \
                "$(stat -c '%a' "$owner_path" 2>/dev/null || echo '?')"
        else
            printf 'top-level: %s missing-or-symlink\n' "$rel"
        fi
    done

    echo "-- LaunchWizard first boot"
    LW_UNIT="$MNT/usr/lib/systemd/system/LaunchWizard.service"
    if [ -f "$LW_UNIT" ] && [ ! -L "$LW_UNIT" ]; then
        printf 'LaunchWizard unit: usr/lib/systemd/system/LaunchWizard.service regular=yes owner=%s mode=%s\n' \
            "$(stat -c '%u:%g' "$LW_UNIT" 2>/dev/null || echo '?')" \
            "$(stat -c '%a' "$LW_UNIT" 2>/dev/null || echo '?')"
        grep -E '^(After|Wants|ExecStart|ExecStartPre|Environment|WantedBy)=' "$LW_UNIT" 2>/dev/null |
            sed 's/^/LaunchWizard unit line: /' || true
    else
        echo "LaunchWizard unit: usr/lib/systemd/system/LaunchWizard.service missing"
    fi
    LW_LINK="$MNT/etc/systemd/system/multi-user.target.wants/LaunchWizard.service"
    if [ -L "$LW_LINK" ]; then
        printf 'LaunchWizard enable: etc/systemd/system/multi-user.target.wants/LaunchWizard.service -> %s\n' \
            "$(readlink "$LW_LINK" 2>/dev/null || echo '?')"
    elif [ -e "$LW_LINK" ]; then
        echo "LaunchWizard enable: etc/systemd/system/multi-user.target.wants/LaunchWizard.service present-not-symlink"
    else
        echo "LaunchWizard enable: absent"
    fi
    LW_MASK="$MNT/etc/systemd/system/LaunchWizard.service"
    if [ -L "$LW_MASK" ]; then
        printf 'LaunchWizard mask: etc/systemd/system/LaunchWizard.service -> %s\n' \
            "$(readlink "$LW_MASK" 2>/dev/null || echo '?')"
    elif [ -e "$LW_MASK" ]; then
        echo "LaunchWizard mask: etc/systemd/system/LaunchWizard.service present-regular-file"
    else
        echo "LaunchWizard mask: absent"
    fi
    LW_DIR="$MNT/var/lib/LaunchWizard"
    if [ -d "$LW_DIR" ] && [ ! -L "$LW_DIR" ]; then
        printf 'LaunchWizard state dir: var/lib/LaunchWizard owner=%s mode=%s\n' \
            "$(stat -c '%u:%g' "$LW_DIR" 2>/dev/null || echo '?')" \
            "$(stat -c '%a' "$LW_DIR" 2>/dev/null || echo '?')"
    else
        echo "LaunchWizard state dir: var/lib/LaunchWizard missing"
    fi
    for rel in \
        var/lib/LaunchWizard/run-oobe \
        var/lib/LaunchWizard/run-keyboard-guide \
        var/lib/LaunchWizard/rootfs-expansion-attempted \
        var/lib/LaunchWizard/account-migration.state; do
        if [ -e "$MNT/$rel" ] || [ -L "$MNT/$rel" ]; then
            printf 'LaunchWizard marker: %s present owner=%s mode=%s\n' "$rel" \
                "$(stat -c '%u:%g' "$MNT/$rel" 2>/dev/null || echo '?')" \
                "$(stat -c '%a' "$MNT/$rel" 2>/dev/null || echo '?')"
        else
            printf 'LaunchWizard marker: %s absent\n' "$rel"
        fi
    done
    echo "-- Q graphical console / APPLaunch devices"
    CG_UNIT="$MNT/usr/lib/systemd/system/cardputerq-console-gui.service"
    if [ -f "$CG_UNIT" ] && [ ! -L "$CG_UNIT" ]; then
        printf 'console-gui unit: usr/lib/systemd/system/cardputerq-console-gui.service regular=yes owner=%s mode=%s\n' \
            "$(stat -c '%u:%g' "$CG_UNIT" 2>/dev/null || echo '?')" \
            "$(stat -c '%a' "$CG_UNIT" 2>/dev/null || echo '?')"
        grep -E '^(After|Before|Type|RemainAfterExit|ExecStart|WantedBy)=' "$CG_UNIT" 2>/dev/null |
            sed 's/^/console-gui unit line: /' || true
    else
        echo "console-gui unit: usr/lib/systemd/system/cardputerq-console-gui.service missing"
    fi
    CG_LINK="$MNT/etc/systemd/system/multi-user.target.wants/cardputerq-console-gui.service"
    if [ -L "$CG_LINK" ]; then
        printf 'console-gui enable: etc/systemd/system/multi-user.target.wants/cardputerq-console-gui.service -> %s\n' \
            "$(readlink "$CG_LINK" 2>/dev/null || echo '?')"
    else
        echo "console-gui enable: absent"
    fi
    for cfg in \
        usr/lib/systemd/user/APPLaunch.service.d/10-cardputerq-device.conf \
        etc/systemd/system/user@1000.service.d/10-cardputerzeroq.conf; do
        if [ -f "$MNT/$cfg" ] && [ ! -L "$MNT/$cfg" ]; then
            printf 'device config: %s owner=%s mode=%s\n' "$cfg" \
                "$(stat -c '%u:%g' "$MNT/$cfg" 2>/dev/null || echo '?')" \
                "$(stat -c '%a' "$MNT/$cfg" 2>/dev/null || echo '?')"
            grep -E '^(After|Wants|Environment)=' "$MNT/$cfg" 2>/dev/null |
                sed "s|^|device config line: $cfg: |" || true
        else
            printf 'device config: %s missing\n' "$cfg"
        fi
    done
    if [ -f "$MNT/etc/buildinfo" ]; then
        grep -E '^LAUNCHER_(FIRSTBOOT|KEYBOARD_GUIDE_VERSION)=' \
            "$MNT/etc/buildinfo" 2>/dev/null | sort || true
    else
        echo "missing /etc/buildinfo (first-boot keys)"
    fi

    echo "-- Keyboard-Guide"
    KG_VERSION=""
    KG_STATUS=""
    if [ -f "$MNT/var/lib/dpkg/status" ]; then
        KG_STANZA="$(awk 'BEGIN { RS = "" } index($0, "Package: m5cardputerzero-keyboard-guide\n") == 1 { print; exit }' "$MNT/var/lib/dpkg/status" 2>/dev/null || true)"
        if [ -n "$KG_STANZA" ]; then
            KG_VERSION="$(printf '%s\n' "$KG_STANZA" | awk '$1 == "Version:" { print $2; exit }')"
            KG_STATUS="$(printf '%s\n' "$KG_STANZA" | awk '/^Status: / { sub(/^Status: /, ""); print; exit }')"
        fi
    fi
    printf 'Keyboard-Guide version: %s\n' "${KG_VERSION:-missing}"
    printf 'Keyboard-Guide status: %s\n' "${KG_STATUS:-missing}"
    for rel in \
        usr/share/APPLaunch/bin/M5CardputerZero-Keyboard-Guide \
        usr/share/APPLaunch/applications/keyboard-guide.desktop \
        usr/share/Keyboard-Guide/audio; do
        if [ -e "$MNT/$rel" ] && [ ! -L "$MNT/$rel" ]; then
            printf 'Keyboard-Guide file: %s present owner=%s mode=%s\n' "$rel" \
                "$(stat -c '%u:%g' "$MNT/$rel" 2>/dev/null || echo '?')" \
                "$(stat -c '%a' "$MNT/$rel" 2>/dev/null || echo '?')"
        elif [ -L "$MNT/$rel" ]; then
            printf 'Keyboard-Guide file: %s symlink\n' "$rel"
        else
            printf 'Keyboard-Guide file: %s missing\n' "$rel"
        fi
    done
    KBD_GUIDE_DESKTOP="$MNT/usr/share/APPLaunch/applications/keyboard-guide.desktop"
    printf 'Keyboard-Guide desktop Exec: %s\n' \
        "$(grep -m1 '^Exec=' "$KBD_GUIDE_DESKTOP" 2>/dev/null || echo '?')"

    echo "-- CardputerZero apps"
    APPS_STATUS_FILE="$MNT/var/lib/dpkg/status"
    if [ -f "$APPS_MANIFEST" ]; then
        printf 'apps manifest: %s sha256=%s\n' "$LAUNCHER_APPS_MANIFEST" \
            "$(sha256sum "$APPS_MANIFEST" | awk '{print $1}')"
        while IFS=$'\t' read -r app_pkg app_ver app_url app_sha app_bin app_desktop app_extra ||
            [ -n "${app_pkg:-}" ]; do
            case "$app_pkg" in
                '' | \#*) continue ;;
            esac
            app_stanza=""
            if [ -f "$APPS_STATUS_FILE" ]; then
                app_stanza="$(awk -v p="$app_pkg" '
                    BEGIN { RS = "" }
                    index($0, "Package: " p "\n") == 1 { print; exit }
                ' "$APPS_STATUS_FILE" 2>/dev/null || true)"
            fi
            app_inst_ver="$(printf '%s\n' "$app_stanza" | awk '$1 == "Version:" { print $2; exit }')"
            app_inst_status="$(printf '%s\n' "$app_stanza" | awk '/^Status: / { sub(/^Status: /, ""); print; exit }')"
            app_bin_state=missing
            if [ -x "$MNT/$app_bin" ]; then app_bin_state=present; fi
            app_desktop_state=missing
            if [ -f "$MNT/$app_desktop" ] && [ ! -L "$MNT/$app_desktop" ]; then
                app_desktop_state=present
            fi
            printf 'app: %s version=%s status=%s binary=%s desktop=%s\n' \
                "$app_pkg" "${app_inst_ver:-missing}" "${app_inst_status:-missing}" \
                "$app_bin_state" "$app_desktop_state"
        done <"$APPS_MANIFEST"
    else
        echo "apps manifest: missing ($APPS_MANIFEST)"
    fi
    if [ -f "$APPS_STATUS_FILE" ]; then
        compat_stanza="$(awk 'BEGIN { RS = "" } index($0, "Package: cardputerq-raspi-utils-compat\n") == 1 { print; exit }' "$APPS_STATUS_FILE" 2>/dev/null || true)"
        compat_ver="$(printf '%s\n' "$compat_stanza" | awk '$1 == "Version:" { print $2; exit }')"
        compat_status="$(printf '%s\n' "$compat_stanza" | awk '/^Status: / { sub(/^Status: /, ""); print; exit }')"
        compat_provides="$(printf '%s\n' "$compat_stanza" | awk '/^Provides: / { sub(/^Provides: /, ""); print; exit }')"
        printf 'app compat provider: cardputerq-raspi-utils-compat version=%s status=%s provides=%s\n' \
            "${compat_ver:-missing}" "${compat_status:-missing}" "${compat_provides:-missing}"
    fi

    echo "-- Q factory account"
    if [ -f "$MNT/etc/passwd" ]; then
        ACCT_LINE="$(awk -F: '$1 == "arduino" { print "uid=" $3 " gid=" $4 " home=" $6 " shell=" $7; exit }' "$MNT/etc/passwd" 2>/dev/null || true)"
        if [ -n "$ACCT_LINE" ]; then
            printf 'arduino passwd: %s\n' "$ACCT_LINE"
        else
            echo "arduino passwd: missing"
        fi
    else
        echo "arduino passwd: /etc/passwd missing"
    fi
    if [ -f "$MNT/etc/shadow" ] && [ ! -L "$MNT/etc/shadow" ]; then
        SHADOW_LINE="$(awk -F: '$1 == "arduino" { print; exit }' "$MNT/etc/shadow" 2>/dev/null || true)"
        if [ -n "$SHADOW_LINE" ]; then
            SH_HASH="" SH_LAST="" SH_MIN="" SH_MAX="" SH_WARN="" SH_INACT="" SH_EXPIRE=""
            IFS=: read -r _ SH_HASH SH_LAST SH_MIN SH_MAX SH_WARN SH_INACT SH_EXPIRE <<<"$SHADOW_LINE" || true
            case "$SH_HASH" in
                '$'*) SH_HASH_FLAG=yes ;;
                *) SH_HASH_FLAG=no ;;
            esac
            case "$SH_INACT" in '' | -1) SH_INACT=never ;; esac
            case "$SH_EXPIRE" in '' | -1) SH_EXPIRE=never ;; esac
            printf 'arduino shadow: hash=%s last_change=%s min=%s max=%s warn=%s inactive=%s expire=%s\n' \
                "$SH_HASH_FLAG" "${SH_LAST:-?}" "${SH_MIN:-?}" "${SH_MAX:-?}" "${SH_WARN:-?}" \
                "$SH_INACT" "$SH_EXPIRE"
        else
            echo "arduino shadow: missing"
        fi
    else
        echo "arduino shadow: /etc/shadow missing"
    fi
    if command -v passwd >/dev/null 2>&1; then
        printf 'passwd -S arduino: %s\n' \
            "$(LC_ALL=C passwd -R "$MNT" -S arduino 2>&1 | tr '\n' ' ' || true)"
    else
        echo "passwd -S arduino: unavailable"
    fi
    if command -v chage >/dev/null 2>&1; then
        echo "chage -l arduino:"
        LC_ALL=C chage -R "$MNT" -l arduino 2>&1 | sed 's/^/  /' || true
    else
        echo "chage -l arduino: unavailable"
    fi

    echo "-- Raspberry Pi OOBE markers"
    for rel in \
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
        grep -E '^(CPQ_EFI_DTB|CPQ_EFI_ENTRY|CPQ_EFI_VIDEO|CPQ_BOOT_TIMEOUT|CPQ_STOCK_ENTRY)=' \
            "$MNT/etc/buildinfo" 2>/dev/null | sort || true
    else
        echo "ESP image not found or not mounted (${ESP_PARTITION:-disk-sdcard.img1})"
    fi

    echo
    echo "## file count"
    find "$MNT" -xdev | wc -l
} >"$report"

echo "size report written to $report"
