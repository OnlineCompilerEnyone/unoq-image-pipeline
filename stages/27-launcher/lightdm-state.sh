#!/usr/bin/env bash
#
# Offline LightDM state machine for UNO Q (stage 27-launcher).
#
# The root filesystem is inspected (and for `apply`, modified) below --root.
# ROOT is `/` inside the image chroot, a mounted rootfs, or a fixture
# directory; absolute symlink targets are always interpreted inside ROOT and
# are never dereferenced against the host.
#
# Modes:
#   apply --root ROOT --kiosk yes|no --mask yes|no [--systemctl CMD]
#       kiosk=no leaves everything untouched and prints state=unchanged.
#       kiosk=yes:
#         * absent LightDM (package and unit absent): state=absent.
#         * already masked: keep the persistent mask, clear any managed
#           enable links, never unmask (state=masked, premasked=yes).
#         * installed and unmasked: run `systemctl --root=ROOT disable
#           lightdm.service`, always clear managed enable links explicitly
#           (systemd 255 returns 0 for disable on a masked unit and leaves
#           them), then create the persistent mask only with --mask yes.
#       Prints shell assignments LIGHTDM_STATE=... and LIGHTDM_PREMASKED=...
#       on stdout; progress goes to stderr. Unknown, corrupt or conflicting
#       states fail before any modification.
#       Debian's lightdm package ships /etc/init.d/lightdm and update-rc.d
#       links; that exact package-managed SysV layout is recognised and
#       verified (the native unit prevents systemd-sysv-generator from
#       overriding it), while custom/unknown SysV paths block. LightDM
#       autologin configs are recorded as neutralized because LightDM is
#       disabled/masked/absent; TTY/serial autologin is still a hard conflict.
#   verify --root ROOT --kiosk yes|no --mask yes|no --state STATE \
#          --premasked yes|no
#       Read-only check of the final state against config and /etc/buildinfo.
#       Prints TSV lines `ok<TAB>message`, `fail<TAB>message` and
#       `warn<TAB>message` on stdout; exits 1 when any check fails (including
#       kiosk=no state/premasked mismatches).
#
set -euo pipefail

# Locate rootpath.sh next to this script (staged chroot copy) or in the repo
# checkout's lib/ directory.
HELPER_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [ -f "$HELPER_DIR/rootpath.sh" ]; then
    # shellcheck source=../../lib/rootpath.sh
    source "$HELPER_DIR/rootpath.sh"
else
    # shellcheck source=../../lib/rootpath.sh
    source "$HELPER_DIR/../../lib/rootpath.sh"
fi

ROOT=""
KIOSK=""
MASK=""
SYSTEMCTL="${SYSTEMCTL:-systemctl}"
MODE=""

# Scanned state (filled by scan_state).
PKG_STATUS=""
PKG_INSTALLED="no"
UNIT_GUEST=""
MASK_STATE="none"
MANAGED_LINKS=()
SCAN_ERRORS=()
EXTERNAL_DEPS=()
LIGHTDM_AUTOLOGIN_FILES=()
TTY_AUTOLOGIN_CONFLICTS=()
SYSV_MANAGED="no"
SYSV_RC_LINKS=()

say() { printf '[lightdm] %s\n' "$*" >&2; }
die() {
    printf '[lightdm] ERROR: %s\n' "$*" >&2
    exit 1
}

usage() {
    cat >&2 <<'EOF'
usage:
  lightdm-state.sh apply --root ROOT --kiosk yes|no --mask yes|no [--systemctl CMD]
  lightdm-state.sh verify --root ROOT --kiosk yes|no --mask yes|no --state STATE --premasked yes|no
EOF
    exit 2
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        apply | verify)
            [ -z "$MODE" ] || usage
            MODE="$1"
            shift
            ;;
        --root)
            ROOT="${2:?--root needs a directory}"
            shift 2
            ;;
        --kiosk)
            KIOSK="${2:?--kiosk needs yes or no}"
            shift 2
            ;;
        --mask)
            MASK="${2:?--mask needs yes or no}"
            shift 2
            ;;
        --systemctl)
            SYSTEMCTL="${2:?--systemctl needs a command}"
            shift 2
            ;;
        --state)
            EXPECTED_STATE="${2:?--state needs a value}"
            shift 2
            ;;
        --premasked)
            EXPECTED_PREMASKED="${2:?--premasked needs yes or no}"
            shift 2
            ;;
        -h | --help)
            usage
            ;;
        *)
            printf '[lightdm] ERROR: unknown argument: %s\n' "$1" >&2
            usage
            ;;
    esac
done

[ -n "$MODE" ] || usage
[ -n "$ROOT" ] || usage
[ -d "$ROOT" ] || die "root directory not found: $ROOT"
ROOT="$(cd "$ROOT" && pwd -P)"
if [ "$ROOT" = "/" ]; then
    ROOT_PREFIX=""
else
    ROOT_PREFIX="$ROOT"
fi

case "$KIOSK" in yes | no) ;; *) die "--kiosk must be yes or no, got: $KIOSK" ;; esac
case "$MASK" in yes | no) ;; *) die "--mask must be yes or no, got: $MASK" ;; esac
EXPECTED_STATE="${EXPECTED_STATE:-}"
EXPECTED_PREMASKED="${EXPECTED_PREMASKED:-}"

# Host path for a guest-absolute path ("/etc/..." -> "$ROOT/etc/...").
rpath() {
    printf '%s%s\n' "$ROOT_PREFIX" "$1"
}

# guest_of HOST_PATH: strip ROOT and return a canonical guest-absolute path
# with a single leading slash (ROOT=/ produces //... paths when concatenated).
guest_of() {
    local p="$1"
    if [ "$ROOT" = "/" ]; then
        root_lexical_target / "$p"
    else
        printf '%s\n' "${p#"$ROOT"}"
    fi
}

# --------------------------------- helpers ---------------------------------

