# unoq-image-pipeline

A small, pi-gen-inspired **staged pipeline** that derives a product image from
Arduino's official UNO Q Debian image:

```
info.json → download + verify → unpack → customize → driver build → EFI boot → launcher → clean → repack → publish
```

It does **not** rebuild the distro from source. The UNO Q boot chain
(ABL/U-Boot/firehose/QDL) and Arduino user space are vendor-owned, so this
pipeline keeps the official bootloader, kernel and partition layout, replaces
the ext4 root filesystem, and adds a CardputerZeroQ boot scheme on the ESP
(merged DTB, a new systemd-boot entry and default/timeout selection) without
replacing the stock DTB or stock entries. Stage `27-launcher` cross-builds the
CardputerZero APPLaunch launcher from its pinned source on the build host and
installs it as the kiosk UI in the image (with the persistent `/home`
partition updated for its per-user service link).

> Status: the full pipeline, including the CardputerZeroQ driver, EFI boot and
> APPLaunch launcher stages, runs on a GitHub-hosted Ubuntu 26.04 runner (see
> the Actions tab). Builds are only run there, never on a developer machine:
> a build needs ~30 GiB free, sudo for loop mounts, arm64 binfmt, the
> launcher cross toolchain, and network access for the upstream download, the
> driver fetch, the launcher build and `apt-get` in the chroot.

## Why not pi-gen or debos?

- **pi-gen** builds Raspberry Pi OS from `debootstrap` and is tied to the RPi
  boot chain. It has no "import a prebuilt image" stage.
- **debos** can build Debian root filesystems from recipes, but reproducing
  Arduino's exact vendor image (firmware, `arduino-app-cli`, App Lab behavior)
  is a separate, much larger project.
- This pipeline is deliberately the smallest thing that keeps vendor behavior:
  mount the official rootfs, add your content, clean, repack.

It uses libguestfs-friendly invariants (keep the ext4 UUID, keep the vendor
bootloader, kernel, stock DTB and stock entries intact) but does not require
libguestfs for package installation. The chroot installs arm64 packages with
`qemu-user` binfmt, which libguestfs cannot do on an x86_64 host.

## Layout

```
build.sh                     stage orchestrator (--list, --plan, --only, --from)
config/build.conf            upstream/driver/EFI pins, product name, zstd level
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
    run.sh                   fetch pinned main source, mount rootfs, run chroot build
    build-in-chroot.sh       apt deps, upstream install-drivers, depmod, purge
    patches/                 local backports applied on top of CPQ_REF
  26-efi-boot/               merged DTB + systemd-boot entry on the ESP
    run.sh                   mount ESP + rootfs, install DTB/entry, set default
    files/usr/local/bin/     cardputerzeroq-boot-mode scheme switch
  27-launcher/               build/fetch + install the APPLaunch launcher
    run.sh                   obtain deb, mount rootfs+home, install, set kiosk startup
    build-launcher.sh        host cross-build of the pinned launcher commit
    install-in-chroot.sh     dpkg -i, user service link, kiosk/linger, ADB policy
    files/                   backlight udev rule, applaunch-power tmpfiles override
  30-clean/                  logs, machine-id, SSH host keys, fsck
  40-repack/                 rebuild tar.zst in the upstream layout
  50-publish/                info.json + SHA256SUMS
tests/lint.sh                bash -n, py_compile, shellcheck, exec bits
tests/verify-image.sh        checksum, layout, e2fsck, info.json
tests/verify-driver.sh       modules, firmware, DTBOs, udev, audio, deps, buildinfo
tests/verify-launcher.sh     applaunch package, user unit/link, kiosk state, buildinfo
tests/verify-efi.sh          ESP entries, loader.conf, merged DTB
tests/size-report.sh         rootfs/ESP/home size + launcher/driver/EFI inventory (CI, root)
```

Each stage reads the previous stage's state from `work/*.env`, so you can
rerun a single stage:

```bash
./build.sh --only 30-clean
./build.sh --from 40-repack
./build.sh --only 25-cardputerzeroq
./build.sh --only 26-efi-boot
```

## Requirements

