#!/usr/bin/env bash
#
# /tmp handling and private staging for stage 27-launcher.
#
# The rootfs /tmp must stay root:root 1777 (the sticky bit matters). Earlier
# versions ran `install -d -m 0755 "$MNT/tmp"`, which changed an existing
# directory's mode. This helper:
#   * prepare: verifies an existing /tmp is a real 1777 directory without
#     modifying its mode, creates it as 1777 only when missing, then creates a
#     private root-only directory /tmp/unoq-launcher.XXXXXXXX and prints its
#     host path;
#   * cleanup: removes only a direct child of ROOT/tmp named unoq-launcher.*
#     (single path component; /, . and .. components are rejected);
#   * check: read-only verification of /tmp mode/ownership and leftovers
#     (TSV lines `ok<TAB>msg` / `fail<TAB>msg`; exit 1 on failure).
#
set -euo pipefail

MODE=""
ROOT=""
DIR=""

usage() {
    cat >&2 <<'EOF'
usage:
  staging.sh prepare --root ROOT
  staging.sh cleanup --root ROOT --dir HOST_STAGING_DIR
  staging.sh check   --root ROOT
  staging.sh verify  --root ROOT   (alias of check)
EOF
    exit 2
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        prepare | cleanup | check | verify)
            [ -z "$MODE" ] || usage
            MODE="$1"
            shift
            ;;
        --root)
            ROOT="${2:?--root needs a directory}"
            shift 2
            ;;
        --dir)
            DIR="${2:?--dir needs a directory}"
            shift 2
            ;;
        -h | --help)
            usage
            ;;
        *)
            printf '[staging] ERROR: unknown argument: %s\n' "$1" >&2
            usage
            ;;
    esac
done

[ -n "$MODE" ] || usage
[ -n "$ROOT" ] || usage
[ -d "$ROOT" ] || {
    printf '[staging] ERROR: root directory not found: %s\n' "$ROOT" >&2
    exit 1
}
ROOT="$(cd "$ROOT" && pwd -P)"
if [ "$ROOT" = "/" ]; then
    ROOT_PREFIX=""
else
    ROOT_PREFIX="$ROOT"
fi

say() { printf '[staging] %s\n' "$*" >&2; }
die() {
    printf '[staging] ERROR: %s\n' "$*" >&2
    exit 1
}

tmp_host() {
    printf '%s/tmp\n' "$ROOT_PREFIX"
}

# --------------------------------- prepare ---------------------------------

do_prepare() {
    local tmp owner mode stage stale

    tmp="$(tmp_host)"
    if [ -L "$tmp" ]; then
        die "/tmp is a symlink; refusing to use it for staging"
    fi
    if [ -d "$tmp" ]; then
        mode="$(stat -c '%a' "$tmp" 2>/dev/null || true)"
        [ "$mode" = "1777" ] ||
            die "existing /tmp mode is ${mode:-unknown}, expected 1777; refusing to change it"
        if [ "$(id -u)" -eq 0 ]; then
            owner="$(stat -c '%u:%g' "$tmp" 2>/dev/null || true)"
            [ "$owner" = "0:0" ] ||
                die "existing /tmp owner is ${owner:-unknown}, expected 0:0"
        fi
    elif [ -e "$tmp" ]; then
        die "existing /tmp is not a directory"
    else
        if [ "$(id -u)" -eq 0 ]; then
            install -d -m 1777 -o 0 -g 0 -- "$tmp" ||
                die "failed to create /tmp with mode 1777"
        else
            install -d -m 1777 -- "$tmp" ||
                die "failed to create /tmp with mode 1777"
        fi
        say "created missing /tmp with mode 1777"
    fi

    # Remove stale stage 27 private entries from an interrupted run. The ADB
    # recovery guard (unoq-adb-guard) is deliberately preserved so the
    # installer can restore Arduino's ADB state before creating a new backup.
    while IFS= read -r stale; do
        [ -n "$stale" ] || continue
        if [ -L "$stale" ] || [ -e "$stale" ]; then
            rm -rf -- "$stale" || die "failed to remove stale staging entry: $stale"
            say "removed stale staging entry: ${stale##*/}"
        fi
    done < <(find "$tmp" -mindepth 1 -maxdepth 1 \
        \( -name 'unoq-launcher.*' -o -name 'unoq-launcher-*' -o -name 'unoq-applaunch*' \) \
        -print 2>/dev/null | sort)

    stage="$(mktemp -d "$tmp/unoq-launcher.XXXXXXXX")" ||
        die "failed to create private staging directory under /tmp"
    chmod 0700 "$stage" || die "failed to set staging directory mode 0700"
    mode="$(stat -c '%a' "$stage" 2>/dev/null || true)"
    [ "$mode" = "700" ] || die "staging directory mode is $mode, expected 700"
    printf '%s\n' "$stage"
}

