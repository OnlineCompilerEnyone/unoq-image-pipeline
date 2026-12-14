#!/usr/bin/env python3
"""Select one release from Arduino's debian-im info.json.

Prints shell assignments (KEY=value) that can be eval'd by the caller.
"""

import argparse
import json
import shlex
import sys


def fail(message: str) -> "NoReturn":
    print(f"parse_release: {message}", file=sys.stderr)
    raise SystemExit(1)


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--index", required=True, help="path to a local info.json")
    parser.add_argument("--board", required=True, help='exact board name, e.g. "UNO Q"')
    parser.add_argument(
        "--version",
        default="",
        help="exact version to select; empty means newest release for the board",
    )
    args = parser.parse_args()

    with open(args.index, encoding="utf-8") as fh:
        data = json.load(fh)

    releases = [
        release
        for release in data.get("releases", [])
        if release.get("board") == args.board
    ]
    if not releases:
        fail(f"no releases found for board {args.board!r}")

    if args.version:
        matches = [r for r in releases if r.get("version") == args.version]
        if not matches:
            available = ", ".join(sorted({r.get("version", "?") for r in releases}))
            fail(f"version {args.version!r} not found for {args.board!r}; available: {available}")
        if len(matches) > 1:
            fail(f"version {args.version!r} is ambiguous for {args.board!r}")
        release = matches[0]
    else:
        # Version strings look like YYYYMMDD-NNN, so lexicographic order is
        # chronological order. Sort explicitly instead of trusting array order.
        release = max(releases, key=lambda r: str(r.get("version", "")))

    required = ("version", "url", "sha256")
    for key in required:
        if not release.get(key):
            fail(f"selected release is missing {key!r}")

    for key in ("version", "url", "sha256", "kernel", "os", "board"):
        print(f"{key.upper()}={shlex.quote(str(release.get(key, '')))}")


if __name__ == "__main__":
    main()
