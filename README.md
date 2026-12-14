# unoq-image-pipeline

A small, pi-gen-inspired **staged pipeline** that derives a product image from
Arduino's official UNO Q Debian image:

```
info.json → download + verify → unpack → customize → driver build → clean → repack → publish
```

It does **not** rebuild the distro from source. The UNO Q boot chain
(ABL/U-Boot/firehose/QDL) and Arduino user space are vendor-owned, so this
pipeline keeps the official boot chain and partition layout and only replaces
the ext4 root filesystem.

> Status: the full pipeline, including the CardputerZeroQ driver stage, runs
> on a GitHub-hosted Ubuntu 26.04 runner (see the Actions tab). Builds are
> only run there, never on a developer machine: a build needs ~30 GiB free,
> sudo for loop mounts, arm64 binfmt, and network access for the upstream
> download, the driver fetch and `apt-get` in the chroot.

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
config/build.conf            upstream + driver pins, product name, zstd level
lib/common.sh                logging, state loading, sudo helper
lib/chroot.sh                loop-mount + chroot helpers (setup, teardown, run)
lib/parse_release.py         select one release from info.json
stages/
  00-fetch/                  download + sha256 verify
  10-extract/                unpack tar, locate disk-sdcard.img2 (ext4)
  20-customize/              mount + chroot + apt + overlay + post-install
    files/                   files copied into the image
    packages.list            apt packages
    post-install.sh          runs inside the chroot
  25-cardputerzeroq/         build + install CardputerZeroQ drivers (arm64 chroot)
    run.sh                   fetch pinned source, mount rootfs, run chroot build
    build-in-chroot.sh       apt build deps, build modules, install, depmod, purge
  30-clean/                  logs, machine-id, SSH host keys, fsck
  40-repack/                 rebuild tar.zst in the upstream layout
  50-publish/                info.json + SHA256SUMS
