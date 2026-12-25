#!/usr/bin/env bash
#
# Static checks that do not need root, KVM or the upstream image.
#
set -euo pipefail

cd "$(dirname "$0")/.."

mapfile -t shell_files < <(
    find . -path ./.git -prune -o -type f -name '*.sh' -print | sort
)

for file in "${shell_files[@]}"; do
    bash -n "$file"
done

python3 -m py_compile lib/parse_release.py stages/27-launcher/resolve-release.py
echo "python: ok"

if command -v shellcheck >/dev/null 2>&1; then
    shellcheck -x -S error "${shell_files[@]}"
    echo "shellcheck: ok"
else
    echo "shellcheck: not installed, skipped" >&2
fi

for file in build.sh stages/*/*.sh tests/*.sh; do
    [ -x "$file" ] || {
        echo "not executable: $file" >&2
        exit 1
    }
done
echo "exec bits: ok"

echo "==> stage 27 fixture tests"
./tests/fixtures.sh

echo "==> stage 28 devcfg fixture tests"
./tests/devcfg-fixtures.sh
