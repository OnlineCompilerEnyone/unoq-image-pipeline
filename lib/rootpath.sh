#!/usr/bin/env bash
# Path helpers for scripts that operate on a root filesystem tree (ROOT=/
# inside the chroot, a loop mount, or a fixture directory). Sourced.

# root_resolve_path ROOT GUEST_PATH [MAX_HOPS]
# Resolve GUEST_PATH inside ROOT, following symlinks only within ROOT and
# never dereferencing an absolute symlink against the host root. Prints the
# canonical guest-absolute path. Returns 1 for a relative input, a symlink
# loop, an escape above the guest root, or a non-directory parent component.
root_resolve_path() {
    local root="$1" guest="$2" max="${3:-40}"
    local -a pending=() out=() parts=()
    local comp host target part hops=0

    case "$guest" in
        /*) ;;
        *) return 1 ;;
    esac

    IFS='/' read -r -a parts <<<"$guest"
    pending=("${parts[@]}")

    while [ "${#pending[@]}" -gt 0 ]; do
        comp="${pending[0]}"
        pending=("${pending[@]:1}")
        if [ -z "$comp" ] || [ "$comp" = "." ]; then
            continue
        fi
        if [ "$comp" = ".." ]; then
            [ "${#out[@]}" -gt 0 ] || return 1
            out=("${out[@]:0:${#out[@]}-1}")
            continue
        fi
        out+=("$comp")
        host="$root"
        for part in "${out[@]}"; do
            host="$host/$part"
        done
        if [ -L "$host" ]; then
            hops=$((hops + 1))
            [ "$hops" -le "$max" ] || return 1
            target="$(readlink "$host")" || return 1
            [ -n "$target" ] || return 1
            if [ "${target#/}" != "$target" ]; then
                out=()
                IFS='/' read -r -a parts <<<"$target"
            else
                out=("${out[@]:0:${#out[@]}-1}")
                IFS='/' read -r -a parts <<<"$target"
            fi
            pending=("${parts[@]}" "${pending[@]}")
            continue
        fi
        if [ ! -e "$host" ] && [ ! -d "$host" ]; then
            # The remaining components cannot resolve to an existing symlink;
            # keep them lexically so callers can compare path prefixes.
            for comp in "${pending[@]}"; do
                if [ -z "$comp" ] || [ "$comp" = "." ]; then
                    continue
                fi
                if [ "$comp" = ".." ]; then
                    [ "${#out[@]}" -gt 0 ] || return 1
                    out=("${out[@]:0:${#out[@]}-1}")
                else
                    out+=("$comp")
                fi
            done
            pending=()
            break
        fi
        if [ "${#pending[@]}" -gt 0 ] && [ ! -d "$host" ]; then
            return 1
        fi
    done

    if [ "${#out[@]}" -eq 0 ]; then
        printf '/\n'
    else
        printf '/%s\n' "$(IFS=/; printf '%s' "${out[*]}")"
    fi
}

# root_path_under PARENT CHILD
# Return 0 when CHILD is equal to or below PARENT (both guest-absolute,
# canonical paths). Return 1 otherwise.
root_path_under() {
    local parent="$1" child="$2"
    [ "$parent" = "/" ] && return 0
    case "$child" in
        "$parent" | "$parent"/*) return 0 ;;
        *) return 1 ;;
    esac
}

# root_lexical_target LINK_GUEST TARGET
# Resolve TARGET relative to the directory of LINK_GUEST without following
# symlinks and print a normalized guest-absolute path. Absolute TARGET values
# are guest-absolute; '..' components above '/' are ignored.
root_lexical_target() {
    local link="$1" target="$2"
    local dir combined part
    local -a out=() parts=()
    if [ "${target#/}" != "$target" ]; then
        combined="$target"
    else
        dir="${link%/*}"
        [ -n "$dir" ] || dir="/"
        combined="$dir/$target"
    fi
    IFS='/' read -r -a parts <<<"$combined"
    for part in "${parts[@]}"; do
        case "$part" in
            '' | .) continue ;;
            ..)
                if [ "${#out[@]}" -gt 0 ]; then
                    out=("${out[@]:0:${#out[@]}-1}")
                fi
                ;;
            *) out+=("$part") ;;
        esac
    done
    if [ "${#out[@]}" -eq 0 ]; then
        printf '/\n'
    else
        printf '/%s\n' "$(IFS=/; printf '%s' "${out[*]}")"
    fi
}
