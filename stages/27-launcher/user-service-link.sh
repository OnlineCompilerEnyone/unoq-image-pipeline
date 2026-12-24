#!/usr/bin/env bash
#
# Manage the per-user APPLaunch.service enable link for UNO Q (stage 27).
#
# The package postinst creates/expects:
#   <home>/.config/systemd/user/default.target.wants/APPLaunch.service
#     -> /usr/lib/systemd/user/APPLaunch.service
#
# ROOT is `/` inside the image chroot, a mounted home partition, or a fixture
# directory. The home mount root and existing parent directories must be owned
# by the launcher UID/GID and traversable. `apply` repairs only that managed
# link: it preserves existing directory permissions/ownership and user
# content, follows parent symlinks only when they stay inside the user's home,
# creates only missing directories, and uses `chown -h` for the link. A
# regular file, an unknown link target or an escaping parent link aborts
# without overwriting anything.
#
# Usage:
#   user-service-link.sh apply  --root ROOT (--user NAME | --uid N --gid N --home PATH)
#   user-service-link.sh verify --root ROOT (--user NAME | --uid N --gid N --home PATH)
#
# verify prints TSV lines (`ok<TAB>msg`, `fail<TAB>msg`) and exits 1 on failure.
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

MODE=""
ROOT=""
USER_NAME=""
UID_ARG=""
GID_ARG=""
HOME_ARG=""
SERVICE_GUEST="/usr/lib/systemd/user/APPLaunch.service"

usage() {
    cat >&2 <<'EOF'
usage: user-service-link.sh apply|verify --root ROOT
       [--user NAME] [--uid UID] [--gid GID] [--home GUEST_HOME]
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
        --user)
            USER_NAME="${2:?--user needs a name}"
            shift 2
            ;;
        --uid)
            UID_ARG="${2:?--uid needs a number}"
            shift 2
            ;;
        --gid)
            GID_ARG="${2:?--gid needs a number}"
            shift 2
            ;;
        --home)
            HOME_ARG="${2:?--home needs a path}"
            shift 2
            ;;
        -h | --help)
            usage
            ;;
        *)
            printf '[user-link] ERROR: unknown argument: %s\n' "$1" >&2
            usage
            ;;
    esac
done

[ -n "$MODE" ] || usage
[ -n "$ROOT" ] || usage
[ -d "$ROOT" ] || {
    printf '[user-link] ERROR: root directory not found: %s\n' "$ROOT" >&2
    exit 1
}
ROOT="$(cd "$ROOT" && pwd -P)"
if [ "$ROOT" = "/" ]; then
    ROOT_PREFIX=""
else
    ROOT_PREFIX="$ROOT"
fi

say() { printf '[user-link] %s\n' "$*" >&2; }
die() {
    printf '[user-link] ERROR: %s\n' "$*" >&2
    exit 1
}

# --- resolve target identity -------------------------------------------------

PASSWD_UID=""
PASSWD_GID=""
PASSWD_HOME=""
if [ -n "$USER_NAME" ]; then
    passwd_file="$ROOT_PREFIX/etc/passwd"
    [ -f "$passwd_file" ] || die "missing $passwd_file"
    passwd_line="$(awk -F: -v u="$USER_NAME" '$1 == u { print $3 ":" $4 ":" $6; exit }' "$passwd_file")"
    [ -n "$passwd_line" ] || die "user not found in /etc/passwd: $USER_NAME"
    IFS=: read -r PASSWD_UID PASSWD_GID PASSWD_HOME <<<"$passwd_line"
fi

APP_UID="${UID_ARG:-$PASSWD_UID}"
APP_GID="${GID_ARG:-$PASSWD_GID}"
APP_HOME="${HOME_ARG:-$PASSWD_HOME}"