tests/lint.sh                bash -n, py_compile, shellcheck, exec bits
tests/verify-image.sh        checksum, layout, e2fsck, info.json
tests/verify-driver.sh       modules, vermagic, DTBOs, udev, audio, deps, buildinfo
tests/size-report.sh         rootfs size + driver inventory (CI, root)
```

Each stage reads the previous stage's state from `work/*.env`, so you can
rerun a single stage:

```bash
./build.sh --only 30-clean
./build.sh --from 40-repack
./build.sh --only 25-cardputerzeroq
```

## Requirements

Builds run on GitHub-hosted runners (see [CI](#ci)); the workflow sets these
up. The runner (x86_64 Debian/Ubuntu) needs:

```bash
sudo apt install qemu-user-binfmt zstd e2fsprogs curl python3
```

- ~30 GiB free disk (2.8 GB archive + 9.8 GB extracted rootfs + output).
- `sudo` for `mount`, `chroot`, `e2fsck`.
- Network access for the upstream download, the pinned driver fetch on the
  host, and `apt-get` inside the arm64 chroot (packages and kernel headers).
- arm64 binfmt registered on x86_64 hosts:

```bash
ls /proc/sys/fs/binfmt_misc/qemu-aarch64
```

If it is missing, install `qemu-user-binfmt` (on Ubuntu 26.04;
`qemu-user-static` is only a virtual package there), or run a privileged
binfmt installer.

## Quick start

Builds run only on GitHub-hosted runners: push to `test/full-build` or
manually dispatch `.github/workflows/full-build.yml`. Do not run
`./build.sh` on a developer machine.

```bash
# 1. Check which release the config resolves to (no download)
./build.sh --plan

# 2. Run the full pipeline on GitHub: push to test/full-build or dispatch
#    .github/workflows/full-build.yml from the Actions tab

# 3. After downloading the unoq-image artifact, verify it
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
| `CPQ_ENABLE` | `yes` to build and install the CardputerZeroQ drivers; `no` skips stage 25 |
| `CPQ_REPO_URL` | driver source repository (`m5stack-linux-dtoverlays`) |
| `CPQ_REF` | pinned driver commit in `CPQ_REPO_URL` (pin a full commit) |
| `CPQ_KVERS` | kernels to build for; empty = boot kernel from `info.json`; comma/space separated, must include the boot kernel |
| `CPQ_KEEP_BUILD_DEPS` | `no` (default) purges the stage-added build packages (except runtime `kmod`); `yes` keeps everything for on-device rebuilds |
| `CPQ_BUILD_PACKAGES` | extra space-separated apt packages for the driver build; purged unless `CPQ_KEEP_BUILD_DEPS=yes` |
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
4. **CardputerZeroQ drivers** — configure the pinned driver stack with the
   `CPQ_*` variables; stage
   [25-cardputerzeroq](stages/25-cardputerzeroq/run.sh) builds and installs
   it. See below.

Avoid `apt-get upgrade` here: the official image is a vendor-tested package
set. Install only what you need.

### CardputerZeroQ drivers

Stage [25-cardputerzeroq](stages/25-cardputerzeroq/run.sh) runs between
customization and cleanup. It sparse-fetches the pinned
`m5stack-linux-dtoverlays` branch `cpQ` commit (`CPQ_REF`, currently
`50271c60eb4bc5222e6f5b09a6b872c711d5403c`; only `modules/CardputerZeroQ`,
`modules/tca8418-1.0` and `modules/jd9852a`) on the host, loop-mounts the
rootfs, and builds inside the arm64 chroot against the image's own kernel
headers (`linux-headers-<kver>` from the Arduino apt repo), so the modules'
`vermagic` matches the kernel the image boots. It needs network on the host
for the git fetch and inside the chroot for `apt-get`.

The pinned commit is patched with the small backports under
`stages/25-cardputerzeroq/patches/` before the build. Currently this is the
7.2.11 `pm4125_codec_free` guard against a repeated `hw_free` on a
DAPM-driven route change; applied patches are recorded as `CPQ_PATCHES` in
`/etc/buildinfo`.

Build dependencies are installed inside the chroot: `gcc`, `make`, `cpp`,
`device-tree-compiler`, `kmod` and `linux-headers-<kver>` for each kernel,
plus any `CPQ_BUILD_PACKAGES`. `libc6-dev` is deliberately not installed:
kernel modules only need gcc and the kernel headers, gcc merely recommends
`libc6-dev`, and pulling it would upgrade the image's `libc6` to a newer
Debian version. When `CPQ_KEEP_BUILD_DEPS=yes` is not set, the stage purges
the packages it added again (`gcc`, `make`, `cpp`, `device-tree-compiler`,
`linux-headers-<kver>` and `CPQ_BUILD_PACKAGES`) so the image stays clean;
`kmod` is kept if the stage installed it because `depmod`, `modinfo` and
`modprobe` are runtime tools. With `CPQ_KEEP_BUILD_DEPS=yes` everything is
kept for on-device rebuilds.

The default kernel is the boot kernel from `info.json`
(`linux-image-7.2.11-arduino1+` → `7.2.11-arduino1+`). `CPQ_KVERS` can add
other kernels installed in the image (comma or space separated) and must
include the boot kernel. The stage runs `depmod` and fails if any installed
module's vermagic does not match its kernel. Set `CPQ_ENABLE=no` to skip it.

Installed for each built kernel `<kver>`:

- `/lib/modules/<kver>/extra/m5io/`: `m5io-hub-core.ko`,
  `m5io-hub-gpio.ko`, `m5io-hub-i2c.ko`, `m5io-hub-spi.ko`,
  `m5io-hub-backlight.ko`, `m5io-hub-uart.ko`, `m5io-hub-ir.ko` (7 modules)
  and `tca8418_keypad_m5stack.ko`.
- `/lib/modules/<kver>/extra/panel-elida-jd9852a.ko`.
- `/lib/modules/<kver>/updates/cardputerzeroq-audio/`: `snd-soc-pm4125.ko`
  and `snd-soc-wcd-mbhc.ko` (same module names as the in-tree codecs, so
  `updates/` takes precedence and overrides them).
- `/boot/firmware/overlays/`: `cardputerzeroq-overlay.dtbo` and
  `jd9852a.dtbo`. (`install-tca8418` also builds a Raspberry Pi-only
  `tca8418_m5stack.dtbo`; the stage removes it because the QRB2210 keypad
  node is in `cardputerzeroq-overlay.dts`.)
- udev rules `/etc/udev/rules.d/99-cardputerzeroq-keyboard.rules` and
  `99-cardputer-zero-keyboard.rules`; keymap
  `/usr/share/keymaps/tca8418_keypad_m5stack_keymap.map`.
- UAPI header `/usr/include/linux/m5io-hub-uapi.h`.
- ALSA UCM `Arduino-Imola-1.0.conf` and `Arduino-Imola-HiFi.conf`,
  `/etc/wireplumber/wireplumber.conf.d/50-cpq-s16.conf`,
  `/usr/local/bin/cpq-audio-gpio.sh`, and `cpq-audio-gpio.service` enabled
  through `multi-user.target.wants`.
- Upstream Python tools (`m5hub_main_probe.py`, `m5io_hubdev.py`,
  `m5io_hub_ota.py`) in `/usr/local/bin/`.

The stage appends `CPQ_REPO`, `CPQ_COMMIT`, `CPQ_KVERS` and `CPQ_PATCHES` to
`/etc/buildinfo`.

> **DT overlay caveat:** the QRB2210 boot flow does not dynamically load
> `.dtbo` files. The overlays are installed under
> `/boot/firmware/overlays/`, but they do not activate `m5io-hub` by
> themselves: a merged DTB (with the overlays applied) and a boot entry that
> references it are still needed — the stock boot entry has no `devicetree`
> line and uses the factory DTB passed by U-Boot. The pipeline keeps the
> vendor kernel, DTB and boot chain untouched by invariant; the modules are
> built and installed and provenance is recorded, while activating the DT
> overlay is a separate step.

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
  uploads `dist/` as the `unoq-image` artifact. The run builds the
  CardputerZeroQ drivers inside the arm64 chroot in the same pass, verifies
  them with `tests/verify-driver.sh`, and includes a driver inventory in the
  `size-report` artifact.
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
- The pipeline installs the CardputerZeroQ `.dtbo` files but does not merge
  the DTB, add a boot entry or otherwise touch the vendor kernel, DTB or boot
  chain; activating the overlay is a separate step (see
  [CardputerZeroQ drivers](#cardputerzeroq-drivers)).
