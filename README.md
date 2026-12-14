# unoq-image-pipeline

A small, pi-gen-inspired **staged pipeline** that derives a product image from
Arduino's official UNO Q Debian image:

```
info.json → download + verify → unpack → chroot customize → clean → repack → publish
```

It does **not** rebuild the distro from source. The UNO Q boot chain
(ABL/U-Boot/firehose/QDL) and Arduino user space are vendor-owned, so this
pipeline keeps the official boot chain and partition layout and only replaces
the ext4 root filesystem.

> Status: the full pipeline has been run end-to-end on a GitHub-hosted
> Ubuntu 26.04 runner (see the Actions tab). A local build still needs
> ~30 GiB free, sudo for loop mounts, and arm64 binfmt.

## Why not pi-gen or debos?

- **pi-gen** builds Raspberry Pi OS from `debootstrap` and is tied to the RPi
  boot chain. It has no "import a prebuilt image" stage.
- **debos** can build Debian root filesystems from recipes, but reproducing
  Arduino's exact vendor image (firmware, `arduino-app-cli`, App Lab behavior)
  is a separate, much larger project.
- This pipeline is deliberately the smallest thing that keeps vendor behavior:
  mount the official rootfs, add your content, clean, repack.

It uses libguestfs-friendly invariants (keep the ext4 UUID, don't touch the
boot chain) but does not require libguestfs for package installation. The
chroot installs arm64 packages with `qemu-user` binfmt, which libguestfs
cannot do on an x86_64 host.

## Layout

```
build.sh                     stage orchestrator (--list, --plan, --only, --from)
config/build.conf            upstream pin, product name, zstd level
lib/common.sh                logging, state loading, sudo helper
lib/parse_release.py         select one release from info.json
stages/
  00-fetch/                  download + sha256 verify
  10-extract/                unpack tar, locate disk-sdcard.img2 (ext4)
  20-customize/              mount + chroot + apt + overlay + post-install
    files/                   files copied into the image
    packages.list            apt packages
    post-install.sh          runs inside the chroot
  30-clean/                  logs, machine-id, SSH host keys, fsck
  40-repack/                 rebuild tar.zst in the upstream layout
  50-publish/                info.json + SHA256SUMS
tests/lint.sh                bash -n, py_compile, shellcheck, exec bits
tests/verify-image.sh        checksum, layout, e2fsck, info.json
```

Each stage reads the previous stage's state from `work/*.env`, so you can
rerun a single stage:

```bash
./build.sh --only 30-clean
./build.sh --from 40-repack
```

## Requirements

A Debian/Ubuntu build host (x86_64 is fine) with:

```bash
sudo apt install qemu-user-static binfmt-support zstd e2fsprogs curl python3
```

- ~30 GiB free disk (2.8 GB archive + 9.8 GB extracted rootfs + output).
- `sudo` for `mount`, `chroot`, `e2fsck`.
- arm64 binfmt registered on x86_64 hosts:

```bash
ls /proc/sys/fs/binfmt_misc/qemu-aarch64
```

If it is missing, install `qemu-user-static` and `binfmt-support`, or run a
privileged binfmt installer.

## Quick start

```bash
# 1. Check which release the config resolves to (no download)
./build.sh --plan

# 2. Full pipeline
./build.sh

# 3. Verify the artifact
./tests/verify-image.sh

# Output
ls -lh dist/
#   unoq-product-20261109-806.tar.zst
#   unoq-product-20261109-806.tar.zst.sha256
#   info.json
#   SHA256SUMS
```

## Configuration

Edit `config/build.conf`:

| Variable | Meaning |
|---|---|
| `BOARD` | exact `board` string in info.json (`UNO Q`) |
| `UPSTREAM_VERSION` | pinned version; empty = newest release |
| `UPSTREAM_SHA256` | pinned sha256; must match info.json |
| `ROOTFS_PARTITION` | `disk-sdcard.img2` |
| `PRODUCT_NAME` | output file prefix |
| `ZSTD_LEVEL` | 1–19 |
| `APT_INSTALL_OPTS` | extra `apt-get install` flags |
| `ZEROFREE` | `yes` to zero free blocks (slow) |
| `MIN_FREE_GB` | free-space guard |
| `PUBLIC_BASE_URL` | URL prefix written into `info.json` |

### Upstream version gotcha

As of 2026-11-23, `info.json` has:

- `latest` = `20260528-558` (kernel 7.0.0)
- newest entry in `releases` = `20261109-806` (kernel 7.2.11, plus VENTUNO Q)

This repo pins `20261109-806` and checks the sha256. If you prefer the
officially promoted `latest`, change both fields. Do not let the pipeline
silently follow `latest`: it can lag the `releases` array.

## Customization

1. **Packages** — add one per line to
   [stages/20-customize/packages.list](stages/20-customize/packages.list).
2. **Files** — put them under
   [stages/20-customize/files/](stages/20-customize/files/); they are copied
   over `/` with ownership and xattrs preserved.
3. **First-boot / services** — add commands to
   [stages/20-customize/post-install.sh](stages/20-customize/post-install.sh),
   which runs as root inside the image chroot.

Avoid `apt-get upgrade` here: the official image is a vendor-tested package
set. Install only what you need.

## Output and artifact

Every build writes to `dist/`:

```
dist/unoq-product-20261109-806.tar.zst
dist/unoq-product-20261109-806.tar.zst.sha256
dist/info.json
dist/SHA256SUMS
```

The standard CI output is the `unoq-image` Actions artifact. It contains the
whole `dist/` directory (the 2.5 GB image plus metadata), uses
`compression-level: 0` because the image is already zstd-compressed, and is
kept for 30 days. Download it with:

```bash
gh run download <run-id> -n unoq-image
```

Actions artifacts are limited to 10 GiB each; the current image is well below
that. GitHub Release assets are limited to 2 GiB per file, so publishing the
image as a release asset requires splitting it (see `docs/design.md`).

The tar layout is unchanged, so the result can be flashed with Arduino's tool:

```bash
arduino-flasher-cli flash dist/unoq-product-20261109-806.tar.zst
```

To let the flasher discover your own index while serving `dist/` over HTTP:

```bash
python3 -m http.server 8000 -d dist &
ARDUINO_FLASHER_ADDITIONAL_URLS=http://127.0.0.1:8000/info.json \
    arduino-flasher-cli list
```

## CI

- `.github/workflows/ci.yml` runs lint and `--plan` on GitHub-hosted runners.
  Its optional build job is gated behind `FULL_BUILD=true` and a self-hosted
  runner.
- `.github/workflows/full-build.yml` runs the whole pipeline on a
  GitHub-hosted runner (manual dispatch, or push to `test/full-build`) and
  uploads `dist/` as the `unoq-image` artifact.
- The upstream 2.8 GB archive is cached with `actions/cache`, keyed by
  `config/build.conf` (which pins version and sha256).

## Repository

<https://github.com/OnlineCompilerEnyone/unoq-image-pipeline>

## Safety and legal notes

- Verify the upstream sha256, and keep your own pinned copy of it in
  `config/build.conf`. `info.json` alone is not a signature.
- The pipeline resets `/etc/machine-id` and SSH host keys and installs a
  first-boot `ssh-keygen -A` unit. Test SSH after flashing.
- Redistributing Arduino firmware, kernel binaries and the "Arduino" name may
  be subject to licenses/trademarks; review before publishing.
- The pipeline does not regenerate U-Boot `boot.img` or DTB. If you change the
  kernel/initramfs/DTB, you must update the boot chain yourself.