case "$APP_UID" in '' | *[!0-9]*) die "invalid or missing UID: ${APP_UID:-empty}" ;; esac
case "$APP_GID" in '' | *[!0-9]*) die "invalid or missing GID: ${APP_GID:-empty}" ;; esac
case "$APP_HOME" in
    /*) ;;
    *) die "invalid or missing home (must be absolute): ${APP_HOME:-empty}" ;;
esac
# Normalize trailing slashes except for "/".
while [ "$APP_HOME" != "/" ] && [ "${APP_HOME%/}" != "$APP_HOME" ]; do
    APP_HOME="${APP_HOME%/}"
done
case "/$APP_HOME/" in
    *"/../"* | *"/./"*) die "home path must not contain . or .. components: $APP_HOME" ;;
esac
if [ -n "$UID_ARG" ] && [ -n "$PASSWD_UID" ] && [ "$UID_ARG" != "$PASSWD_UID" ]; then
    die "--uid $UID_ARG conflicts with passwd UID $PASSWD_UID for $USER_NAME"
fi
if [ -n "$GID_ARG" ] && [ -n "$PASSWD_GID" ] && [ "$GID_ARG" != "$PASSWD_GID" ]; then
    die "--gid $GID_ARG conflicts with passwd GID $PASSWD_GID for $USER_NAME"
fi
if [ -n "$HOME_ARG" ] && [ -n "$PASSWD_HOME" ] && [ "$HOME_ARG" != "$PASSWD_HOME" ]; then
    die "--home $HOME_ARG conflicts with passwd home $PASSWD_HOME for $USER_NAME"
fi

rpath() {
    printf '%s%s\n' "$ROOT_PREFIX" "$1"
}

# guest_join BASE COMPONENT
guest_join() {
    if [ "$1" = "/" ]; then
        printf '/%s\n' "$2"
    else
        printf '%s/%s\n' "$1" "$2"
    fi
}

path_traversable_by_user() {
    local host="$1" uid="$2" gid="$3" mode owner group
    mode="$(stat -c '%a' "$host" 2>/dev/null)" || return 1
    owner="$(stat -c '%u' "$host" 2>/dev/null)" || return 1
    group="$(stat -c '%g' "$host" 2>/dev/null)" || return 1
    if [ "$owner" = "$uid" ]; then
        (( (8#$mode & 0100) != 0 ))
    elif [ "$group" = "$gid" ]; then
        (( (8#$mode & 0010) != 0 ))
    else
        (( (8#$mode & 0001) != 0 ))
    fi
}

# validate_existing_dir HOST_GUEST_PATH HOST_PATH
# Existing chain directories are never chmod/chown'ed; they must be real
# directories (or in-home symlinks, validated by the caller) owned by the
# launcher user and traversable by that user.
validate_existing_dir() {
    local guest="$1" host="$2" owner
    [ -d "$host" ] || die "not a directory: $guest"
    owner="$(stat -c '%u:%g' "$host" 2>/dev/null || true)"
    [ "$owner" = "$APP_UID:$APP_GID" ] ||
        die "existing directory $guest is owned by ${owner:-unknown}, expected $APP_UID:$APP_GID"
    path_traversable_by_user "$host" "$APP_UID" "$APP_GID" ||
        die "existing directory $guest is not traversable by UID $APP_UID"
}

# Normalize/validate the home directory itself. It must be a real directory
# (not a symlink) and resolve to itself inside ROOT.
home_host="$(rpath "$APP_HOME")"
if [ -L "$home_host" ]; then
    die "home directory must not be a symlink: $APP_HOME"
fi
if [ ! -d "$home_host" ]; then
    die "home directory does not exist: $APP_HOME"
fi
resolved_home="$(root_resolve_path "$ROOT" "$APP_HOME")" || die "cannot resolve home inside root: $APP_HOME"
[ "$resolved_home" = "$APP_HOME" ] ||
    die "home path resolves outside its configured location: $APP_HOME -> $resolved_home"
if [ "$MODE" = apply ]; then
    home_owner="$(stat -c '%u:%g' "$home_host" 2>/dev/null || true)"
    [ "$home_owner" = "$APP_UID:$APP_GID" ] ||
        die "home directory is owned by ${home_owner:-unknown}, expected $APP_UID:$APP_GID: $APP_HOME"
    path_traversable_by_user "$home_host" "$APP_UID" "$APP_GID" ||
        die "home directory is not traversable by UID $APP_UID: $APP_HOME"
fi

CHAIN_COMPONENTS=(.config systemd user default.target.wants)

# Resolve one chain component, rejecting parent symlinks that escape home.
# Sets CHAIN_GUEST and CHAIN_HOST.
resolve_chain_component() {
    local guest="$1" host resolved resolved_host
    host="$(rpath "$guest")"
    if [ -L "$host" ]; then
        resolved="$(root_resolve_path "$ROOT" "$guest")" ||
            die "cannot resolve parent symlink inside root: $guest"
        root_path_under "$resolved_home" "$resolved" ||
            die "parent symlink escapes the user home: $guest -> $resolved"
        resolved_host="$(rpath "$resolved")"
        [ -d "$resolved_host" ] || die "parent symlink target is not a directory: $guest -> $resolved"
        CHAIN_GUEST="$resolved"
        CHAIN_HOST="$resolved_host"
        return 0
    fi
    CHAIN_GUEST="$guest"
    CHAIN_HOST="$host"
}

# ---------------------------------- apply ----------------------------------

do_apply() {
    local current_guest="$resolved_home"
    local part guest host link_guest link_host target
    local -a created=()

    for part in "${CHAIN_COMPONENTS[@]}"; do
        guest="$(guest_join "$current_guest" "$part")"
        host="$(rpath "$guest")"
        if [ -L "$host" ]; then
            resolve_chain_component "$guest"
            validate_existing_dir "$CHAIN_GUEST" "$CHAIN_HOST"
            current_guest="$CHAIN_GUEST"
        elif [ -d "$host" ]; then
            validate_existing_dir "$guest" "$host"
            current_guest="$guest"
        elif [ -e "$host" ]; then
            die "existing parent is not a directory: $guest"
        else
            install -d -m 0755 -o "$APP_UID" -g "$APP_GID" -- "$host" ||
                die "failed to create directory: $guest"
            validate_existing_dir "$guest" "$host"
            created+=("$guest")
            current_guest="$guest"
        fi
    done

    link_guest="$(guest_join "$current_guest" "APPLaunch.service")"
    link_host="$(rpath "$link_guest")"
    if [ -L "$link_host" ]; then
        target="$(readlink "$link_host")"
        [ "$target" = "$SERVICE_GUEST" ] ||
            die "unknown APPLaunch.service symlink target '$target' (expected '$SERVICE_GUEST'); refusing to overwrite $link_guest"
        chown -h "$APP_UID:$APP_GID" "$link_host" ||
            die "failed to set owner of existing link: $link_guest"
        say "kept existing per-user enable link: $link_guest -> $target"
    elif [ -e "$link_host" ] || [ -d "$link_host" ]; then
        die "refusing to overwrite non-symlink at $link_guest"
    else
        ln -s -- "$SERVICE_GUEST" "$link_host" ||
            die "failed to create link: $link_guest"
        chown -h "$APP_UID:$APP_GID" "$link_host" ||
            die "failed to set owner of link: $link_guest"
        say "created per-user enable link: $link_guest -> $SERVICE_GUEST"
    fi
    # Final guard: the link target and owner must match even when it existed.
    [ -L "$link_host" ] || die "link disappeared: $link_guest"
    [ "$(readlink "$link_host")" = "$SERVICE_GUEST" ] ||
        die "unexpected link target: $link_guest -> $(readlink "$link_host")"
    [ "$(stat -c '%u:%g' "$link_host" 2>/dev/null || true)" = "$APP_UID:$APP_GID" ] ||
        die "link owner mismatch: $link_guest"
    if [ "${#created[@]}" -gt 0 ]; then
        say "created missing directories: ${created[*]}"
    fi
}

# --------------------------------- verify ----------------------------------

VFAILURES=0
vok() { printf 'ok\t%s\n' "$*"; }
vfail() {
    VFAILURES=$((VFAILURES + 1))
    printf 'fail\t%s\n' "$*"
}

do_verify() {
    local current_guest="$resolved_home"
    local part guest host resolved resolved_host owner mode link_guest link_host target
    local safe_chain=1
    local home_owner

    home_owner="$(stat -c '%u:%g' "$home_host" 2>/dev/null || true)"
    if [ "$home_owner" = "$APP_UID:$APP_GID" ]; then
        vok "home directory $APP_HOME owned by $home_owner"
    else
        vfail "home directory $APP_HOME is owned by ${home_owner:-unknown}, expected $APP_UID:$APP_GID"
    fi
    if path_traversable_by_user "$home_host" "$APP_UID" "$APP_GID"; then
        vok "home directory $APP_HOME is traversable by UID $APP_UID"
    else
        vfail "home directory $APP_HOME is not traversable by UID $APP_UID"
    fi

    for part in "${CHAIN_COMPONENTS[@]}"; do
        guest="$(guest_join "$current_guest" "$part")"
        host="$(rpath "$guest")"
        if [ -L "$host" ]; then
            resolved="$(root_resolve_path "$ROOT" "$guest" 2>/dev/null || true)"
            if [ -n "$resolved" ] && root_path_under "$resolved_home" "$resolved" && [ -d "$(rpath "$resolved")" ]; then
                resolved_host="$(rpath "$resolved")"
                owner="$(stat -c '%u:%g' "$resolved_host" 2>/dev/null || true)"
                if [ "$owner" = "$APP_UID:$APP_GID" ] && path_traversable_by_user "$resolved_host" "$APP_UID" "$APP_GID"; then
                    vok "parent symlink stays inside home: $guest -> $resolved"
                else
                    vfail "parent symlink target $resolved is not an owned, traversable directory (owner ${owner:-unknown})"
                fi
                current_guest="$resolved"
            else
                vfail "parent symlink escapes home or is broken: $guest"
                safe_chain=0
                break
            fi
        elif [ -d "$host" ]; then
            owner="$(stat -c '%u:%g' "$host" 2>/dev/null || true)"
            mode="$(stat -c '%a' "$host" 2>/dev/null || true)"
            if [ "$owner" = "$APP_UID:$APP_GID" ]; then
                vok "directory $guest owned by $owner (mode $mode)"
            else
                vfail "directory $guest is owned by ${owner:-unknown}, expected $APP_UID:$APP_GID"
            fi
            if path_traversable_by_user "$host" "$APP_UID" "$APP_GID"; then
                vok "directory $guest is traversable by UID $APP_UID"
            else
                vfail "directory $guest is not traversable by UID $APP_UID (mode $mode)"
            fi
            current_guest="$guest"
        else
            if [ -e "$host" ]; then
                vfail "parent is not a directory: $guest"
            else
                vfail "missing directory: $guest"
            fi
            current_guest="$guest"
        fi
    done

    if [ "$safe_chain" -ne 1 ]; then
        vfail "cannot verify per-user enable link through an unsafe parent chain"
        return 1
    fi

    link_guest="$(guest_join "$current_guest" "APPLaunch.service")"
    link_host="$(rpath "$link_guest")"
    if [ -L "$link_host" ]; then
        target="$(readlink "$link_host")"
        if [ "$target" = "$SERVICE_GUEST" ]; then
            vok "per-user enable link $link_guest -> $target"
        else
            vfail "per-user enable link $link_guest points to '$target', expected '$SERVICE_GUEST'"
        fi
        owner="$(stat -c '%u:%g' "$link_host" 2>/dev/null || true)"
        if [ "$owner" = "$APP_UID:$APP_GID" ]; then
            vok "per-user enable link owned by $owner"
        else
            vfail "per-user enable link owner is ${owner:-unknown}, expected $APP_UID:$APP_GID"
        fi
    elif [ -e "$link_host" ] || [ -d "$link_host" ]; then
        vfail "per-user enable path is not a symlink: $link_guest"
    else
        vfail "missing per-user enable link: $link_guest"
    fi

    [ "$VFAILURES" -eq 0 ]
}

case "$MODE" in
    apply) do_apply ;;
    verify) do_verify ;;
esac