# --------------------------------- cleanup ---------------------------------

do_cleanup() {
    local tmp rest base
    [ -n "$DIR" ] || die "--dir is required for cleanup"
    tmp="$(tmp_host)"
    if [ -L "$tmp" ]; then
        die "/tmp is a symlink; refusing to clean staging under it"
    fi
    [ -d "$tmp" ] || die "missing /tmp: $tmp"
    case "$DIR" in
        "$tmp"/unoq-launcher.*) ;;
        *) die "refusing to remove path outside $tmp/unoq-launcher.*: $DIR" ;;
    esac
    # Only a direct child of ROOT/tmp with a single path component is
    # removable. Reject any "/" or "."/".." component so --dir
    # .../unoq-launcher.x/../../etc cannot traverse outside /tmp.
    rest="${DIR#"$tmp"/}"
    case "$rest" in
        '' | */* | . | ..)
            die "refusing to remove a non-direct child of $tmp: $DIR"
            ;;
        unoq-launcher.?*) ;;
        *) die "refusing to remove unexpected staging name: $rest" ;;
    esac
    base="$rest"
    if [ -L "$DIR" ]; then
        die "refusing to remove symlinked staging path: $DIR"
    fi
    if [ ! -e "$DIR" ]; then
        return 0
    fi
    [ -d "$DIR" ] || die "staging path is not a directory: $DIR"
    rm -rf -- "$DIR" || die "failed to remove staging directory: $DIR"
    [ ! -e "$DIR" ] || die "staging directory still exists: $DIR"
    say "removed private staging directory: $base"
}

# ---------------------------------- check ----------------------------------

VFAILURES=0
vok() { printf 'ok\t%s\n' "$*"; }
vfail() {
    VFAILURES=$((VFAILURES + 1))
    printf 'fail\t%s\n' "$*"
}

do_check() {
    local tmp owner mode entries f

    tmp="$(tmp_host)"
    if [ -L "$tmp" ]; then
        vfail "/tmp is a symlink"
        return 1
    elif [ ! -d "$tmp" ]; then
        vfail "missing directory: /tmp"
        return 1
    fi
    owner="$(stat -c '%u:%g' "$tmp" 2>/dev/null || true)"
    mode="$(stat -c '%a' "$tmp" 2>/dev/null || true)"
    if [ "$owner" = "0:0" ]; then
        vok "/tmp owned by 0:0"
    else
        vfail "/tmp owner is ${owner:-unknown}, expected 0:0"
    fi
    if [ "$mode" = "1777" ]; then
        vok "/tmp mode 1777 (sticky bit preserved)"
    else
        vfail "/tmp mode is ${mode:-unknown}, expected 1777"
    fi

    entries="$(find "$tmp" -mindepth 1 -maxdepth 1 \
        \( -name 'unoq-launcher*' -o -name 'unoq-applaunch*' -o -name 'unoq-adb-guard' \) \
        -printf '%f\n' 2>/dev/null | sort || true)"
    if [ -z "$entries" ]; then
        vok "no stage 27 temporary files left in /tmp"
    else
        while IFS= read -r f; do
            [ -n "$f" ] || continue
            vfail "stage 27 temporary file left in /tmp: $f"
        done <<<"$entries"
    fi

    [ "$VFAILURES" -eq 0 ]
}

case "$MODE" in
    prepare) do_prepare ;;
    cleanup) do_cleanup ;;
    check | verify) do_check ;;
esac
