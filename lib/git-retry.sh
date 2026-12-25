#!/usr/bin/env bash
# Retry Git network operations on hosted runners, retaining the final status.
git_retry() {
    local delay
    for delay in 5 15 45; do
        if git "$@"; then
            return 0
        fi
        printf 'Git operation failed, retrying in %ss\n' "$delay" >&2
        sleep "$delay"
    done
    git "$@"
}
