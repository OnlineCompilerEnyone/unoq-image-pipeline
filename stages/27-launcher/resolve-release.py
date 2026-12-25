#!/usr/bin/env python3
"""Select an app's m5stack1 arm64 deb from a GitHub releases API response.

Usage: resolve-release.py RELEASES_JSON ASSET_PREFIX

The host queries /repos/<owner>/<name>/releases/latest. Only the single
release designated by GitHub is eligible, even if an older release has a
matching package. Output is one tab-separated line:

    asset_name  browser_download_url  sha256-or-dash  tag_name

GitHub's asset SHA256 digest is used when the API provides one; otherwise the
SHA256 column is `-` and the host records the digest of the downloaded file.
"""

import argparse
import json
import re
import sys

ASSET_SUFFIX = "_m5stack1_arm64.deb"
SHA256_RE = re.compile(r"^[0-9a-f]{64}$")


def fail(message: str) -> int:
    print(f"resolve-release: {message}", file=sys.stderr)
    return 2


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("release_json")
    parser.add_argument("asset_prefix")
    args = parser.parse_args()

    try:
        with open(args.release_json, encoding="utf-8") as stream:
            data = json.load(stream)
    except (OSError, json.JSONDecodeError) as exc:
        return fail(f"cannot read releases JSON {args.release_json}: {exc}")

    if not isinstance(data, dict) or data.get("draft") or data.get("prerelease"):
        return fail("expected one published, stable release from GitHub Latest")
    release = data
    if not isinstance(release.get("assets"), list):
        return fail("missing GitHub release assets")
    assets = [
        asset
        for asset in release["assets"]
        if isinstance(asset, dict)
        and str(asset.get("name", "")).startswith(args.asset_prefix)
        and str(asset.get("name", "")).endswith(ASSET_SUFFIX)
    ]
    if not assets:
        return fail(f"latest release has no asset matching {args.asset_prefix}*{ASSET_SUFFIX}")
    if len(assets) > 1:
        names = ", ".join(sorted(str(asset.get("name", "")) for asset in assets))
        return fail(
            f"release {release.get('tag_name', '?')} has multiple assets matching "
            f"{args.asset_prefix}{ASSET_SUFFIX}: {names}"
        )
    asset = assets[0]
    name = str(asset.get("name", ""))
    url = str(asset.get("browser_download_url", ""))
    if not name.endswith(".deb") or not url.startswith("https://github.com/") or not url.endswith(".deb"):
        return fail(f"release {release.get('tag_name', '?')} has an invalid deb asset: {name!r} {url!r}")
    digest = str(asset.get("digest") or "")
    sha256 = ""
    if digest:
        if not digest.lower().startswith("sha256:"):
            return fail(f"unsupported GitHub digest for {name}: {digest}")
        sha256 = digest.split(":", 1)[1].lower()
        if not SHA256_RE.fullmatch(sha256):
            return fail(f"malformed GitHub sha256 digest for {name}: {digest}")
    print("\t".join((name, url, sha256 or "-", str(release.get("tag_name") or ""))))
    return 0


if __name__ == "__main__":
    sys.exit(main())
