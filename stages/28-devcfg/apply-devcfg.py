#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 M5Stack Technology CO LTD
# SPDX-License-Identifier: MIT
"""Install/verify the CardputerQ SE0-SPI devcfg programming payload.

The stock Arduino UNO Q image programs SE0 (QUP0) from the stock
``flash/devcfg.mbn`` (I2C); the CardputerQ driver stack needs SE0 in SPI
mode.  The QUP firmware is signed, so the supported fix is Arduino's
``devcfg_SPI.mbn``: place it under ``flash/`` and point the ``devcfg_a`` and
``devcfg_b`` entries of the flash-programming XML at it, leaving the stock
``devcfg.mbn`` in place for the stock boot path.

``apply`` copies the pinned asset and rewrites the ``filename`` attributes of
the ``rawprogram*.xml`` entries labelled ``devcfg_a``/``devcfg_b``.  Nothing
else in the XML is changed, so the other partitions keep their original
program-command/timing attributes.  ``verify`` emits TSV (``ok|fail<TAB>msg``)
for the pipeline verifier and exits non-zero on failure.
"""

from __future__ import annotations

import argparse
import hashlib
import os
import re
import sys
from pathlib import Path

SPI_FILENAME = "devcfg_SPI.mbn"
STOCK_FILENAME = "devcfg.mbn"
LABELS = ("devcfg_a", "devcfg_b")
PROGRAM_RE = re.compile(r"^\s*<program\b")
FILENAME_RE = re.compile(r'\bfilename="[^"]*"')
LABEL_RE = {
    label: re.compile(r'\blabel="' + re.escape(label) + r'"')
    for label in LABELS
}


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as fh:
        for chunk in iter(lambda: fh.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def rawprogram_files(flash_dir: Path) -> list[Path]:
    return sorted(flash_dir.glob("rawprogram*.xml"))


def patch_xml_bytes(data: bytes, name: str) -> tuple[bytes, dict[str, int]]:
    """Rewrite devcfg_a/devcfg_b filenames in one rawprogram XML document."""
    text = data.decode("utf-8")
    lines = text.splitlines(keepends=True)
    counts = {label: 0 for label in LABELS}
    out: list[str] = []
    for line in lines:
        matched = [label for label in LABELS if LABEL_RE[label].search(line)]
        for label in matched:
            counts[label] += 1
            if not PROGRAM_RE.match(line):
                raise ValueError(f"{name}: label {label} is not on a <program> element")
            replacement = f'filename="{SPI_FILENAME}"'
            new_line, n = FILENAME_RE.subn(replacement, line, count=1)
            if n != 1:
                raise ValueError(f"{name}: {label} entry has no filename attribute")
            line = new_line
        out.append(line)
    return "".join(out).encode("utf-8"), counts


def scan_flash(flash_dir: Path) -> tuple[dict[str, dict[str, int]], list[str]]:
    """Return per-file devcfg label counts and structural errors."""
    errors: list[str] = []
    files = rawprogram_files(flash_dir)
    if not files:
        errors.append(f"no rawprogram*.xml in {flash_dir}")
        return {}, errors
    per_file: dict[str, dict[str, int]] = {}
    for path in files:
        try:
            data = path.read_bytes()
        except OSError as exc:
            errors.append(f"cannot read {path}: {exc}")
            continue
        name = path.name
        counts = {label: 0 for label in LABELS}
        for lineno, line in enumerate(data.decode("utf-8").splitlines(), 1):
            matched = [label for label in LABELS if LABEL_RE[label].search(line)]
            if not matched:
                continue
            counts.update({label: counts[label] + 1 for label in matched})
            if not PROGRAM_RE.match(line):
                errors.append(f"{name}:{lineno}: devcfg label on a non-<program> line")
            for label in matched:
                m = FILENAME_RE.search(line)
                if not m:
                    errors.append(f"{name}:{lineno}: {label} entry has no filename attribute")
        per_file[name] = counts
    return per_file, errors


def mapping_is_spi(flash_dir: Path) -> tuple[list[str], list[str]]:
    """Return (ok_messages, fail_messages) for devcfg_a/b filename mappings."""
    oks: list[str] = []
    fails: list[str] = []
    found = {label: 0 for label in LABELS}
    files_with_devcfg = 0
    for path in rawprogram_files(flash_dir):
        try:
            lines = path.read_bytes().decode("utf-8").splitlines()
        except OSError as exc:
            fails.append(f"cannot read {path.name}: {exc}")
            continue
        per_file = {label: 0 for label in LABELS}
        for line in lines:
            for label in LABELS:
                if not LABEL_RE[label].search(line):
                    continue
                found[label] += 1
                per_file[label] += 1
                m = FILENAME_RE.search(line)
                value = m.group(0).split("=", 1)[1].strip('"') if m else "<missing>"
                if value == SPI_FILENAME:
                    oks.append(f"{path.name} maps {label} -> {SPI_FILENAME}")
                else:
                    fails.append(
                        f"{path.name} maps {label} -> {value}, expected {SPI_FILENAME}"
                    )
        if any(per_file.values()):
            files_with_devcfg += 1
            for label in LABELS:
                if per_file[label] == 0:
                    fails.append(f"{path.name}: {label} must appear once (found 0)")
                elif per_file[label] > 1:
                    fails.append(
                        f"{path.name}: {label} must appear once (found {per_file[label]})"
                    )
    if files_with_devcfg == 0:
        fails.append("no rawprogram*.xml contains devcfg_a/devcfg_b")
    for label in LABELS:
        if found[label] == 0:
            fails.append(f"no {label} entry found in rawprogram*.xml")
    return oks, fails


def write_atomic(path: Path, data: bytes, mode: int | None = None) -> None:
    tmp = path.with_name(f".{path.name}.tmp.{os.getpid()}")
    try:
        tmp.write_bytes(data)
        if mode is not None:
            os.chmod(tmp, mode)
        os.replace(tmp, path)
    finally:
        try:
            tmp.unlink()
        except FileNotFoundError:
            pass


def cmd_apply(args: argparse.Namespace) -> int:
    flash_dir = Path(args.flash_dir)
    asset = Path(args.asset)
    if not flash_dir.is_dir():
        print(f"[devcfg] ERROR: flash directory not found: {flash_dir}", file=sys.stderr)
        return 1
    if not asset.is_file():
        print(f"[devcfg] ERROR: asset not found: {asset}", file=sys.stderr)
        return 1
    actual = sha256_file(asset)
    if actual != args.expected_sha256:
        print(
            f"[devcfg] ERROR: {asset} sha256 {actual} != pinned {args.expected_sha256}",
            file=sys.stderr,
        )
        return 1

    per_file, errors = scan_flash(flash_dir)
    if errors:
        for err in errors:
            print(f"[devcfg] ERROR: {err}", file=sys.stderr)
        return 1
    files_with_devcfg = 0
    for name, counts in per_file.items():
        if not any(counts.values()):
            continue
        files_with_devcfg += 1
        for label in LABELS:
            if counts.get(label, 0) != 1:
                print(
                    f"[devcfg] ERROR: {name}: {label} must appear once "
                    f"(found {counts.get(label, 0)})",
                    file=sys.stderr,
                )
                return 1
    if files_with_devcfg == 0:
        print(
            "[devcfg] ERROR: no rawprogram*.xml contains devcfg_a/devcfg_b",
            file=sys.stderr,
        )
        return 1

    patched: list[str] = []
    for path in rawprogram_files(flash_dir):
        counts = per_file.get(path.name, {})
        if not any(counts.values()):
            continue
        try:
            original = path.read_bytes()
            patched_data, _ = patch_xml_bytes(original, path.name)
            mode = path.stat().st_mode & 0o777
            write_atomic(path, patched_data, mode)
            patched.append(path.name)
        except (OSError, UnicodeError, ValueError) as exc:
            print(f"[devcfg] ERROR: {path.name}: {exc}", file=sys.stderr)
            return 1

    dest = flash_dir / SPI_FILENAME
    try:
        write_atomic(dest, asset.read_bytes(), 0o644)
    except OSError as exc:
        print(f"[devcfg] ERROR: failed to install {dest}: {exc}", file=sys.stderr)
        return 1

    print(
        f"[devcfg] Installed flash/{SPI_FILENAME} (sha256 {actual}) and mapped "
        f"devcfg_a/devcfg_b in {', '.join(patched)}",
        file=sys.stderr,
    )
    return 0


def cmd_verify(args: argparse.Namespace) -> int:
    flash_dir = Path(args.flash_dir)
    oks: list[str] = []
    fails: list[str] = []
    if not flash_dir.is_dir():
        fails.append(f"missing flash directory: {flash_dir}")
    else:
        spi = flash_dir / SPI_FILENAME
        if not spi.is_file():
            fails.append(f"missing flash/{SPI_FILENAME}")
        else:
            actual = sha256_file(spi)
            if actual == args.expected_sha256:
                oks.append(
                    f"flash/{SPI_FILENAME} sha256 matches pinned {args.expected_sha256}"
                )
            else:
                fails.append(
                    f"flash/{SPI_FILENAME} sha256 {actual} != pinned {args.expected_sha256}"
                )

        _per_file, errors = scan_flash(flash_dir)
        fails.extend(errors)
        mapping_oks, mapping_fails = mapping_is_spi(flash_dir)
        oks.extend(mapping_oks)
        fails.extend(mapping_fails)

        stock = flash_dir / STOCK_FILENAME
        if stock.is_file():
            stock_sha = sha256_file(stock)
            if stock_sha == args.expected_sha256:
                fails.append(
                    f"stock flash/{STOCK_FILENAME} was replaced by the SPI payload"
                )
            else:
                oks.append(
                    f"stock flash/{STOCK_FILENAME} preserved (sha256 {stock_sha})"
                )
        else:
            fails.append(f"missing stock flash/{STOCK_FILENAME}")

    for msg in oks:
        print(f"ok\t{msg}")
    for msg in fails:
        print(f"fail\t{msg}")
    return 1 if fails else 0


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)

    apply_p = sub.add_parser("apply", help="install and map the SPI devcfg payload")
    apply_p.add_argument("--flash-dir", required=True)
    apply_p.add_argument("--asset", required=True)
    apply_p.add_argument("--expected-sha256", required=True)
    apply_p.set_defaults(func=cmd_apply)

    verify_p = sub.add_parser("verify", help="verify the SPI devcfg payload mapping")
    verify_p.add_argument("--flash-dir", required=True)
    verify_p.add_argument("--expected-sha256", required=True)
    verify_p.set_defaults(func=cmd_verify)
    return parser


def main(argv: list[str] | None = None) -> int:
    args = build_parser().parse_args(argv)
    return args.func(args)


if __name__ == "__main__":
    raise SystemExit(main())