Builds run on GitHub-hosted runners (see [CI](#ci)); the workflow sets these
up. The runner (x86_64 Debian/Ubuntu) needs:

```bash
sudo apt install qemu-user-binfmt zstd e2fsprogs curl python3 \
    device-tree-compiler dosfstools \
    gcc-aarch64-linux-gnu g++-aarch64-linux-gnu dpkg-dev \
    libfreetype-dev libpng-dev unzip pkg-config python3-venv
```

- To build the launcher, also install `scons` and its Python modules into the
  same Python environment used to run the build:

```bash
python3 -m venv "$HOME/launcher-venv"
"$HOME/launcher-venv/bin/pip" install scons parse requests tqdm
export LAUNCHER_SCONS="$HOME/launcher-venv/bin/scons"
```

- ~30 GiB free disk (2.8 GB archive + 9.8 GB extracted rootfs + output),
  plus a few GiB for the launcher SDK BSP/build on the first run.
- `sudo` for `mount`, `chroot`, `e2fsck`.
- Network access for the upstream download, the pinned driver fetch on the
  host, the launcher fetch/build on the host, and `apt-get` inside the arm64
  chroot (packages and kernel headers).
- `fdtget`/`fdtoverlay` (from `device-tree-compiler`) for the DTB checks and
  `fsck.vfat` (from `dosfstools`) for the optional ESP check.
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
| `ESP_PARTITION` | `disk-sdcard.img1` (512 MB FAT32 ESP mounted at `/boot/efi`; rootfs is `disk-sdcard.img2`) |
| `HOME_PARTITION` | `disk-sdcard.img3` (ext4 home partition mounted at `/home/arduino/`; stage 27 writes the launcher's per-user service link there) |
| `CPQ_ENABLE` | `yes` to build and install the CardputerZeroQ drivers; `no` skips stage 25 |
| `CPQ_REPO_URL` | driver source repository (`m5stack-linux-dtoverlays`) |
| `CPQ_REF` | pinned full commit on `m5stack-linux-dtoverlays` `main` (the `cpQ` branch was merged into `main`); bump deliberately after `git ls-remote <url> main` |
| `CPQ_KVERS` | kernels to build for; empty = boot kernel from `info.json`; comma/space separated, must include the boot kernel |
| `CPQ_KEEP_BUILD_DEPS` | `no` (default) purges the stage-added build packages (except runtime `kmod`); `yes` keeps everything for on-device rebuilds |
| `CPQ_BUILD_PACKAGES` | extra space-separated apt packages for the driver build; purged unless `CPQ_KEEP_BUILD_DEPS=yes` |
| `CPQ_EFI_ENTRY` | systemd-boot entry for the merged DTB (`cardputerzeroq.conf`; must be a plain `.conf` filename) |
| `CPQ_EFI_TIMEOUT` | `loader.conf` timeout in seconds (`0` boots the default immediately; hold a key for the menu; `menu-*` values accepted) |
| `LAUNCHER_ENABLE` | `yes` to install APPLaunch (stage 27); `no` skips it |
| `LAUNCHER_REPO_URL` | launcher source repository (`CardputerZero/launcher`) |
| `LAUNCHER_REF` | pinned full commit of the launcher source; bump with `LAUNCHER_VERSION` |
| `LAUNCHER_VERSION` | expected Debian package version (`0.6.111+cpq.59c73f5`; the binary version is the part before `+`); the `+cpq.<commit>` suffix keeps it newer than the matching release |
| `LAUNCHER_REVISION` | Debian package revision suffix (`m5stack1`; part of the `.deb` filename) |
| `LAUNCHER_CHANNEL` | display channel passed to the launcher build (`cpq`) |
| `LAUNCHER_DEB_FILE` | optional prebuilt `.deb` (absolute or repo-relative); skips the source build |
| `LAUNCHER_DEB_URL` / `LAUNCHER_SHA256` | optional prebuilt download; `LAUNCHER_SHA256` is required for a URL |
| `LAUNCHER_USER` | image user that runs APPLaunch (`arduino`, UID 1000) |
| `LAUNCHER_KIOSK` | `yes` disables LightDM and starts APPLaunch at boot; `no` installs/enables it but leaves the desktop default |
| `PRODUCT_NAME` | output file prefix |
| `ZSTD_LEVEL` | 1–19 |
| `APT_INSTALL_OPTS` | extra `apt-get install` flags |
| `ZEROFREE` | `yes` to zero free blocks (slow) |
| `MIN_FREE_GB` | free-space guard |
| `PUBLIC_BASE_URL` | URL prefix written into `info.json` |

Environment-only knobs for stage 27: `LAUNCHER_SCONS` (the `scons` executable,
default `scons`), `LAUNCHER_JOBS` (parallel build jobs, default `nproc`),
`LAUNCHER_SRC_DIR` (launcher checkout, default `work/launcher-src`) and
`LAUNCHER_GH_CACHE` (SDK/third-party cache, default
`cache/launcher-github-source`).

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
5. **EFI boot defaults** — `ESP_PARTITION`, `CPQ_EFI_ENTRY` and
   `CPQ_EFI_TIMEOUT` configure the systemd-boot entry and timeout added by
   stage [26-efi-boot](stages/26-efi-boot/run.sh). See below.
6. **APPLaunch launcher** — configure the pinned launcher source or a
   prebuilt package with `LAUNCHER_*`; stage
   [27-launcher](stages/27-launcher/run.sh) builds/installs it and enables the
   kiosk startup path. See below.

Avoid `apt-get upgrade` here: the official image is a vendor-tested package
set. Install only what you need.

### CardputerZeroQ drivers

Stage [25-cardputerzeroq](stages/25-cardputerzeroq/run.sh) runs between
customization and cleanup. It sparse-fetches the pinned
`m5stack-linux-dtoverlays` `main` branch commit (`CPQ_REF`, currently
`ccc84b6392e4f37fa037205e7aa942042770f451`; the `cpQ` branch was merged into
`main`) on the host, loop-mounts the rootfs, and builds inside the arm64
chroot against the image's own kernel headers (`linux-headers-<kver>` from the
Arduino apt repo), so the modules' `vermagic` matches the kernel the image
boots. It needs network on the host for the git fetch and inside the chroot
for `apt-get`.

> **Naming:** upstream calls the platform **Cardputer.Q** and its module
> directory is `modules/CardputerQ/`. This pipeline keeps **CardputerZeroQ**
> for the product, stage and EFI names: stage `25-cardputerzeroq`, the `CPQ_*`
> config keys, `cardputerzeroq.conf`,
> `qrb2210-arduino-imola-cardputerzeroq.dtb`, and the boot-entry title.

The sparse checkout fetches only the modules stage 25 builds:
`modules/CardputerQ`, `modules/tca8418-1.0`, `modules/jd9852a`,
`modules/bq27220-1.0`, `modules/imu-1.0` and `modules/m5pmic`.

The pinned commit is patched with the small backports under
`stages/25-cardputerzeroq/patches/` before the build. Currently this is the
7.2.11 `pm4125_codec_free` guard against a repeated `hw_free` on a
DAPM-driven route change, applied to
`modules/CardputerQ/audio/kernel/pm4125.c`; applied patches are recorded as
`CPQ_PATCHES` in `/etc/buildinfo`. Upstream `pm4125.c` is unchanged from the
old `cpQ` branch, so the backport still applies; drop it once upstream `main`
contains the fix.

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

Instead of reimplementing each upstream install step, the stage drives the
upstream `modules/CardputerQ/Makefile` inside the chroot:

- For every target kernel `<kver>` it runs
  `make -C modules/CardputerQ ... ROOTFSPATH=/ EXTRADIR=/lib/modules/<kver>/extra/m5io OVERLAYDIR=/boot/firmware/overlays KVER=<kver> install-drivers`,
  which builds and installs the M5IO-HUB modules, TCA8418 keypad, JD9852A
  panel, BQ27220 fuel gauge, BMI270/BMM350 IMU drivers plus firmware, M5PMIC,
  and the PM4125/WCD MBHC audio overrides and audio userspace. Module objects
  are cleaned between kernels.
- After the kernel loop it runs `install-dtbs install-rules install-uapi` once
  with the boot kernel's headers, copies `jd9852a.dtbo` into
  `/boot/firmware/overlays`, removes the Raspberry Pi-only
  `tca8418_m5stack.dtbo`, creates the
  `multi-user.target.wants/cpq-audio-gpio.service` symlink offline, and
  installs `modules/CardputerQ/tools/*.py` into `/usr/local/bin`.
- `ROOTFSPATH=/` is deliberate: it makes the upstream Makefile's device-side
  `systemctl daemon-reload`/`enable` branch a no-op inside the chroot, and the
  stage creates the enable symlink itself. The upstream `install-dtb` target
  is not used because the ESP is a separate image handled by stage 26.

Installed for each built kernel `<kver>`:

- `/lib/modules/<kver>/extra/m5io/`: `m5io-hub-core.ko`,
  `m5io-hub-gpio.ko`, `m5io-hub-i2c.ko`, `m5io-hub-spi.ko`,
  `m5io-hub-backlight.ko`, `m5io-hub-uart.ko`, `m5io-hub-ir.ko` (7 modules),
  `tca8418_keypad_m5stack.ko`, `panel-elida-jd9852a.ko`,
  `m5_bq27xxx_battery.ko`, `m5_bq27xxx_battery_i2c.ko`, `bmi270_core.ko`,
  `bmi270_i2c.ko`, `bmc150_magn.ko`, `bmc150_magn_bmi270.ko`, `bmm350.ko`,
  `bmm350_i2c.ko` and `m5pmic.ko`. Every non-audio module lives under
  `extra/m5io/` because upstream installs into a single `EXTRADIR`;
  `panel-elida-jd9852a.ko` moved there from `extra/` (on a rerun over an
  already-built rootfs the stage removes the old `extra/` copy).
- `/lib/modules/<kver>/updates/cardputerzeroq-audio/`: `snd-soc-pm4125.ko`
  and `snd-soc-wcd-mbhc.ko` (same module names as the in-tree codecs, so
  `updates/` takes precedence and overrides them).
- `/lib/firmware/bmi270-init-data.fw` (BMI270 IMU init data).
- `/boot/firmware/overlays/`: `cardputerq-overlay.dtbo` and
  `jd9852a.dtbo`. (`install-tca8418` also installs a Raspberry Pi-only
  `tca8418_m5stack.dtbo`; the stage removes it because the QRB2210 keypad
  node is in `cardputerq-overlay.dts`.)
- udev rules `/etc/udev/rules.d/99-cardputerq-keyboard.rules`,
  `99-cardputerq-lcd.rules` and `99-cardputer-keyboard.rules`; keymap
  `/usr/share/keymaps/tca8418_keypad_m5stack_keymap.map`.
- UAPI header `/usr/include/linux/m5io-hub-uapi.h`.
- ALSA UCM `Arduino-Imola-1.0.conf` and `Arduino-Imola-HiFi.conf`,
  `/etc/wireplumber/wireplumber.conf.d/50-cpq-s16.conf`,
  `/usr/local/bin/cpq-audio-gpio.sh`, and `cpq-audio-gpio.service` enabled
  through `multi-user.target.wants`.
- Upstream Python tools (`m5hub_main_probe.py`, `m5io_hubdev.py`,
  `m5io_hub_ota.py`) in `/usr/local/bin/`. The raw-spidev IAP script under
  upstream `scripts/cardputerq/device/` is not installed; spidev boot mode
  and MCU firmware flashing remain manual steps.

Upstream's IMU recipe forces only `CONFIG_BMI270`, `CONFIG_BMI270_I2C`,
`CONFIG_BMC150_MAGN`, `CONFIG_BMC150_MAGN_BMI270`, `CONFIG_BMM350` and
`CONFIG_BMM350_I2C`. The extra variants (`bmi270_spi.ko`,
`bmc150_magn_i2c.ko`, `bmc150_magn_spi.ko`) are only produced if the image
kernel config enables `CONFIG_BMI270_SPI`, `CONFIG_BMC150_MAGN_I2C` and
`CONFIG_BMC150_MAGN_SPI`; the pinned 7.2.11 kernel config leaves them unset,
so the image carries the six modules listed above. The stage installs
whatever upstream builds into `extra/m5io/` and the `vermagic` check covers
every installed `.ko`.

The stage appends `CPQ_REPO`, `CPQ_COMMIT`, `CPQ_KVERS` and `CPQ_PATCHES` to
`/etc/buildinfo`.

After building the modules, stage 25 merges the boot kernel's stock DTB
(`/usr/lib/linux-image-<kver>/qcom/qrb2210-arduino-imola.dtb`) with
`qrb2210-arduino-imola-video_sound-usbc.dtbo`, `cardputerq-overlay.dtbo`
and `jd9852a.dtbo` using `fdtoverlay`, validates the result (SE0 SPI enabled,
SE0 I2C and the ANX7625 encoder disabled, `spidev@0` bound to
`m5stack,m5io-hub`, the `elida,jd9852` panel and the `m5stack,bq27220-m5`
battery node present), and exports it to `work/cardputerzeroq-efi/` for
stage 26. Stage 26 installs it on the ESP and makes it the default
systemd-boot entry; see [EFI boot scheme](#efi-boot-scheme).

### EFI boot scheme

The UNO Q boots through systemd-boot on a 512 MB FAT32 EFI System Partition
(ESP) that the upstream tar ships as `disk-sdcard.img1` (label `esp`, UUID
`91F6-6DBE`). It is separate from the ext4 rootfs (`disk-sdcard.img2`) and
home (`disk-sdcard.img3`); the rootfs's `/boot/efi` is an empty mountpoint.

The stock ESP contains `systemd-bootaa64.efi`, the boot kernel/initrd under
`/6e0f57921e594a3780eaab3ebe58180d/<kver>/{linux,initrd.img-<kver>}`, the
vendor DTBs and overlays under `/dtb/qcom/`, and stock entries in
`/loader/entries/` for `7.2.11-arduino1+` and `7.0.0-g122c2c22d838` with no
`devicetree` line (the kernel uses the firmware/U-Boot-provided DTB).

Stage [26-efi-boot](stages/26-efi-boot/run.sh) turns the merged DTB built by
stage 25 into the default boot scheme:

- Installs `work/cardputerzeroq-efi/qrb2210-arduino-imola-cardputerzeroq.dtb`
  as `/dtb/qcom/qrb2210-arduino-imola-cardputerzeroq.dtb` on the ESP.
- Creates `/loader/entries/cardputerzeroq.conf` from the stock boot-kernel
  entry, with title `Debian GNU/Linux 13 (trixie) - CardputerZeroQ` and
  `devicetree /dtb/qcom/qrb2210-arduino-imola-cardputerzeroq.dtb`.
- Verifies that the ESP's stock `qrb2210-arduino-imola.dtb` and
  `qrb2210-arduino-imola-video_sound-usbc.dtbo` are byte-identical to the
  rootfs kernel package copies the merged DTB was built from, and refuses to
  overwrite the stock boot entry or use an unsafe entry name/timeout.
- Sets `/loader/loader.conf` to `default cardputerzeroq.conf` and
  `timeout 0`. systemd-boot boots the default immediately; holding a key
  during boot still forces the menu.
- Installs `/usr/local/bin/cardputerzeroq-boot-mode` and appends
  `CPQ_EFI_DTB`, `CPQ_EFI_ENTRY`, `CPQ_BOOT_TIMEOUT` and `CPQ_STOCK_ENTRY` to
  `/etc/buildinfo`.

Both boot schemes stay available:

- **Driver (default):** the `cardputerzeroq.conf` entry passes the merged DTB
  built from `cardputerq-overlay.dtbo` and `jd9852a.dtbo`: `spi@4a80000`
  enabled, `i2c@4a80000`/`encoder@58` disabled, `spidev@0` bound to
  `m5stack,m5io-hub`, the M5Stack `m5stack,bq27220-m5` battery node and the
  `elida,jd9852` panel node.
- **Stock (fallback):** the stock `7.2.11-arduino1+` entry, the stock `7.0.0`
  entry, the stock DTB and the vendor bootloader are left untouched and still
  use the default device tree. Select stock from the boot menu (hold a key
  during boot), or on the running device run
  `cardputerzeroq-boot-mode stock` then reboot;
  `cardputerzeroq-boot-mode driver` (or `normal`) restores the driver scheme,
  and `cardputerzeroq-boot-mode status` shows the current default, entries
  and live DT state. The script updates both `loader.conf` and the
  systemd-boot EFI variables (`bootctl set-default` / `set-timeout`), because
  a menu-selected entry is stored in `LoaderEntryDefault` and overrides
  `loader.conf`.

> **NVRAM caveat:** stage 26 configures the image files only; it cannot clear
> EFI variables already stored on a previously used device. If the device has
> an old `LoaderEntryDefault`/`LoaderConfigTimeout`, run
> `cardputerzeroq-boot-mode driver` once after flashing (or select the
> CardputerZeroQ entry in the boot menu) to normalize the default.

Only the boot kernel from `info.json` is merged into a DTB (extra
`CPQ_KVERS` kernels get modules only); changing `UPSTREAM_VERSION` or the
boot kernel may require rebuilding the merged DTB and boot entry. The stock
DTB and stock entries are never edited.

### APPLaunch launcher

Stage [27-launcher](stages/27-launcher/run.sh) runs after the driver and EFI
stages. It installs the CardputerZero APPLaunch launcher (the `launcher`
repository) as the device UI. Unlike pi-gen, which consumes a prebuilt release
deb, this pipeline builds the arm64 package from the **pinned launcher commit**
by default; a prebuilt `.deb` can be used instead for testing or once a
release contains the required CardputerQ support.

**Source build (default).** `LAUNCHER_REF` and `LAUNCHER_VERSION` are pinned in
`config/build.conf`. On the build host,
[build-launcher.sh](stages/27-launcher/build-launcher.sh) fetches the pinned
commit plus its `SDK`, `AppStore` and `Calculator` submodules, cross-compiles
`APPLaunch`, `AppStore`, `Calculator`, `LaunchWizard` and `ZClaw` with
`aarch64-linux-gnu-gcc`, and packages `applaunch_<version>-<revision>_arm64.deb`
using the launcher repository's own
`scripts/build_cardputerzero_release_local.sh`/`debian_packager.py`. The
launcher SDK downloads its BSP and third-party sources into
`SDK/github_source`; the stage redirects that directory to
`cache/launcher-github-source`, which the CI `cache/` step keeps between runs.
The launcher build needs `scons` plus Python `parse`, `requests`, `tqdm`; set
`LAUNCHER_SCONS` to the `scons` executable (CI uses a venv). The launcher
version must match the package `Version` (`LAUNCHER_VERSION` is
`0.6.111+cpq.59c73f5`, matching commit `59c73f5`; bump both together).

**Prebuilt override.** Set either `LAUNCHER_DEB_FILE` (absolute or relative to
the repo root) or `LAUNCHER_DEB_URL` + `LAUNCHER_SHA256`; set
`LAUNCHER_VERSION` to the package's `Version`. A URL is refused without a
sha256. The stage validates `Package: applaunch`, `Architecture: arm64` and the
version before installing (`LAUNCHER_VERSION` is required for all acquisition
paths).

**Install and startup.** Stage 27 mounts the rootfs and the separate home
partition (`HOME_PARTITION`, mounted at `/home/arduino/`), then runs
`dpkg -i` inside the arm64 chroot. The home partition is mounted at its real
mountpoint, so the package's per-user enable link
(`/home/arduino/.config/systemd/user/default.target.wants/APPLaunch.service`)
and the launcher's settings (`~/.config/cardputerzero/config.json`) persist on
`disk-sdcard.img3` rather than being shadowed by it. The stage:

- keeps `/var/cache/APPLaunch/updates/installed.deb` for the launcher's
  rollback/update path;
- enables `APPLaunch.service` (the package's user unit) only for UID 1000
  through linger, so it starts from `default.target` without a desktop login;
- in kiosk mode (`LAUNCHER_KIOSK=yes`, the default) disables LightDM, removes
  the `display-manager.service` link and sets `default.target` to
  `multi-user.target`, so X does not take the DRM device;
- orders `user@1000.service` after `local-fs.target` and
  `cpq-audio-gpio.service` (when stage 25 installed it);
- installs a udev rule granting the `video` group write access to the panel
  backlight (`/sys/class/backlight/4a80000.spi:spidev@0:backlight`) and an
  `/etc/tmpfiles.d/applaunch-power.conf` override using the UNO Q `gpiod`
  group instead of CardputerZero's `gpio` group;
- leaves Arduino's `adbd` configuration untouched: it preserves `/adb_keys`
  across `dpkg -i`, removes only CardputerZero's `cardputer-adb-hotplug`
  unit/links and does not disable `adbd.service`; the ADB state before and
  after the install is checked and recorded so a failed `dpkg -i` is rolled
  back by an EXIT trap;
- appends `LAUNCHER_PACKAGE`, `LAUNCHER_VERSION`, `LAUNCHER_SHA256`,
  `LAUNCHER_SOURCE`, `LAUNCHER_REPO`, `LAUNCHER_COMMIT`, `LAUNCHER_USER` and
  `LAUNCHER_KIOSK` to `/etc/buildinfo`, plus
  `LAUNCHER_ADBD_{BEFORE,AFTER}` and `LAUNCHER_ADB_KEYS_{BEFORE,AFTER}`
  written by the chroot installer.

The launcher's `LaunchWizard` binary and resources are installed by the
package, but the RPi-specific OOBE service is **not** enabled on UNO Q; the
image keeps Arduino's existing first-boot/user setup. Run
`tests/verify-launcher.sh` (root) after a build to check the package, user
link, kiosk state and provenance.

> **Hardware dependency:** the launcher auto-detects the CardputerQ hardware
> through its compiled `cpos` defaults (SPI keyboard, `fb_lcd`/`/dev/fb0`
> panel, SPI backlight and `m5io-hub-gpio`). Those devices only exist when
> the merged DTB from stages 25/26 is booted; the stock boot entry has no
> JD9852 panel or M5IO hub, so APPLaunch will not have its display/input there.
>
> **ADB caveat:** do not use APPLaunch's Settings → ADB toggle on UNO Q
> without testing: the bundled CardputerZero helper targets the RPi USB
> gadget and can change `adbd.service` state. The image build itself leaves
> `adbd` alone.
>
> **Desktop fallback:** to return a flashed image to LightDM/desktop on the
> device, run `sudo systemctl set-default graphical.target`,
> `sudo systemctl enable lightdm.service` and remove
> `/var/lib/systemd/linger/arduino` and
> `/home/arduino/.config/systemd/user/default.target.wants/APPLaunch.service`;
> or rebuild with `LAUNCHER_KIOSK=no`.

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

The archive still carries the upstream layout, including the ESP
(`disk-sdcard.img1`, modified by stage 26), the rootfs (`disk-sdcard.img2`)
and home (`disk-sdcard.img3`, modified by stage 27 to add the launcher user's
systemd enable link), so the result can be flashed with Arduino's tool:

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
  them with `tests/verify-driver.sh`, cross-builds and installs APPLaunch with
  stage 27 and verifies it with `tests/verify-launcher.sh`, verifies the ESP
  boot layout with `tests/verify-efi.sh`, and includes launcher, driver and
  EFI inventory in the `size-report` artifact. The workflow installs
  `device-tree-compiler` and `dosfstools` for the DTB/ESP checks and the
  aarch64 cross toolchain, `libfreetype-dev`, `libpng-dev`, `unzip` and a
  `scons` venv for the launcher build.
- The upstream 2.8 GB archive is cached with `actions/cache`, keyed by
  `config/build.conf` (which pins the upstream version/sha256 and the
  launcher ref/version); the launcher SDK/third-party source cache in
  `cache/launcher-github-source` is part of the same cache entry.

## Repository

<https://github.com/OnlineCompilerEnyone/unoq-image-pipeline>

## Safety and legal notes

- Verify the upstream sha256, and keep your own pinned copy of it in
  `config/build.conf`. `info.json` alone is not a signature.
- The pipeline resets `/etc/machine-id` and SSH host keys and installs a
  first-boot `ssh-keygen -A` unit. Test SSH after flashing.
- Redistributing Arduino firmware, kernel binaries and the "Arduino" name may
  be subject to licenses/trademarks; review before publishing.
- The pipeline does not regenerate U-Boot `boot.img` or replace the vendor
  kernel or stock DTB. If you change the kernel/initramfs, update the ESP
  boot files yourself; a different boot kernel also needs a rebuilt merged
  DTB and boot entry.
- Stage `26-efi-boot` modifies the ESP (`disk-sdcard.img1`): it adds a merged
  DTB, a second systemd-boot entry and changes `loader.conf` default/timeout
  so the driver scheme boots by default. The vendor bootloader, kernel, stock
  DTB and stock entries stay intact and the stock entry remains the fallback;
  hold a key during boot or run `cardputerzeroq-boot-mode stock` to select it
  (see [EFI boot scheme](#efi-boot-scheme)).
- Stage `27-launcher` modifies the home partition (`disk-sdcard.img3`) to add
  the per-user systemd enable link for `/home/arduino`; in kiosk mode it also
  disables LightDM and sets `default.target` to `multi-user.target` in the
  rootfs. It never changes the home or rootfs filesystem UUIDs, never
  reformats a partition, and never disables Arduino's `adbd`.