root_lib_usable() {
    [ -d "$ROOT/lib" ] || return 1
    if [ -L "$ROOT/lib" ]; then
        case "$(readlink "$ROOT/lib")" in
            /*) return 1 ;;
        esac
        # Relative symlinks must stay inside ROOT and resolve to the standard
        # usrmerge target; otherwise skip /lib and rely on /usr/lib.
        local resolved
        resolved="$(root_resolve_path "$ROOT" /lib 2>/dev/null)" || return 1
        case "$resolved" in
            /usr/lib | /lib) ;;
            *) return 1 ;;
        esac
    fi
    return 0
}

# dpkg_status_of PACKAGE: print the Status field of PACKAGE from the image DB.
dpkg_status_of() {
    local pkg="$1" status_file="$ROOT/var/lib/dpkg/status"
    [ -f "$status_file" ] || return 1
    awk -v p="$pkg" '
        BEGIN { RS = ""; found = 0 }
        {
            name = ""
            status = ""
            n = split($0, lines, "\n")
            for (i = 1; i <= n; i++) {
                if (lines[i] ~ /^Package: /) {
                    name = lines[i]
                    sub(/^Package: /, "", name)
                }
                if (lines[i] ~ /^Status: /) {
                    status = lines[i]
                    sub(/^Status: /, "", status)
                }
            }
            if (name == p && !found) {
                result = status
                found = 1
            }
        }
        END {
            if (found) {
                print result
                exit 0
            }
            exit 1
        }
    ' "$status_file"
}

# Standard systemd unit search directories inside ROOT. /lib is only added
# when it is a real directory (not a usrmerge symlink to /usr/lib already in
# the list), so scans do not report the same file twice.
system_unit_dirs() {
    printf '%s\n' \
        "$ROOT/etc/systemd/system" \
        "$ROOT/usr/lib/systemd/system" \
        "$ROOT/usr/local/lib/systemd/system"
    if [ -d "$ROOT/lib/systemd/system" ] && [ ! -L "$ROOT/lib" ]; then
        printf '%s\n' "$ROOT/lib/systemd/system"
    fi
}

# debian_lightdm_init_ok FILE: recognise the package-managed Debian lightdm
# SysV init script. A custom/unknown script must not be treated as managed.
debian_lightdm_init_ok() {
    local file="$1"
    [ -f "$file" ] && [ ! -L "$file" ] && [ -x "$file" ] || return 1
    grep -Eq '^# Provides:[[:space:]]+lightdm[[:space:]]*$' "$file" || return 1
    grep -Eq '^DAEMON=/usr/sbin/lightdm[[:space:]]*$' "$file" || return 1
    grep -Eq '^DEFAULT_DISPLAY_MANAGER_FILE=/etc/X11/default-display-manager[[:space:]]*$' "$file" || return 1
    grep -Eq 'start-stop-daemon' "$file" || return 1
    return 0
}

unit_aliases() {
    local file="$1"
    awk '
        /^\[/ { section = $0; next }
        section == "[Install]" && /^Alias=/ {
            line = substr($0, 7)
            n = split(line, a, /[[:space:]]+/)
            for (i = 1; i <= n; i++) {
                if (a[i] != "") print a[i]
            }
        }
    ' "$file"
}

# unit_depends_on_lightdm FILE: return 0 when an uncommented Wants=,
# Requires=, BindsTo=, Requisite= or Upholds= line lists lightdm.service.
# Ordering-only directives (Before=/After=) are deliberately ignored.
unit_depends_on_lightdm() {
    local file="$1"
    awk '
        /^[[:space:]]*#/ { next }
        /^[[:space:]]*(Wants|Requires|BindsTo|Requisite|Upholds)=/ {
            line = $0
            sub(/^[^=]*=/, "", line)
            n = split(line, a, /[[:space:]]+/)
            for (i = 1; i <= n; i++) {
                if (a[i] == "lightdm.service") found = 1
            }
        }
        END { exit found ? 0 : 1 }
    ' "$file" 2>/dev/null
}

# validate_lightdm_unit FILE: return 0 for a structurally valid Debian
# lightdm.service (the version we build against).
validate_lightdm_unit() {
    local file="$1"
    local aliases
    [ -s "$file" ] || return 1
    grep -Eq '^\[Unit\]' "$file" || return 1
    grep -Eq '^[[:space:]]*ExecStart=.*lightdm' "$file" || return 1
    grep -Eq '^\[Install\]' "$file" || return 1
    aliases="$(unit_aliases "$file")" || return 1
    case $'\n'"$aliases"$'\n' in
        *$'\ndisplay-manager.service\n'*) ;;
        *) return 1 ;;
    esac
    return 0
}

is_lightdm_guest_path() {
    case "$1" in
        /usr/lib/systemd/system/lightdm.service | \
        /lib/systemd/system/lightdm.service | \
        /usr/local/lib/systemd/system/lightdm.service | \
        /etc/systemd/system/lightdm.service)
            return 0
            ;;
        *) return 1 ;;
    esac
}

# link_references_lightdm LINK_GUEST
# Follow a symlink chain inside ROOT (bounded) and return 0 when any step is a
# LightDM unit path. Returns 1 for chains that never reach LightDM; returns 2
# for malformed/looping chains.
link_references_lightdm() {
    local link="$1" cur target hops=0
    [ -L "$(rpath "$link")" ] || return 1
    target="$(readlink "$(rpath "$link")")" || return 2
    cur="$(root_lexical_target "$link" "$target")" || return 2
    while :; do
        if is_lightdm_guest_path "$cur"; then
            return 0
        fi
        [ "$hops" -lt 8 ] || return 2
        hops=$((hops + 1))
        if [ -L "$(rpath "$cur")" ]; then
            target="$(readlink "$(rpath "$cur")")" || return 2
            cur="$(root_lexical_target "$cur" "$target")" || return 2
        else
            return 1
        fi
    done
}

# --------------------------------- scanning --------------------------------

# scan_state: fill the globals above without modifying anything. LightDM
# enable links that belong to the recognised aliases/unit names are collected
# in MANAGED_LINKS; everything that cannot be repaired safely is recorded in
# SCAN_ERRORS.
scan_state() {
    local etc_systemd="$ROOT/etc/systemd/system"
    local status_file="$ROOT/var/lib/dpkg/status"
    local cand unit_host="" dir dm guest name target parent target_guest
    local -a unit_dirs=()

    PKG_STATUS=""
    PKG_INSTALLED="no"
    UNIT_GUEST=""
    MASK_STATE="none"
    MANAGED_LINKS=()
    SCAN_ERRORS=()
    EXTERNAL_DEPS=()
    LIGHTDM_AUTOLOGIN_FILES=()
    TTY_AUTOLOGIN_CONFLICTS=()
    SYSV_MANAGED="no"
    SYSV_RC_LINKS=()

    # Root layout sanity (never traverse an absolute symlink out of ROOT) ----
    local root_dir
    local layout_error=0
    for root_dir in "$ROOT/etc" "$ROOT/etc/systemd" "$ROOT/etc/systemd/system" \
        "$ROOT/etc/lightdm" "$ROOT/usr/share/lightdm" "$ROOT/etc/X11" \
        "$ROOT/etc/init.d" "$ROOT/etc/rc0.d" "$ROOT/etc/rc1.d" \
        "$ROOT/etc/rc2.d" "$ROOT/etc/rc3.d" "$ROOT/etc/rc4.d" \
        "$ROOT/etc/rc5.d" "$ROOT/etc/rc6.d" "$ROOT/etc/rcS.d"; do
        if [ -L "$root_dir" ]; then
            SCAN_ERRORS+=("unexpected symlink in root layout: $(guest_of "$root_dir")")
            layout_error=1
        fi
    done
    if [ -L "$ROOT/usr/lib/systemd/system" ]; then
        SCAN_ERRORS+=("unexpected symlink in root layout: /usr/lib/systemd/system")
        layout_error=1
    fi
    if [ "$layout_error" -eq 1 ]; then
        return 0
    fi

    # Package database ------------------------------------------------------
    if [ ! -f "$status_file" ]; then
        SCAN_ERRORS+=("missing /var/lib/dpkg/status; cannot determine whether lightdm is installed")
    else
        PKG_STATUS="$(dpkg_status_of lightdm 2>/dev/null || true)"
        case "$PKG_STATUS" in
            "install ok installed" | "hold ok installed") PKG_INSTALLED="yes" ;;
        esac
    fi

    # Vendor unit -----------------------------------------------------------
    unit_dirs+=("$ROOT/usr/lib/systemd/system")
    if root_lib_usable; then
        unit_dirs+=("$ROOT/lib/systemd/system")
    fi
    unit_dirs+=("$ROOT/usr/local/lib/systemd/system")
    for dir in "${unit_dirs[@]}"; do
        cand="$dir/lightdm.service"
        if [ -L "$cand" ]; then
            unit_host="$cand"
            break
        fi
        if [ -e "$cand" ] || [ -d "$cand" ]; then
            unit_host="$cand"
            break
        fi
    done
    if [ -n "$unit_host" ]; then
        if [ -L "$unit_host" ] || [ ! -f "$unit_host" ]; then
            SCAN_ERRORS+=("LightDM vendor unit is not a regular file: $(guest_of "$unit_host")")
        elif [ ! -r "$unit_host" ]; then
            SCAN_ERRORS+=("LightDM vendor unit is not readable: $(guest_of "$unit_host")")
        elif ! validate_lightdm_unit "$unit_host"; then
            SCAN_ERRORS+=("LightDM unit is malformed: $(guest_of "$unit_host") (expected [Unit], ExecStart=...lightdm, [Install] Alias=display-manager.service)")
        else
            UNIT_GUEST="$(guest_of "$unit_host")"
        fi
    fi
    if [ "$PKG_INSTALLED" = yes ] && [ -z "$UNIT_GUEST" ]; then
        if [ -n "$unit_host" ]; then
            SCAN_ERRORS+=("lightdm package is installed but its unit is unusable: $(guest_of "$unit_host")")
        else
            SCAN_ERRORS+=("lightdm package is installed but /usr/lib/systemd/system/lightdm.service is missing")
        fi
    fi
    if [ "$PKG_INSTALLED" = no ] && [ -n "$unit_host" ]; then
        SCAN_ERRORS+=("lightdm.service unit is present but the lightdm package is not installed (status: ${PKG_STATUS:-missing})")
    fi

    # Top-level persistent mask --------------------------------------------
    cand="$etc_systemd/lightdm.service"
    if [ -L "$cand" ]; then
        target="$(readlink "$cand")"
        if [ "$target" = "/dev/null" ]; then
            MASK_STATE="valid"
        else
            MASK_STATE="invalid"
            SCAN_ERRORS+=("top-level /etc/systemd/system/lightdm.service points to '$target'; only '/dev/null' is a valid persistent mask")
        fi
    elif [ -e "$cand" ] || [ -d "$cand" ]; then
        MASK_STATE="invalid"
        SCAN_ERRORS+=("top-level /etc/systemd/system/lightdm.service exists but is not a persistent mask symlink to /dev/null")
    fi
    if [ "$MASK_STATE" = valid ]; then
        if [ "$PKG_INSTALLED" = no ] || [ -z "$UNIT_GUEST" ]; then
            SCAN_ERRORS+=("persistent LightDM mask present but lightdm is not installed/usable")
        fi
    fi

    # display-manager.service alias ----------------------------------------
    cand="$etc_systemd/display-manager.service"
    if [ -L "$cand" ]; then
        if link_references_lightdm /etc/systemd/system/display-manager.service; then
            MANAGED_LINKS+=(/etc/systemd/system/display-manager.service)
        else
            SCAN_ERRORS+=("display-manager.service points to a non-LightDM or unknown target: $(readlink "$cand")")
        fi
    elif [ -e "$cand" ] || [ -d "$cand" ]; then
        SCAN_ERRORS+=("display-manager.service exists under /etc/systemd/system but is not a symlink")
    fi

    # Other display managers ------------------------------------------------
    for dm in gdm.service gdm3.service sddm.service lxdm.service xdm.service \
        slim.service nodm.service wdm.service greetd.service entrance.service ly.service; do
        if [ -L "$etc_systemd/$dm" ] || [ -e "$etc_systemd/$dm" ] || [ -d "$etc_systemd/$dm" ]; then
            SCAN_ERRORS+=("non-LightDM display manager unit present in /etc/systemd/system: $dm")
        fi
    done
    if [ -d "$etc_systemd" ]; then
        while IFS= read -r cand; do
            [ -n "$cand" ] || continue
            guest="$(guest_of "$cand")"
            name="${guest##*/}"
            case "$name" in
                lightdm.service | display-manager.service) continue ;;
            esac
            case "$name" in
                gdm.service | gdm3.service | sddm.service | lxdm.service | xdm.service | \
                slim.service | nodm.service | wdm.service | greetd.service | entrance.service | ly.service)
                    SCAN_ERRORS+=("non-LightDM display manager enable link present: $guest")
                    ;;
            esac
        done < <(find "$etc_systemd" -mindepth 2 -maxdepth 2 -type l \
            \( -name 'gdm.service' -o -name 'gdm3.service' -o -name 'sddm.service' \
            -o -name 'lxdm.service' -o -name 'xdm.service' -o -name 'slim.service' \
            -o -name 'nodm.service' -o -name 'wdm.service' -o -name 'greetd.service' \
            -o -name 'entrance.service' -o -name 'ly.service' \) -print 2>/dev/null | sort)
    fi
    cand="$ROOT/etc/X11/default-display-manager"
    if [ -L "$cand" ]; then
        SCAN_ERRORS+=("/etc/X11/default-display-manager is a symlink; audit it before enabling kiosk mode")
    elif [ -f "$cand" ]; then
        target="$(awk '!/^[[:space:]]*#/ && NF { print $1; exit }' "$cand" 2>/dev/null || true)"
        case "$target" in
            "" | *lightdm*) ;;
            *) SCAN_ERRORS+=("/etc/X11/default-display-manager names a non-LightDM display manager: $target") ;;
        esac
    fi

    # SysV startup paths ---------------------------------------------------
    # Debian's lightdm package ships /etc/init.d/lightdm and update-rc.d
    # links (K01 in rc0/1/6, S30 in rc2-5). With the native unit present,
    # systemd-sysv-generator logs "Native unit ... already exists, skipping"
    # and never generates an overriding unit. Treat only that exact package
    # layout as managed; custom/unknown SysV paths still block.
    local sysv_init="$ROOT/etc/init.d/lightdm" rcfile rcguest rcbase rcparent rctarget
    if [ -L "$sysv_init" ]; then
        SCAN_ERRORS+=("SysV LightDM init path is a symlink; audit before kiosk mode: /etc/init.d/lightdm")
    elif [ -e "$sysv_init" ]; then
        if ! debian_lightdm_init_ok "$sysv_init"; then
            SCAN_ERRORS+=("unknown/custom SysV LightDM init script: /etc/init.d/lightdm")
        elif [ "$PKG_INSTALLED" != yes ] || [ -z "$UNIT_GUEST" ]; then
            SCAN_ERRORS+=("SysV LightDM init script present without the installed native lightdm.service: /etc/init.d/lightdm")
        else
            SYSV_MANAGED="yes"
        fi
    fi
    shopt -s nullglob
    for rcfile in "$ROOT"/etc/rc[0-6S].d/*lightdm*; do
        rcguest="$(guest_of "$rcfile")"
        rcbase="${rcguest##*/}"
        rcparent="${rcguest%/*}"
        rcparent="${rcparent##*/}"
        if [ "$SYSV_MANAGED" != yes ]; then
            SCAN_ERRORS+=("SysV LightDM rc entry without a managed /etc/init.d/lightdm: $rcguest")
            continue
        fi
        # update-rc.d's package-managed names are [SK]<two digits>lightdm in
        # rc0..rc6 (Debian defaults: K01 in rc0/1/6, S30 in rc2..5). Accept
        # either S/K prefix in those runlevels so a package/admin disable via
        # update-rc.d is not mistaken for a custom path; rcS and other names
        # remain unmanaged.
        case "$rcparent" in
            rc0.d | rc1.d | rc2.d | rc3.d | rc4.d | rc5.d | rc6.d) ;;
            *)
                SCAN_ERRORS+=("unexpected SysV LightDM rc directory (only rc0-rc6 package links are managed): $rcguest")
                continue
                ;;
        esac
        case "$rcbase" in
            [SK][0-9][0-9]lightdm) ;;
            *)
                SCAN_ERRORS+=("unexpected SysV LightDM rc name (expected [SK]xxlightdm): $rcguest")
                continue
                ;;
        esac
        if [ ! -L "$rcfile" ]; then
            SCAN_ERRORS+=("SysV LightDM rc entry is not a symlink: $rcguest")
            continue
        fi
        rctarget="$(root_lexical_target "$rcguest" "$(readlink "$rcfile")" 2>/dev/null || true)"
        if [ "$rctarget" != "/etc/init.d/lightdm" ]; then
            SCAN_ERRORS+=("SysV LightDM rc link does not point to /etc/init.d/lightdm: $rcguest -> $(readlink "$rcfile" 2>/dev/null || printf '?')")
            continue
        fi
        SYSV_RC_LINKS+=("$rcguest")
    done
    shopt -u nullglob

    # Runtime masks/links are non-persistent and therefore invalid --------
    if [ -L "$ROOT/run/systemd/system" ]; then
        SCAN_ERRORS+=("/run/systemd/system is a symlink; unexpected runtime systemd state")
    elif [ -d "$ROOT/run/systemd/system" ]; then
        while IFS= read -r cand; do
            [ -n "$cand" ] || continue
            SCAN_ERRORS+=("runtime LightDM/display-manager entry present: $(guest_of "$cand") (temporary mask or link)")
        done < <(find "$ROOT/run/systemd/system" -mindepth 1 -maxdepth 2 \
            \( -name 'lightdm.service' -o -name 'display-manager.service' \) -print 2>/dev/null | sort)
    fi

    # Managed enable links and unrecognised LightDM links ------------------
    if [ -d "$etc_systemd" ]; then
        while IFS= read -r cand; do
            [ -n "$cand" ] || continue
            guest="$(guest_of "$cand")"
            name="${guest##*/}"
            parent="${guest%/*}"
            parent="${parent##*/}"
            if [ ! -L "$cand" ]; then
                SCAN_ERRORS+=("non-symlink entry named $name under /etc/systemd/system: $guest")
                continue
            fi
            case "$parent" in
                *.wants | *.requires) ;;
                *)
                    SCAN_ERRORS+=("unexpected $name outside a .wants/.requires directory: $guest")
                    continue
                    ;;
            esac
            case "$name" in
                lightdm.service)
                    if link_references_lightdm "$guest"; then
                        MANAGED_LINKS+=("$guest")
                    else
                        SCAN_ERRORS+=("$guest points to a non-LightDM target: $(readlink "$cand")")
                    fi
                    ;;
                display-manager.service)
                    if link_references_lightdm "$guest"; then
                        MANAGED_LINKS+=("$guest")
                    else
                        target_guest="$(root_lexical_target "$guest" "$(readlink "$cand")")"
                        if [ "$target_guest" = "/etc/systemd/system/display-manager.service" ]; then
                            MANAGED_LINKS+=("$guest")
                        else
                            SCAN_ERRORS+=("$guest points to an unknown display-manager target: $(readlink "$cand")")
                        fi
                    fi
                    ;;
            esac
        done < <(find "$etc_systemd" -mindepth 2 -maxdepth 2 \
            \( -name 'lightdm.service' -o -name 'display-manager.service' \) -print 2>/dev/null | sort)

        # Any other symlink that (directly or through a chain) points at
        # LightDM is an unrecognised alias/dependency and is not deleted.
        while IFS= read -r cand; do
            [ -n "$cand" ] || continue
            guest="$(guest_of "$cand")"
            name="${guest##*/}"
            case "$name" in
                lightdm.service | display-manager.service) continue ;;
            esac
            case "$guest" in
                /etc/systemd/system/lightdm.service | /etc/systemd/system/display-manager.service) continue ;;
            esac
            if link_references_lightdm "$guest"; then
                SCAN_ERRORS+=("unrecognised symlink points to LightDM: $guest -> $(readlink "$cand")")
            fi
        done < <(find "$etc_systemd" -mindepth 1 -maxdepth 2 -type l -print 2>/dev/null | sort)
    fi

    # External dependencies and autologin configurations -------------------
    local -a unit_dirs_check=()
    mapfile -t unit_dirs_check < <(system_unit_dirs)
    for dir in "${unit_dirs_check[@]}"; do
        [ -d "$dir" ] || continue
        while IFS= read -r cand; do
            [ -n "$cand" ] || continue
            case "$cand" in */lightdm.service) continue ;; esac
            if unit_depends_on_lightdm "$cand"; then
                EXTERNAL_DEPS+=("$(guest_of "$cand")")
            fi
        done < <(find "$dir" -maxdepth 1 -type f \( -name '*.service' -o -name '*.target' \) -print 2>/dev/null | sort)
        while IFS= read -r cand; do
            [ -n "$cand" ] || continue
            if unit_depends_on_lightdm "$cand"; then
                EXTERNAL_DEPS+=("$(guest_of "$cand")")
            fi
        done < <(find "$dir" -maxdepth 2 -type f -name '*.conf' -path '*.d/*' -print 2>/dev/null | sort)
    done

    local f
    for f in "$ROOT/etc/lightdm/lightdm.conf" "$ROOT"/etc/lightdm/lightdm.conf.d/*.conf \
        "$ROOT"/usr/share/lightdm/lightdm.conf.d/*.conf; do
        if [ -L "$f" ]; then
            SCAN_ERRORS+=("LightDM config is a symlink (audit before kiosk mode): $(guest_of "$f")")
            continue
        fi
        [ -f "$f" ] || continue
        if awk '
            /^[[:space:]]*#/ { next }
            /^[[:space:]]*autologin-user[[:space:]]*=/ {
                line = $0
                sub(/^[^=]*=/, "", line)
                gsub(/[[:space:]]/, "", line)
                if (line != "") found = 1
            }
            /^[[:space:]]*autologin-guest[[:space:]]*=/ {
                line = $0
                sub(/^[^=]*=/, "", line)
                gsub(/[[:space:]]/, "", line)
                if (tolower(line) == "true") found = 1
            }
            END { exit found ? 0 : 1 }
        ' "$f"; then
            LIGHTDM_AUTOLOGIN_FILES+=("$(guest_of "$f")")
        fi
    done
    if [ -L "$ROOT/etc/inittab" ]; then
        SCAN_ERRORS+=("/etc/inittab is a symlink (audit the TTY autologin path)")
    elif [ -f "$ROOT/etc/inittab" ] && grep -Eq '^[[:space:]]*[^#].*(--autologin|autologin-user|autologin-guest)' "$ROOT/etc/inittab" 2>/dev/null; then
        TTY_AUTOLOGIN_CONFLICTS+=(/etc/inittab)
    fi

    # TTY/serial/console autologin is an independent boot path and stays a
    # hard conflict in kiosk mode. Scan admin overrides, vendor drop-ins and
    # runtime overrides in every systemd unit directory (not only /etc).
    local -a getty_dirs=("${unit_dirs_check[@]}")
    if [ -d "$ROOT/run/systemd/system" ] && [ ! -L "$ROOT/run/systemd/system" ]; then
        getty_dirs+=("$ROOT/run/systemd/system")
    fi
    local getty_rel
    for dir in "${getty_dirs[@]}"; do
        [ -d "$dir" ] || continue
        while IFS= read -r f; do
            [ -n "$f" ] || continue
            getty_rel="${f#"$dir"/}"
            case "$getty_rel" in
                *getty* | *autologin.conf) ;;
                *) continue ;;
            esac
            if grep -Eq '^[[:space:]]*[^#[:space:]].*(--autologin|autologin-user|autologin-guest)' "$f" 2>/dev/null; then
                TTY_AUTOLOGIN_CONFLICTS+=("$(guest_of "$f")")
            fi
        done < <(find "$dir" -maxdepth 2 -type f -print 2>/dev/null | sort)
    done
}

# classified_state: print masked|disabled|absent|invalid from the scan.
classified_state() {
    if [ "${#SCAN_ERRORS[@]}" -gt 0 ] || [ "${#MANAGED_LINKS[@]}" -gt 0 ]; then
        printf 'invalid\n'
        return
    fi
    if [ "$PKG_INSTALLED" = yes ] && [ -n "$UNIT_GUEST" ] && [ "$MASK_STATE" = valid ]; then
        printf 'masked\n'
    elif [ "$PKG_INSTALLED" = yes ] && [ -n "$UNIT_GUEST" ] && [ "$MASK_STATE" = none ]; then
        printf 'disabled\n'
    elif [ "$PKG_INSTALLED" = no ] && [ -z "$UNIT_GUEST" ] && [ "$MASK_STATE" = none ]; then
        printf 'absent\n'
    else
        printf 'invalid\n'
    fi
}

# remove_managed_links: delete only symlinks previously classified as managed
# LightDM enable links. Never touches a top-level mask or unknown entries.
remove_managed_links() {
    local link host target
    for link in "${MANAGED_LINKS[@]}"; do
        host="$(rpath "$link")"
        if [ ! -L "$host" ]; then
            if [ -e "$host" ] || [ -d "$host" ]; then
                die "refusing to remove non-symlink: $link"
            fi
            continue
        fi
        target="$(readlink "$host")"
        case "$link" in
            /etc/systemd/system/lightdm.service)
                die "internal error: refusing to remove top-level mask $link"
                ;;
        esac
        rm -f -- "$host" || die "failed to remove $link"
        say "removed LightDM enable link: $link -> $target"
    done
}

make_lightdm_mask() {
    local mask_host="$ROOT/etc/systemd/system/lightdm.service"
    if [ -L "$mask_host" ]; then
        [ "$(readlink "$mask_host")" = "/dev/null" ] && return 0
        die "top-level /etc/systemd/system/lightdm.service became an invalid link"
    fi
    [ ! -e "$mask_host" ] && [ ! -d "$mask_host" ] ||
        die "refusing to overwrite unknown /etc/systemd/system/lightdm.service"
    if [ -L "$ROOT/etc/systemd/system" ] || [ ! -d "$ROOT/etc/systemd/system" ]; then
        die "/etc/systemd/system is missing or not a directory"
    fi
    "$SYSTEMCTL" --root="$ROOT" mask lightdm.service ||
        die "systemctl --root=$ROOT mask lightdm.service failed"
    [ -L "$mask_host" ] && [ "$(readlink "$mask_host")" = "/dev/null" ] ||
        die "systemctl mask did not create /etc/systemd/system/lightdm.service -> /dev/null"
}

check_systemctl() {
    command -v "$SYSTEMCTL" >/dev/null 2>&1 ||
        die "systemctl not found: $SYSTEMCTL (required for offline LightDM disable/mask)"
}

# lightdm_snapshot: metadata/links relevant to the desktop boot path, used by
# the kiosk=no branch to prove it left the pre-existing state untouched.
lightdm_snapshot() {
    local p
    {
        find "$ROOT/etc/systemd/system" -mindepth 1 -maxdepth 2 \
            -printf '%P|%y|%l\n' 2>/dev/null || true
        find "$ROOT/run/systemd/system" -mindepth 1 -maxdepth 2 \
            -printf '%P|%y|%l\n' 2>/dev/null || true
        for p in "$ROOT/etc/X11/default-display-manager" \
            "$ROOT/etc/systemd/system/default.target"; do
            [ -e "$p" ] || [ -L "$p" ] || continue
            printf '%s|%s|%s\n' "$(guest_of "$p")" \
                "$(if [ -L "$p" ]; then printf 'symlink'; else printf 'entry'; fi)" \
                "$(readlink "$p" 2>/dev/null || printf '%s' '-')"
        done
    } | LC_ALL=C sort
}

# ---------------------------------- apply ----------------------------------

do_apply() {
    local state premasked actual
    local before_snapshot after_snapshot

    # Snapshot before kiosk=no so the unchanged branch is at least verified to
    # have not run any modifying command.
    if [ "$KIOSK" = no ]; then
        before_snapshot="$(lightdm_snapshot)"
        premasked=no
        if [ -L "$ROOT/etc/systemd/system/lightdm.service" ] &&
            [ "$(readlink "$ROOT/etc/systemd/system/lightdm.service")" = "/dev/null" ]; then
            premasked=yes
        fi
        after_snapshot="$(lightdm_snapshot)"
        if [ "$before_snapshot" != "$after_snapshot" ]; then
            die "LAUNCHER_KIOSK=no unexpectedly modified the desktop boot path"
        fi
        say "LAUNCHER_KIOSK=no: leaving LightDM, default.target and linger unchanged"
        printf 'LIGHTDM_STATE=unchanged\nLIGHTDM_PREMASKED=%s\n' "$premasked"
        return 0
    fi

    scan_state
    if [ "${#SCAN_ERRORS[@]}" -gt 0 ]; then
        printf '[lightdm] ERROR: refusing to change LightDM state:\n' >&2
        printf '  - %s\n' "${SCAN_ERRORS[@]}" >&2
        return 1
    fi
    if [ "${#TTY_AUTOLOGIN_CONFLICTS[@]}" -gt 0 ]; then
        printf '[lightdm] ERROR: active TTY/serial autologin configuration is not allowed in kiosk mode:\n' >&2
        printf '  - %s\n' "${TTY_AUTOLOGIN_CONFLICTS[@]}" >&2
        return 1
    fi
    if [ "${#LIGHTDM_AUTOLOGIN_FILES[@]}" -gt 0 ]; then
        say "WARN: LightDM autologin configuration present (neutralized because LightDM will be disabled/masked/absent): ${LIGHTDM_AUTOLOGIN_FILES[*]}"
    fi
    if [ "$SYSV_MANAGED" = yes ]; then
        say "managed Debian SysV LightDM files present (/etc/init.d/lightdm, ${#SYSV_RC_LINKS[@]} rc links); native lightdm.service overrides systemd-sysv-generator"
    fi

    if [ "$MASK_STATE" = valid ]; then
        # A valid persistent mask already exists: preserve it, do not unmask
        # and do not run disable (systemd 255 would ignore disable anyway).
        say "pre-existing persistent LightDM mask found; preserving it (disable not run)"
        if [ "${#MANAGED_LINKS[@]}" -gt 0 ]; then
            remove_managed_links
        fi
        if [ "${#EXTERNAL_DEPS[@]}" -gt 0 ]; then
            say "WARN: units declare dependencies on lightdm.service (neutralized by the persistent mask): ${EXTERNAL_DEPS[*]}"
        fi
        scan_state
        if [ "${#SCAN_ERRORS[@]}" -gt 0 ] || [ "${#MANAGED_LINKS[@]}" -gt 0 ] || [ "$MASK_STATE" != valid ]; then
            printf '[lightdm] ERROR: LightDM state is not clean after removing enable links:\n' >&2
            printf '  - %s\n' "${SCAN_ERRORS[@]}" "${MANAGED_LINKS[@]}" >&2
            return 1
        fi
        state=masked
        premasked=yes
    elif [ "$PKG_INSTALLED" = no ] && [ -z "$UNIT_GUEST" ] && [ "$MASK_STATE" = none ]; then
        if [ "${#MANAGED_LINKS[@]}" -gt 0 ]; then
            printf '[lightdm] ERROR: LightDM enable link(s) present although lightdm is not installed:\n' >&2
            printf '  - %s\n' "${MANAGED_LINKS[@]}" >&2
            return 1
        fi
        say "LightDM package and unit are absent; nothing to disable or mask"
        printf 'LIGHTDM_STATE=absent\nLIGHTDM_PREMASKED=no\n'
        return 0
    else
        # Installed and unmasked: genuinely disable first.
        if [ "$MASK" = no ] && [ "${#EXTERNAL_DEPS[@]}" -gt 0 ]; then
            printf '[lightdm] ERROR: disable-only mode is unsafe; units pull lightdm.service:\n' >&2
            printf '  - %s\n' "${EXTERNAL_DEPS[@]}" >&2
            return 1
        fi
        check_systemctl
        say "disabling lightdm.service offline with systemctl --root=$ROOT"
        "$SYSTEMCTL" --root="$ROOT" disable lightdm.service ||
            die "systemctl --root=$ROOT disable lightdm.service failed"
        # Never trust disable alone (systemd 255 returns 0 for a masked unit
        # and leaves display-manager.service/*.wants in place): rescan and
        # explicitly remove every managed enable link.
        scan_state
        if [ "${#SCAN_ERRORS[@]}" -gt 0 ]; then
            printf '[lightdm] ERROR: unexpected LightDM state after disable:\n' >&2
            printf '  - %s\n' "${SCAN_ERRORS[@]}" >&2
            return 1
        fi
        if [ "${#MANAGED_LINKS[@]}" -gt 0 ]; then
            remove_managed_links
        fi
        scan_state
        if [ "${#SCAN_ERRORS[@]}" -gt 0 ] || [ "${#MANAGED_LINKS[@]}" -gt 0 ]; then
            printf '[lightdm] ERROR: LightDM enable links remain after cleanup:\n' >&2
            printf '  - %s\n' "${SCAN_ERRORS[@]}" "${MANAGED_LINKS[@]}" >&2
            return 1
        fi
        if [ "$MASK" = yes ]; then
            make_lightdm_mask
            say "created persistent LightDM mask: /etc/systemd/system/lightdm.service -> /dev/null"
            scan_state
            if [ "${#SCAN_ERRORS[@]}" -gt 0 ] || [ "${#MANAGED_LINKS[@]}" -gt 0 ] || [ "$MASK_STATE" != valid ]; then
                printf '[lightdm] ERROR: LightDM mask verification failed after mask:\n' >&2
                printf '  - %s\n' "${SCAN_ERRORS[@]}" "${MANAGED_LINKS[@]}" >&2
                return 1
            fi
            state=masked
            premasked=no
        else
            if [ "$MASK_STATE" != none ]; then
                die "persistent LightDM mask appeared although LAUNCHER_MASK_LIGHTDM=no"
            fi
            state=disabled
            premasked=no
        fi
        if [ "${#EXTERNAL_DEPS[@]}" -gt 0 ]; then
            say "WARN: units declare dependencies on lightdm.service (neutralized by the persistent mask): ${EXTERNAL_DEPS[*]}"
        fi
    fi

    printf 'LIGHTDM_STATE=%s\nLIGHTDM_PREMASKED=%s\n' "$state" "$premasked"
}

# --------------------------------- verify ---------------------------------

VERIFY_FAILURES=0
vok() {
    printf 'ok\t%s\n' "$*"
}
vfail() {
    VERIFY_FAILURES=$((VERIFY_FAILURES + 1))
    printf 'fail\t%s\n' "$*"
}
vwarn() {
    printf 'warn\t%s\n' "$*"
}

do_verify() {
    local actual premasked_actual state_raw

    case "$EXPECTED_STATE" in
        disabled | masked | absent | unchanged) ;;
        *) vfail "--state must be one of disabled, masked, absent, unchanged (got: ${EXPECTED_STATE:-missing})" ;;
    esac
    case "$EXPECTED_PREMASKED" in
        yes | no) ;;
        *) vfail "--premasked must be yes or no (got: ${EXPECTED_PREMASKED:-missing})" ;;
    esac

    scan_state

    if [ "$KIOSK" = no ]; then
        if [ "$EXPECTED_STATE" = unchanged ]; then
            vok "LAUNCHER_KIOSK=no: LightDM state is unchanged"
        else
            vfail "LAUNCHER_KIOSK=no requires LIGHTDM_STATE=unchanged, buildinfo has '${EXPECTED_STATE}'"
        fi
        premasked_actual=no
        if [ "$MASK_STATE" = valid ]; then
            premasked_actual=yes
        fi
        if [ "$EXPECTED_PREMASKED" = "$premasked_actual" ]; then
            vok "pre-existing LightDM mask state matches buildinfo (premasked=$premasked_actual)"
        else
            vfail "buildinfo LAUNCHER_LIGHTDM_PREMASKED=${EXPECTED_PREMASKED} does not match image (premasked=$premasked_actual)"
        fi
        if [ "$VERIFY_FAILURES" -eq 0 ]; then
            return 0
        fi
        return 1
    fi

    # Errors from the structural scan.
    for state_raw in "${SCAN_ERRORS[@]}"; do
        vfail "$state_raw"
    done
    for state_raw in "${MANAGED_LINKS[@]}"; do
        vfail "LightDM enable link remains: $state_raw"
    done
    for state_raw in "${TTY_AUTOLOGIN_CONFLICTS[@]}"; do
        vfail "active TTY/serial autologin configuration is not allowed in kiosk mode: $state_raw"
    done
    for state_raw in "${LIGHTDM_AUTOLOGIN_FILES[@]}"; do
        vwarn "LightDM autologin config present (neutralized: LightDM is disabled/masked/absent in kiosk mode): $state_raw"
    done

    actual="$(classified_state)"
    if [ "$actual" = invalid ]; then
        vfail "LightDM state is invalid or conflicted"
    elif [ "$actual" = masked ]; then
        vok "top-level persistent LightDM mask: /etc/systemd/system/lightdm.service -> /dev/null"
    elif [ "$actual" = disabled ]; then
        vok "LightDM is disabled without a persistent mask"
    elif [ "$actual" = absent ]; then
        vok "LightDM package and unit are absent"
    fi

    if [ "$SYSV_MANAGED" = yes ]; then
        vok "managed Debian SysV LightDM files present: /etc/init.d/lightdm + ${#SYSV_RC_LINKS[@]} rc links (native unit overrides systemd-sysv-generator; state=$actual)"
    else
        vok "no SysV LightDM startup path"
    fi

    if [ "$MASK_STATE" = invalid ]; then
        : # already reported in SCAN_ERRORS
    fi

    # Alias / other display manager / runtime checks that succeeded.
    if [ ! -L "$ROOT/etc/systemd/system/display-manager.service" ] &&
        [ ! -e "$ROOT/etc/systemd/system/display-manager.service" ]; then
        vok "no display-manager.service enable link"
    fi
    if [ "$actual" != invalid ] && [ "$actual" != absent ]; then
        if [ ! -L "$ROOT/run/systemd/system/lightdm.service" ] &&
            [ ! -e "$ROOT/run/systemd/system/lightdm.service" ]; then
            vok "no runtime/temporary LightDM mask or link"
        fi
    fi

    # External dependency policy.
    for state_raw in "${EXTERNAL_DEPS[@]}"; do
        if [ "$EXPECTED_STATE" = masked ] || [ "$actual" = masked ]; then
            vwarn "unit declares a dependency on lightdm.service (neutralized by the persistent mask): $state_raw"
        else
            vfail "unit declares a dependency on lightdm.service and no persistent mask neutralizes it: $state_raw"
        fi
    done

    # Buildinfo state vs config vs filesystem.
    if [ "$EXPECTED_STATE" = "$actual" ]; then
        vok "buildinfo LAUNCHER_LIGHTDM_STATE=$actual matches the image"
    else
        vfail "buildinfo LAUNCHER_LIGHTDM_STATE=${EXPECTED_STATE:-missing} does not match the image ($actual)"
    fi

    case "$MASK" in
        yes)
            case "$actual" in
                masked)
                    if [ "$EXPECTED_PREMASKED" = yes ]; then
                        vok "pre-existing LightDM mask preserved (disable not run)"
                    elif [ "$EXPECTED_PREMASKED" = no ]; then
                        vok "persistent LightDM mask created by this image build"
                    fi
                    ;;
                absent)
                    vwarn "LAUNCHER_MASK_LIGHTDM=yes but lightdm is not installed; state is absent"
                    [ "$EXPECTED_PREMASKED" = no ] || vfail "LAUNCHER_LIGHTDM_PREMASKED must be no when state is absent"
                    ;;
                *)
                    vfail "LAUNCHER_MASK_LIGHTDM=yes requires a persistent LightDM mask (state=$actual)"
                    ;;
            esac
            ;;
        no)
            case "$actual" in
                disabled)
                    [ "$EXPECTED_PREMASKED" = no ] || vfail "LAUNCHER_LIGHTDM_PREMASKED must be no for disabled state"
                    ;;
                masked)
                    if [ "$EXPECTED_PREMASKED" = yes ]; then
                        vok "pre-existing LightDM mask preserved although LAUNCHER_MASK_LIGHTDM=no"
                    else
                        vfail "LAUNCHER_MASK_LIGHTDM=no must not create a LightDM mask (state=masked, premasked=no)"
                    fi
                    ;;
                absent)
                    [ "$EXPECTED_PREMASKED" = no ] || vfail "LAUNCHER_LIGHTDM_PREMASKED must be no when state is absent"
                    ;;
                *)
                    vfail "LAUNCHER_MASK_LIGHTDM=no requires disabled (or absent/pre-masked) LightDM state (state=$actual)"
                    ;;
            esac
            ;;
    esac

    if [ "$EXPECTED_PREMASKED" = yes ] && [ "$MASK_STATE" != valid ]; then
        vfail "buildinfo records a pre-existing LightDM mask but /etc/systemd/system/lightdm.service is not -> /dev/null"
    fi
    if [ "$EXPECTED_PREMASKED" = no ] && [ "$MASK_STATE" = valid ] && [ "$MASK" = no ]; then
        vfail "unexpected LightDM mask present with LAUNCHER_MASK_LIGHTDM=no and premasked=no"
    fi

    [ "$VERIFY_FAILURES" -eq 0 ]
}

case "$MODE" in
    apply)
        do_apply || exit 1
        ;;
    verify)
        do_verify || exit 1
        ;;
esac
