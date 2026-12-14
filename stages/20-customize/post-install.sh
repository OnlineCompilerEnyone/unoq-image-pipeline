#!/usr/bin/env bash
#
# Runs inside the image chroot as root, after apt packages and the files/
# overlay have been applied. Keep it idempotent.
#
set -euo pipefail

# Examples:
# systemctl enable myapp.service
# systemctl disable some-default.service
# update-ca-certificates

echo "post-install: no image-specific steps configured"
