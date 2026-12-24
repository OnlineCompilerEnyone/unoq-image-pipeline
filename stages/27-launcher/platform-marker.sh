#!/usr/bin/env bash
#
# Image-owned CardputerQ platform marker for UNO Q (stage 27).
#
# The marker is written before `dpkg -i` so the shared applaunch package can
# identify the product and skip Raspberry Pi-first-boot/ADB migration logic:
#   /etc/applaunch        root:root 0755
#   /etc/applaunch/platform  root:root 0644, single line "cardputerq"
#
# ROOT is `/` inside the image chroot, a mounted rootfs, or a fixture
# directory. Parent paths must not be symlinks or writable by unprivileged
# users. An existing marker is only accepted when it is already canonical; an
# unknown file/symlink is never overwritten.
# Content must be exactly "cardputerq" or "cardputerq\n" (same rule as the
# launcher C++/shell validators): NUL padding, CRLF and extra lines are
# rejected, because shell command substitution alone would silently drop NUL.
# PLATFORM_TEST_OWNER=UID:GID is a fixture-only override for the expected
# owner (production default 0:0); it lets unprivileged tests exercise apply.
#
# Usage:
#   platform-marker.sh apply  --root ROOT
#   platform-marker.sh verify --root ROOT
#
# verify prints TSV lines (`ok<TAB>msg`, `fail<TAB>msg`) and exits 1 on failure.
#
set -euo pipefail

MODE=""
ROOT=""
PLATFORM="cardputerq"
EXPECTED_OWNER="${PLATFORM_TEST_OWNER:-0:0}"

usage() {
    cat >&2 <<'EOF'
usage: platform-marker.sh apply|verify --root ROOT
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
        -h | --help)
            usage
            ;;
        *)
            printf '[platform] ERROR: unknown argument: %s\n' "$1" >&2
            usage
            ;;
    esac
done

[ -n "$MODE" ] || usage
[ -n "$ROOT" ] || usage
[ -d "$ROOT" ] || {
    printf '[platform] ERROR: root directory not found: %s\n' "$ROOT" >&2
    exit 1
}
ROOT="$(cd "$ROOT" && pwd -P)"
if [ "$ROOT" = "/" ]; then
    ROOT_PREFIX=""
else
    ROOT_PREFIX="$ROOT"
fi
case "$EXPECTED_OWNER" in
    *:*)
        EXPECT_UID="${EXPECTED_OWNER%%:*}"
        EXPECT_GID="${EXPECTED_OWNER##*:}"
        ;;
    *)
        printf '[platform] ERROR: PLATFORM_TEST_OWNER must be UID:GID, got: %s\n' "$EXPECTED_OWNER" >&2
        exit 2
        ;;
esac
case "$EXPECT_UID" in '' | *[!0-9]*) printf '[platform] ERROR: invalid expected UID: %s\n' "$EXPECT_UID" >&2; exit 2 ;; esac
case "$EXPECT_GID" in '' | *[!0-9]*) printf '[platform] ERROR: invalid expected GID: %s\n' "$EXPECT_GID" >&2; exit 2 ;; esac

say() { printf '[platform] %s\n' "$*" >&2; }
die() {
    printf '[platform] ERROR: %s\n' "$*" >&2
    exit 1
}

marker_content_ok() {
    local file="$1" size clean_size content
    [ -f "$file" ] && [ ! -L "$file" ] || return 1
    size="$(wc -c <"$file" 2>/dev/null | tr -d '[:space:]')" || return 1
    case "$size" in '' | *[!0-9]*) return 1 ;; esac
    [ "$size" -le 32 ] || return 1
    clean_size="$(LC_ALL=C tr -d '\000' <"$file" 2>/dev/null | wc -c | tr -d '[:space:]')" || return 1
    [ "$clean_size" = "$size" ] || return 1
    content="$(cat -- "$file" 2>/dev/null; printf x)" || return 1
    [ "$content" = "cardputerqx" ] || [ "$content" = $'cardputerq\nx' ]
}

fs_mode() {
    stat -c '%a' "$1" 2>/dev/null || true
}

fs_owner() {
    stat -c '%u:%g' "$1" 2>/dev/null || true
}

# ------------------------------- apply -------------------------------------

do_apply() {
    local etc_root="$ROOT_PREFIX/etc"
    local dir="$etc_root/applaunch"
    local target="$dir/platform"
    local root_mode etc_mode dir_mode owner tmp

    # Path type/symlink checks before ownership: never follow a symlink out of
    # ROOT.
    [ -L "$etc_root" ] && die "/etc is a symlink; refusing to write the platform marker"
    [ -d "$etc_root" ] || die "missing /etc in root: $etc_root"
    [ -L "$dir" ] && die "/etc/applaunch is a symlink; refusing to write the platform marker"
    if [ -e "$dir" ] || [ -d "$dir" ]; then
        [ -d "$dir" ] || die "/etc/applaunch exists but is not a directory"
    fi
    [ -L "$target" ] && die "/etc/applaunch/platform is a symlink; refusing to overwrite it"
    if [ -e "$target" ] || [ -d "$target" ]; then
        [ -f "$target" ] || die "/etc/applaunch/platform exists but is not a regular file"
    fi

    # Parent path safety: /etc and /etc/applaunch must be root-owned and not
    # group/other writable so an unprivileged account cannot replace the
    # marker. Existing directories are validated, never chmod/chown'ed.
    #
    # The UNO Q upstream root filesystem's own "/" inode is owned by UID/GID
    # 1001, not 0:0.  The marker's actual security boundary is /etc (owned by
    # root:root 0755), so validate the root inode only for group/other
    # writability and record its owner instead of refusing the upstream layout.
    owner="$(fs_owner "$ROOT_PREFIX/")"
    root_mode="$(fs_mode "$ROOT_PREFIX/")"
    (( (8#$root_mode & 0022) == 0 )) || die "filesystem root is writable by non-root users (mode $root_mode)"
    if [ "$owner" != "$EXPECTED_OWNER" ]; then
        say "note: filesystem root is owned by ${owner:-unknown} (upstream image metadata); /etc and /etc/applaunch remain root-owned"
    fi

    owner="$(fs_owner "$etc_root")"
    [ "$owner" = "$EXPECTED_OWNER" ] || die "/etc is owned by ${owner:-unknown}, expected $EXPECTED_OWNER"
    etc_mode="$(fs_mode "$etc_root")"
    (( (8#$etc_mode & 0022) == 0 )) || die "/etc is writable by non-root users (mode $etc_mode)"
    (( (8#$etc_mode & 0111) != 0 )) || die "/etc is not traversable (mode $etc_mode)"

    if [ -d "$dir" ]; then
        owner="$(fs_owner "$dir")"
        [ "$owner" = "$EXPECTED_OWNER" ] || die "/etc/applaunch is owned by ${owner:-unknown}, expected $EXPECTED_OWNER"
        dir_mode="$(fs_mode "$dir")"
        [ "$dir_mode" = "755" ] || die "/etc/applaunch mode is $dir_mode, expected 0755"
    else
        install -d -m 0755 -o "$EXPECT_UID" -g "$EXPECT_GID" -- "$dir" ||
            die "failed to create /etc/applaunch"
        owner="$(fs_owner "$dir")"
        [ "$owner" = "$EXPECTED_OWNER" ] || die "/etc/applaunch owner is ${owner:-unknown} after creation"
    fi

    if [ -e "$target" ]; then
        [ -f "$target" ] && [ ! -L "$target" ] ||
            die "/etc/applaunch/platform is not a regular file"
        owner="$(fs_owner "$target")"
        [ "$owner" = "$EXPECTED_OWNER" ] || die "/etc/applaunch/platform is owned by ${owner:-unknown}, expected $EXPECTED_OWNER"
        dir_mode="$(fs_mode "$target")"
        [ "$dir_mode" = "644" ] || die "/etc/applaunch/platform mode is $dir_mode, expected 0644"
        marker_content_ok "$target" ||
            die "/etc/applaunch/platform has unexpected content; refusing to overwrite it"
        say "existing platform marker is valid: $PLATFORM"
        return 0
    fi

    tmp="$(mktemp "$dir/.platform.XXXXXX")" || die "failed to create temporary marker"
    # shellcheck disable=SC2064 # $tmp is fixed before the trap runs
    trap 'rm -f -- "$tmp"' EXIT
    printf '%s\n' "$PLATFORM" >"$tmp" || die "failed to write platform marker"
    chmod 0644 "$tmp" || die "failed to chmod platform marker"
    chown "$EXPECTED_OWNER" "$tmp" || die "failed to chown platform marker"
    mv -f -- "$tmp" "$target" || die "failed to install platform marker"
    trap - EXIT
    marker_content_ok "$target" || die "installed platform marker failed content check"
    [ "$(fs_owner "$target")" = "$EXPECTED_OWNER" ] || die "installed platform marker owner mismatch"
    [ "$(fs_mode "$target")" = "644" ] || die "installed platform marker mode mismatch"
    say "wrote /etc/applaunch/platform=$PLATFORM"
}

# ------------------------------- verify ------------------------------------

VFAILURES=0
vok() { printf 'ok\t%s\n' "$*"; }
vfail() {
    VFAILURES=$((VFAILURES + 1))
    printf 'fail\t%s\n' "$*"
}

do_verify() {
    local etc_root="$ROOT_PREFIX/etc"
    local dir="$etc_root/applaunch"
    local target="$dir/platform"
    local owner mode

    if [ -L "$etc_root" ]; then
        vfail "/etc is a symlink"
    elif [ ! -d "$etc_root" ]; then
        vfail "missing /etc"
    else
        owner="$(fs_owner "$etc_root")"
        mode="$(fs_mode "$etc_root")"
        if [ "$owner" = "$EXPECTED_OWNER" ]; then
            vok "/etc owned by $EXPECTED_OWNER"
        else
            vfail "/etc owner is ${owner:-unknown}, expected $EXPECTED_OWNER"
        fi
        if (( (8#$mode & 0022) == 0 && (8#$mode & 0001) != 0 )); then
            vok "/etc is not group/other writable and is world-traversable (mode $mode)"
        else
            vfail "/etc mode $mode is unsafe for the platform marker parent path"
        fi
    fi

    if [ -L "$dir" ]; then
        vfail "/etc/applaunch is a symlink"
    elif [ ! -d "$dir" ]; then
        vfail "missing directory: /etc/applaunch"
    else
        owner="$(fs_owner "$dir")"
        mode="$(fs_mode "$dir")"
        if [ "$owner" = "$EXPECTED_OWNER" ]; then
            vok "/etc/applaunch owned by $EXPECTED_OWNER"
        else
            vfail "/etc/applaunch owner is ${owner:-unknown}, expected $EXPECTED_OWNER"
        fi
        if [ "$mode" = "755" ]; then
            vok "/etc/applaunch mode 0755"
        else
            vfail "/etc/applaunch mode is $mode, expected 0755"
        fi
    fi

    if [ -L "$target" ]; then
        vfail "/etc/applaunch/platform is a symlink"
    elif [ ! -f "$target" ]; then
        vfail "missing regular file: /etc/applaunch/platform"
    else
        owner="$(fs_owner "$target")"
        mode="$(fs_mode "$target")"
        if [ "$owner" = "$EXPECTED_OWNER" ]; then
            vok "/etc/applaunch/platform owned by $EXPECTED_OWNER"
        else
            vfail "/etc/applaunch/platform owner is ${owner:-unknown}, expected $EXPECTED_OWNER"
        fi
        if [ "$mode" = "644" ]; then
            vok "/etc/applaunch/platform mode 0644"
        else
            vfail "/etc/applaunch/platform mode is $mode, expected 0644"
        fi
        if marker_content_ok "$target"; then
            vok "/etc/applaunch/platform content is the single line 'cardputerq'"
        else
            vfail "/etc/applaunch/platform content is not the single line 'cardputerq'"
        fi
    fi

    [ "$VFAILURES" -eq 0 ]
}

case "$MODE" in
    apply) do_apply ;;
    verify) do_verify ;;
esac
