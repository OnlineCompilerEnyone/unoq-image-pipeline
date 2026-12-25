# unoq-image-pipeline

A small, pi-gen-inspired **staged pipeline** that derives a product image from
Arduino's official UNO Q Debian image:

```
info.json → download + verify → unpack → customize → driver build → EFI boot → launcher → devcfg SPI → clean → repack → publish
```

It does **not** rebuild the distro from source. The UNO Q boot chain
(ABL/U-Boot/firehose/QDL) and Arduino user space are vendor-owned, so this
pipeline keeps the official bootloader, kernel and partition layout, replaces
the ext4 root filesystem, and lets the upstream CardputerQ installer add the
CardputerZeroQ boot scheme on the ESP (merged DTB, a new systemd-boot entry
and default/timeout selection) without replacing the stock DTB or stock
entries. The one vendor firmware payload it
changes is the **devcfg** programming file: stage `28-devcfg` maps
`devcfg_a`/`devcfg_b` to Arduino's `devcfg_SPI.mbn` in `flash/rawprogram*.xml`
because CardputerQ needs SE0 (QUP0) in SPI mode (the stock UNO Q devcfg
programs I2C). The stock `flash/devcfg.mbn` stays in the archive. Stage
`27-launcher` cross-builds the
CardputerZero APPLaunch launcher from its pinned source on the build host and
installs it as the kiosk UI in the image: it writes the CardputerQ platform
marker, disables (and by default persistently masks) LightDM, applies the Q
group/polkit/udev/audio policy, locks `applaunch` for the first release, and
updates the persistent `/home` partition for the per-user service link.
It also installs the CardputerZero application release debs (Recorder,
Compass, Camera, FactoryTest, Files, Music, IR-Chat, Piano, IR-Remote, Cap
CC1101 SubG-Chat/NFC and Cap LoRa-1262/GPS), resolving each repository's
latest non-prerelease release on every build and recording the versions in
`/etc/buildinfo`; apt installs their missing runtime dependencies, so the
image carries the app set that CardputerZero's pi-gen stage installs.

> Status: the full pipeline, including the CardputerZeroQ driver, EFI boot,
> APPLaunch launcher and SPI devcfg stages, runs on a GitHub-hosted Ubuntu 26.04 runner (see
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
lib/buildinfo.sh             /etc/buildinfo read/compose/duplicate helpers
lib/rootpath.sh              root-confined symlink/path resolution helpers
lib/parse_release.py         select one release from info.json
stages/
  00-fetch/                  download + sha256 verify
  10-extract/                unpack tar, locate disk-sdcard.img2 (ext4)
  20-customize/              mount + chroot + apt + overlay + post-install
    files/                   files copied into the image
    packages.list            apt packages
    post-install.sh          runs inside the chroot
  25-cardputerzeroq/         mount rootfs+ESP; install drivers + boot config (arm64 chroot)
    run.sh                   fetch main source at CPQ_REF, mount rootfs+ESP, run chroot build
    build-in-chroot.sh       apt deps, invoke upstream modules/CardputerQ/install.sh, purge
    patches/                 optional local backports on top of CPQ_REF (currently none)
  26-efi-boot/               verify the ESP boot layout + record EFI provenance
    run.sh                   mount ESP read-only + rootfs, verify DTB/entry/video
  27-launcher/               build/fetch + install APPLaunch, LaunchWizard first boot
    run.sh                   obtain applaunch/Keyboard-Guide debs, mount rootfs+home,
                             stage under /tmp, install
    apps.tsv                 CardputerZero app sources (latest release per build)
    resolve-release.py       select the latest release's m5stack1 arm64 deb
    build-launcher.sh        host cross-build of the pinned launcher commit
    install-in-chroot.sh     root ownership, platform marker, dpkg -i, ADB guard,
                             Keyboard-Guide, CardputerZero apps, arduino factory
                             credentials, LaunchWizard unit/markers, groups/rules,
                             update lock, kiosk/LightDM state, buildinfo
    lightdm-state.sh         offline LightDM disable/mask state machine (+ verify)
    user-service-link.sh     per-user enable link repair (+ verify)
    platform-marker.sh       /etc/applaunch/platform apply/verify
    staging.sh               /tmp 1777 preservation + private staging (+ check)
    files/                   backlight/rfkill udev rules, polkit rule,
                             applaunch-power tmpfiles, cpq-audio-gpio timeout,
                             LaunchWizard.service
  28-devcfg/                 SE0 SPI devcfg payload + rawprogram mapping
    run.sh                   copy devcfg_SPI.mbn, map devcfg_a/b, verify
    apply-devcfg.py          idempotent XML patch + verifier (apply/verify)
    files/devcfg_SPI.mbn     pinned Arduino SPI devcfg (see its README.md)
  30-clean/                  logs, machine-id, SSH host keys, fsck
  40-repack/                 rebuild tar.zst in the upstream layout
  50-publish/                info.json + SHA256SUMS
tests/lint.sh                bash -n, py_compile, shellcheck, exec bits, fixtures
tests/fixtures.sh            root-free fixture tests for stage 27 helpers
tests/devcfg-fixtures.sh     root-free fixture tests for stage 28 XML patch/verify
tests/verify-image.sh        checksum, ESP/rootfs/home layout, e2fsck, info.json
tests/verify-driver.sh       modules, firmware, DTBOs, udev, audio, deps, buildinfo
tests/verify-launcher.sh     applaunch package/update lock, platform marker, groups,
                             LightDM state, kiosk state, LaunchWizard first boot,
                             Keyboard-Guide, CardputerZero apps, arduino factory
                             account, user link, ADB, buildinfo
tests/verify-efi.sh          ESP entries, loader.conf, options (video=), merged DTB
tests/verify-devcfg.sh       flash/devcfg_SPI.mbn hash, devcfg_a/b mapping, stock devcfg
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
- Network access for the upstream download, the driver fetch on the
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
#    .github/workflows/full-build.yml from the Actions tab (matrix runs
#    LAUNCHER_MASK_LIGHTDM=yes as "build (lightdm-masked)" and
#    LAUNCHER_MASK_LIGHTDM=no as "build (lightdm-disable-only)")

# 3. After downloading unoq-image-mask-yes (or -no), verify it
./tests/verify-image.sh

# Output
ls -lh dist/
#   unoq-product-20261109-806.tar.zst
#   unoq-product-20261109-806.tar.zst.sha256
#   info.json
#   SHA256SUMS
```

Local pre-flight checks that need no root, mounts or build:

```bash
./tests/lint.sh       # static checks + stage 27/28 fixture tests
./tests/fixtures.sh   # root-free LightDM/link/tmp/buildinfo fixtures
./tests/devcfg-fixtures.sh  # root-free stage 28 XML patch/verify fixtures
./build.sh --list
./build.sh --plan     # needs network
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
| `CPQ_REF` | branch or full commit on `m5stack-linux-dtoverlays` (default `main` = latest upstream; resolved commit is recorded as `CPQ_COMMIT` in `/etc/buildinfo`; set a full commit for reproducible builds) |
| `CPQ_KVERS` | kernels to build for; empty = boot kernel from `info.json`; comma/space separated, must include the boot kernel |
| `CPQ_KEEP_BUILD_DEPS` | `no` (default) purges the stage-added build packages (except runtime `kmod`); `yes` keeps everything for on-device rebuilds |
| `CPQ_BUILD_PACKAGES` | extra space-separated apt packages for the driver build; purged unless `CPQ_KEEP_BUILD_DEPS=yes` |
| `CPQ_EFI_ENTRY` | systemd-boot entry for the merged DTB (`cardputerzeroq.conf`; forwarded to the upstream installer and verified by stage 26) |
| `CPQ_EFI_TIMEOUT` | `loader.conf` timeout in seconds (`0` boots the default immediately; hold a key for the menu; `menu-*` values accepted; forwarded to upstream) |
| `CPQ_EFI_VIDEO` | kernel `video=` token installed by the upstream CardputerQ installer into `/etc/kernel/cmdline` and the driver entry's `options` (`video=DSI-1:320x170-16` selects the Q 16bpp RGB565 fbdev; empty keeps the upstream 32bpp XRGB8888 default) |
| `CPQ_DEVCFG_SPI_SHA256` | pinned SHA256 of Arduino's `devcfg_SPI.mbn` (stage 28); required for CardputerQ's SE0 SPI mode |
| `CPQ_DEVCFG_SPI_FILE` | optional override for the devcfg asset path (absolute or repo-relative); empty uses `stages/28-devcfg/files/devcfg_SPI.mbn`; must match the pinned SHA256 |
| `LAUNCHER_ENABLE` | `yes` to install APPLaunch (stage 27); `no` skips it |
| `LAUNCHER_REPO_URL` | launcher source repository (`CardputerZero/launcher`) |
| `LAUNCHER_REF` | pinned full commit of the launcher source; bump with `LAUNCHER_VERSION` |
| `LAUNCHER_VERSION` | expected Debian package version (`0.6.112+cpq.2b9281f`; the binary version is the part before `+`); the `+cpq.<commit>` suffix keeps it newer than the matching release |
| `LAUNCHER_REVISION` | Debian package revision suffix (`m5stack1`; part of the `.deb` filename) |
| `LAUNCHER_CHANNEL` | display channel passed to the launcher build (`cpq`) |
| `LAUNCHER_DEB_FILE` | optional prebuilt `.deb` (absolute or repo-relative); skips the source build |
| `LAUNCHER_DEB_URL` / `LAUNCHER_SHA256` | optional prebuilt download; `LAUNCHER_SHA256` is required for a URL |
| `LAUNCHER_USER` | image user that runs APPLaunch (`arduino`, UID 1000) |
| `LAUNCHER_DEFAULT_PASSWORD` | factory password for `LAUNCHER_USER` (`arduino`; must stay `arduino` in kiosk mode because LaunchWizard's Q factory detection only treats `arduino/arduino` as unconfigured; the wizard then sets a new password for the fixed `arduino` account) |
| `LAUNCHER_KIOSK` | `yes` boots the CardputerQ first-boot flow (LaunchWizard + Keyboard-Guide) and then APPLaunch: disables LightDM, sets `default.target` to `multi-user.target`, enables linger, orders `user@1000` and starts APPLaunch at boot; `no` installs/enables APPLaunch but leaves LightDM, `default.target`, linger and the desktop default unchanged, and skips LaunchWizard/Keyboard-Guide and the factory password setup |
| `LAUNCHER_MASK_LIGHTDM` | `yes` (default; only effective with `LAUNCHER_KIOSK=yes`) disables LightDM and creates/keeps the top-level `/etc/systemd/system/lightdm.service -> /dev/null` mask; `no` disables only and does not create (or remove an existing) mask; `yes`/`no` only. Overridable from the environment like `ZSTD_LEVEL` |
| `LAUNCHER_APPS_MANIFEST` | CardputerZero app definitions (`stages/27-launcher/apps.tsv`, absolute or repo-relative); tab-separated `package`, GitHub `repo`, asset `prefix`, installed `binary` and `desktop` paths. Stage 27 resolves each repository's latest non-prerelease release on every build in both kiosk and desktop modes, verifies the asset and records the resolved versions in `/etc/buildinfo` (`LAUNCHER_APPS`) |
| `KEYBOARD_GUIDE_ENABLE` | `yes` (required with `LAUNCHER_KIOSK=yes`) installs the pinned Keyboard-Guide release deb for LaunchWizard's one-shot keyboard tutorial; `LAUNCHER_KIOSK=no` skips it. `no` with `LAUNCHER_KIOSK=yes` fails the build |
| `KEYBOARD_GUIDE_VERSION` | pinned Keyboard-Guide package version (`1.0.1`); the installed package `Version` must match |
| `KEYBOARD_GUIDE_URL` | pinned Keyboard-Guide release deb URL (`CardputerZero/Keyboard-Guide` v1.0.1, `m5cardputerzero-keyboard-guide_1.0.1_m5stack1_arm64.deb`) |
| `KEYBOARD_GUIDE_SHA256` | pinned SHA256 of the Keyboard-Guide deb; verified for downloads and local overrides |
| `KEYBOARD_GUIDE_DEB_FILE` | optional local override for the Keyboard-Guide deb (absolute or repo-relative); empty downloads `KEYBOARD_GUIDE_URL`; the file must still match `KEYBOARD_GUIDE_SHA256` |
| `KEYBOARD_GUIDE_DEVICE` | Q TCA8418 keyboard by-path passed to Keyboard-Guide via `KEYBOARD_GUIDE_KEYBOARD_DEVICE` (`/dev/input/by-path/platform-4a80000.spi-cs-0-platform-4a80000.spi:spidev@0:i2c-event`); LaunchWizard uses it for the first-boot guide and Stage 27 injects it into `keyboard-guide.desktop`'s `Exec` for manual re-launch |
| `PRODUCT_NAME` | output file prefix |
| `ZSTD_LEVEL` | 1–19 |
| `APT_INSTALL_OPTS` | extra `apt-get install` flags |
| `ZEROFREE` | `yes` to zero free blocks (slow) |
| `MIN_FREE_GB` | free-space guard |
| `PUBLIC_BASE_URL` | URL prefix written into `info.json` |

Environment-only knobs for stage 27: `LAUNCHER_SCONS` (the `scons` executable,
default `scons`), `LAUNCHER_JOBS` (parallel build jobs, default `nproc`),
`LAUNCHER_SRC_DIR` (launcher checkout, default `work/launcher-src`),
`LAUNCHER_GH_CACHE` (SDK/third-party cache, default
`cache/launcher-github-source`) and `LAUNCHER_MASK_LIGHTDM` (overrides the
`config/build.conf` value; the full-build CI matrix uses it for the `yes`/`no`
runs; when verifying a `no` image locally, pass the same override through
`sudo env LAUNCHER_MASK_LIGHTDM=no ./tests/verify-launcher.sh`).
`LAUNCHER_APPS_CACHE_DIR` overrides the app-deb download cache (default
`work/cardputerzero-apps`); cached files are reused only when their filename
and SHA256 still match the latest release's GitHub asset digest.
`KEYBOARD_GUIDE_DEB_FILE` may also be exported in the environment (the config
preserves the override) to use a pre-downloaded Keyboard-Guide deb; the staged
file must still match `KEYBOARD_GUIDE_SHA256`.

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
4. **CardputerZeroQ drivers** — configure the driver stack (tracking upstream `main` by default) with the
   `CPQ_*` variables; stage
   [25-cardputerzeroq](stages/25-cardputerzeroq/run.sh) builds and installs
   it. See below.
5. **EFI boot defaults** — `ESP_PARTITION`, `CPQ_EFI_ENTRY`, `CPQ_EFI_VIDEO` and
   `CPQ_EFI_TIMEOUT` are forwarded to the upstream CardputerQ installer (called
   by stage [25-cardputerzeroq](stages/25-cardputerzeroq/run.sh)) and verified by
   stage [26-efi-boot](stages/26-efi-boot/run.sh). See below.
6. **APPLaunch launcher** — configure the pinned launcher source or a
   prebuilt package with `LAUNCHER_*`; stage
   [27-launcher](stages/27-launcher/run.sh) builds/installs it, installs the
   latest CardputerZero app releases defined in `stages/27-launcher/apps.tsv`, and enables
   the kiosk startup path. See below.
7. **SE0 SPI devcfg** — the pinned Arduino `devcfg_SPI.mbn` and
   `rawprogram*.xml` mapping are installed by stage
   [28-devcfg](stages/28-devcfg/run.sh); see
   [SE0 SPI devcfg](#se0-spi-devcfg-stage-28-devcfg). Do not replace the
   payload without updating `CPQ_DEVCFG_SPI_SHA256`.

Avoid `apt-get upgrade` here: the official image is a vendor-tested package
set. Install only what you need.

### CardputerZeroQ drivers

Stage [25-cardputerzeroq](stages/25-cardputerzeroq/run.sh) runs between
customization and cleanup. It sparse-fetches `m5stack-linux-dtoverlays`
at `CPQ_REF` (default `main`, so each build gets the latest upstream commit;
the resolved commit is recorded as `CPQ_COMMIT` in `/etc/buildinfo`; set
`CPQ_REF` to a full commit for a reproducible build; the `cpQ` branch was
merged into `main`) on the host, mounts the rootfs and the ESP at
`$ROOTFS_MNT/boot/efi`, and runs the upstream
`modules/CardputerQ/install.sh --no-deps` inside the arm64 chroot against the
image's own kernel headers (`linux-headers-<kver>` from the Arduino apt
repo), so the modules' `vermagic` matches the kernel the image boots. The
same upstream installer is the online installer on a booted CardputerQ; the
pipeline only supplies mounted filesystems, build dependencies and the
image-build wrapper. It needs network on the host for the git fetch and
inside the chroot for `apt-get`.

> **Naming:** upstream calls the platform **Cardputer.Q** and its module
> directory is `modules/CardputerQ/`. This pipeline keeps **CardputerZeroQ**
> for the product, stage and EFI names: stage `25-cardputerzeroq`, the `CPQ_*`
> config keys, `cardputerzeroq.conf`,
> `qrb2210-arduino-imola-cardputerzeroq.dtb`, and the boot-entry title.

The sparse checkout fetches only the modules stage 25 builds:
`modules/CardputerQ`, `modules/tca8418-1.0`, `modules/jd9852a`,
`modules/bq27220-1.0`, `modules/imu-1.0` and `modules/m5pmic`.

Optional local backports under `stages/25-cardputerzeroq/patches/` are
applied to the fetched commit before the build and recorded as `CPQ_PATCHES`
in `/etc/buildinfo`; currently there are none (`CPQ_PATCHES=none`). The
previous 7.2.11 `pm4125_codec_free` guard against a repeated `hw_free` on a
DAPM-driven route change was merged upstream (commit
`43ca211f42451d2bb75052a05616954ff748b6c8`, included in `main`);
upstream `modules/CardputerQ/audio/kernel/pm4125.c` already returns early
when no stream is attached and clears `sruntime` after removal.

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

Instead of reimplementing each upstream install step, stage 25 mounts the
rootfs **and the ESP at `/boot/efi`** and runs the upstream
`modules/CardputerQ/install.sh --no-deps` inside the chroot. The same installer
is the online installer on a booted CardputerQ:

- `install.sh` loops the target kernels and builds/installs the M5IO-HUB
  modules, TCA8418 keypad, JD9852A panel, BQ27220 fuel gauge, BMI270/BMM350
  IMU drivers plus firmware, M5PMIC, and PM4125/WCD MBHC audio overrides and
  audio userspace; it cleans module objects between kernels, runs `depmod`
  and verifies every module's vermagic.
- It installs DT overlays, udev rules, UAPI header and userspace tools,
  removes the Raspberry Pi-only `tca8418_m5stack.dtbo` (the QRB2210 keypad
  node lives in `cardputerq-overlay.dts`), enables `cpq-audio-gpio.service`
  offline, and then runs `scripts/install-system.sh`.
- `scripts/install-system.sh` merges/validates the DTB, installs it on the
  ESP, updates `/etc/kernel/cmdline`, derives the driver systemd-boot entry,
  sets `loader.conf` default/timeout, installs `cardputerzeroq-boot-mode` and
  (online) updates systemd-boot EFI variables when writable.
- `ROOTFSPATH=/` plus the ESP mounted at `/boot/efi` makes the chroot install
  exercise the same paths as an online run; online `install.sh` additionally
  checks/installs missing build dependencies and uses `systemctl`/`bootctl`.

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

The upstream installer also merges and validates the boot kernel's stock DTB
(`/usr/lib/linux-image-<kver>/qcom/qrb2210-arduino-imola.dtb` +
`qrb2210-arduino-imola-video_sound-usbc.dtbo` + `cardputerq-overlay.dtbo` +
`jd9852a.dtbo`), installs it on the ESP, derives the driver systemd-boot
entry from the stock entry, appends the kernel `video=` option, installs
`cardputerzeroq-boot-mode` and enables the audio service. The pipeline's
stage 26 only verifies the resulting ESP layout and records the EFI
provenance; see [EFI boot scheme](#efi-boot-scheme).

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

The upstream [CardputerQ installer](https://github.com/m5stack/m5stack-linux-dtoverlays/tree/main/modules/CardputerQ)
(`install.sh` + `scripts/install-system.sh`) owns the boot scheme; the same
code path runs online on a booted CardputerQ and offline inside stage 25's
chroot after the pipeline mounts rootfs + ESP:

- Merges the boot kernel's stock DTB, video/sound overlay,
  `cardputerq-overlay.dtbo` and `jd9852a.dtbo`, validates the result, and
  installs it as `/dtb/qcom/qrb2210-arduino-imola-cardputerzeroq.dtb` on the
  ESP.
- Creates `/loader/entries/cardputerzeroq.conf` from the stock boot-kernel
  entry, with title `Debian GNU/Linux 13 (trixie) - CardputerZeroQ`,
  `options` extended by `CPQ_EFI_VIDEO` (default
  `video=DSI-1:320x170-16`) and
  `devicetree /dtb/qcom/qrb2210-arduino-imola-cardputerzeroq.dtb`; the stock
  entry is left untouched.
- Requires the ESP's stock `qrb2210-arduino-imola.dtb` and
  `qrb2210-arduino-imola-video_sound-usbc.dtbo` to be byte-identical to the
  rootfs kernel package copies the merged DTB is built from, and validates
  the entry name/timeout/video token.
- Appends `CPQ_EFI_VIDEO` once to `/etc/kernel/cmdline` (so later
  `kernel-install` entries also get the 16bpp fbdev) and to the driver entry
  options.
- Sets `/loader/loader.conf` default/timeout; online it also updates the
  systemd-boot EFI variables when efivarfs is writable.
- Installs `/usr/local/bin/cardputerzeroq-boot-mode`.

Stage [26-efi-boot](stages/26-efi-boot/run.sh) mounts the ESP read-only and
rootfs, verifies the layout above (including `/etc/kernel/cmdline` and the
stock fallback), and appends
`CPQ_EFI_DTB`, `CPQ_EFI_ENTRY`, `CPQ_EFI_VIDEO`, `CPQ_BOOT_TIMEOUT` and
`CPQ_STOCK_ENTRY` to `/etc/buildinfo`; it does not modify the ESP.

**Q 16bpp RGB565 fbdev.** With the default
`CPQ_EFI_VIDEO="video=DSI-1:320x170-16"` (forwarded to the upstream
installer), both `/etc/kernel/cmdline` and the driver entry's kernel command
line ask the `msm_dpu` DRM fbdev for 16bpp RGB565 (`/dev/fb0` 320x170,
stride 640, smem 110592). The Q DPU scans RGB565 directly, so Cardputer Zero
applications such as cpzcat run without a virtual framebuffer, relay or GPU
conversion; APPLaunch/LVGL 9.5 and Keyboard-Guide adapt to the 16bpp fbdev.
The connector/mode (`DSI-1`, `320x170`) must match the Q panel; set
`CPQ_EFI_VIDEO=""` to keep the upstream 32bpp XRGB8888 fbdev (Q-native apps
that hardcode 32bpp/XRGB8888 must query `FBIOGET_VSCREENINFO` instead of
assuming the format). With `CPQ_EFI_VIDEO=""`, stage 26 rejects any leftover
`video=` token in the driver entry or `/etc/kernel/cmdline`; remove a stale
token if rebuilding over an image that previously used one. Verified on Q
(`7.2.11-arduino1+`) on 2026-12-25.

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

> **NVRAM caveat:** the image build configures the image files only; it
> cannot clear EFI variables already stored on a previously used device. If
> the device has an old `LoaderEntryDefault`/`LoaderConfigTimeout`, run
> `cardputerzeroq-boot-mode driver` once after flashing (or select the
> CardputerZeroQ entry in the boot menu) to normalize the default.

Only the boot kernel from `info.json` is merged into a DTB (extra
`CPQ_KVERS` kernels get modules only); changing `UPSTREAM_VERSION` or the
boot kernel may require rebuilding the merged DTB and boot entry. The stock
DTB and stock entries are never edited.

### SE0 SPI devcfg (stage 28-devcfg)

CardputerQ wires the M5IO-HUB to **SE0 (QUP0)** as SPI. The stock UNO Q
`devcfg` programs SE0 as I2C before Linux boots, so the kernel SPI controller
fails with `geni_spi 4a80000.spi: Invalid proto 3` (probe error `-22`). The
M5IO-HUB, TCA8418 keypad, backlight and M5IO GPIO then never probe: the
device boots to a shell and APPLaunch starts, but the panel stays dark,
`cpq-audio-gpio.service` fails with `MIC_EN line not found`, and APPLaunch
logs `No keyboard device found`. The QUP firmware and devcfg are vendor-signed,
so the supported fix is Arduino's `devcfg_SPI.mbn` mapped to `devcfg_a` and
`devcfg_b`.

Stage [28-devcfg](stages/28-devcfg/run.sh) runs after stage 27 and before
`30-clean`/`40-repack`:

- copies the pinned `stages/28-devcfg/files/devcfg_SPI.mbn`
  (SHA256 `1fc502a99c7478f74b53496f3efe6bd6a50f0951bde670c741e1df9bb5b85c5d`)
  to `flash/devcfg_SPI.mbn`;
- rewrites only the `filename` attribute of the `devcfg_a` and `devcfg_b`
  `<program>` entries in `flash/rawprogram*.xml` (the current upstream image
  ships `rawprogram0.xml`; older layouts also ship `rawprogram0.nouser.xml`,
  which is patched when present);
- leaves stock `flash/devcfg.mbn`, every other flash file, partition offset
  and `boot.img`/`qupfw`/U-Boot unchanged.

`apply-devcfg.py` implements apply/verify and is covered by
`tests/devcfg-fixtures.sh`; `tests/verify-devcfg.sh` verifies the extracted
flash payload; `size-report.sh` records the devcfg files and mappings.
Because `flash/` is repacked into the tar, flashing the full image writes
`devcfg_a`/`devcfg_b` from the SPI payload. If only the disk images are
flashed, or an older image is used, the device keeps the stock I2C devcfg and
the same `Invalid proto 3` failure remains: flash the full SPI image or write
`devcfg_SPI.mbn` to both devcfg partitions. Provenance, the exact payload and
on-device verification commands are in
[stages/28-devcfg/README.md](stages/28-devcfg/README.md).

### APPLaunch launcher

Stage [27-launcher](stages/27-launcher/run.sh) runs after the driver and EFI
stages. It installs the CardputerZero APPLaunch launcher (the `launcher`
repository) as the device UI and, in kiosk mode, the CardputerQ first-boot flow
(LaunchWizard: keyboard guide → account/password setup → APPLaunch handoff,
plus the pinned Keyboard-Guide release deb). Unlike pi-gen, which consumes a
prebuilt release deb, this pipeline builds the arm64 package from the **pinned
launcher commit** by default; a prebuilt `.deb` can be used instead for testing
or once a release contains the required CardputerQ support.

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
`0.6.112+cpq.2b9281f`, matching commit `2b9281f`; bump both together).

**Prebuilt override.** Set either `LAUNCHER_DEB_FILE` (absolute or relative to
the repo root) or `LAUNCHER_DEB_URL` + `LAUNCHER_SHA256`; set
`LAUNCHER_VERSION` to the package's `Version`. A URL is refused without a
sha256. The stage validates `Package: applaunch`, `Architecture: arm64` and the
version before installing (`LAUNCHER_VERSION` is required for all acquisition
paths).

**Keyboard-Guide (pinned release deb).** In kiosk mode the stage obtains the
keyboard tutorial from the pinned `CardputerZero/Keyboard-Guide` v1.0.1 release
asset (`m5cardputerzero-keyboard-guide_1.0.1_m5stack1_arm64.deb`) instead of
building it from source. `KEYBOARD_GUIDE_URL` is downloaded on the host and
verified against `KEYBOARD_GUIDE_SHA256` (cached under
`work/keyboard-guide-deb/`); `KEYBOARD_GUIDE_DEB_FILE` can point at a local
copy, which must match the same SHA256. The package name, `arm64`
architecture and `KEYBOARD_GUIDE_VERSION` are validated before it is staged
into the chroot as `keyboard-guide.deb`. LaunchWizard's Q keyboard-guide marker
expects `/usr/share/APPLaunch/bin/M5CardputerZero-Keyboard-Guide` and
`/usr/share/Keyboard-Guide/audio`; the deb also adds
`/usr/share/APPLaunch/applications/keyboard-guide.desktop`. Release v1.0.1
hardcodes CardputerZero's `/dev/input/by-path/platform-3f804000.i2c-event`;
Q's TCA8418 keyboard is the SPI by-path in `KEYBOARD_GUIDE_DEVICE`, so
LaunchWizard passes `KEYBOARD_GUIDE_KEYBOARD_DEVICE` for the first-boot guide
and Stage 27 rewrites the desktop `Exec` to
`/usr/bin/env KEYBOARD_GUIDE_KEYBOARD_DEVICE=<value> /usr/share/APPLaunch/bin/M5CardputerZero-Keyboard-Guide`
(`APPLaunch`'s desktop Exec policy allows absolute `/usr/bin/env` and the
argument has no shell metacharacters; the guide uses its evdev modifier
fallback on Q). Kiosk mode requires `KEYBOARD_GUIDE_ENABLE=yes`;
`LAUNCHER_KIOSK=no` skips it.

**CardputerZero applications (latest GitHub releases).** In both kiosk and
desktop mode stage 27 also installs the 13 CardputerZero apps that the
upstream 20261109 image does not ship: Recorder, Compass, Camera, FactoryTest,
Files, Music, IR-Chat, Piano, IR-Remote, Cap CC1101 SubG-Chat/NFC and Cap
LoRa-1262/GPS (Keyboard-Guide is already installed above). On **every build**
stage 27 queries each app's GitHub repository for its latest non-prerelease
release (`/repos/<owner>/<repo>/releases/latest`), selects the single
`*_m5stack1_arm64.deb` asset matching the manifest's asset prefix, downloads
it into `work/cardputerzero-apps` (or `LAUNCHER_APPS_CACHE_DIR`), and verifies
the GitHub SHA256 digest when the API provides one. `GH_TOKEN` or
`GITHUB_TOKEN` authenticates the API calls; without a token GitHub's
anonymous 60/hour limit applies. The manifest
[stages/27-launcher/apps.tsv](stages/27-launcher/apps.tsv) defines each app's
package name, GitHub repository, asset prefix, installed binary and desktop
entry, so the build fails if the latest release no longer matches that
contract. It never falls back to a previous release. It also fails if the
downloaded package's `Package`, `Version` or
`Architecture: arm64` is wrong. Inside the chroot it re-verifies the staged
files,
refuses any payload that would overwrite an `applaunch` or Keyboard-Guide
file, and installs them with `apt-get install --no-install-recommends` so apt
resolves the missing runtime dependencies from the image's repositories
(`libfmt10`, `libcjson1`, `libcamera0.8`/`libcamera-ipa`,
`ffmpeg`, `pulseaudio-utils`, `libiperf0`, `liblirc0t64`, `libserialport0`,
`libsctp1`, `sysbench`, `stress-ng` and `fio`). Camera and FactoryTest need
`libcamera0.8`, which the image only has in `trixie-backports`; the stage
runs `apt-get update` and first installs `libcamera-ipa/trixie-backports`
with `--no-upgrade`, so the IPA ABI matches and no unrelated preinstalled
package is upgraded. On the 20261109 image this adds roughly 97 packages
(about 168 MiB installed, mostly ffmpeg's dependencies).

The two Cap-CC1101 packages declare Raspberry Pi-only `raspi-utils-dt` /
`raspi-utils-core` dependencies, while their arm64 binaries only need
`libgpiod`. Stage 27 builds and installs an empty compatibility provider
`cardputerq-raspi-utils-compat` (`0~unoq1`, `Provides: raspi-utils-dt,
raspi-utils-core`) so apt and dpkg stay consistent without installing
Raspberry Pi utilities. Before the app transaction the installer snapshots
the installed package versions; afterwards it fails if any preinstalled
package was removed or changed version (only the app packages and the compat
provider are exempt), or if the app packages are not `install ok installed`
at the versions recorded by the build, the binary is not executable, the desktop entry is
missing or does not reference the binary, `applaunch` is no longer held,
`dpkg --audit` reports an unfinished state, or `apt-get check` finds broken
dependencies. The three sudo-backed apps (Cap CC1101 NFC, SubG-Chat and Cap
LoRa-1262-GPS) ship `%gpio` sudoers rules and the FactoryTest package's
polkit rules use its `factory-test` group; stage 27 creates both system
groups and adds only the launcher user, so the packaged rules work on UNO Q
without a broad sudo grant. It logs
`CardputerZero apps: N packages from <manifest>` and
`CardputerZero apps installed: N packages`, and records `LAUNCHER_APPS`
(the resolved `pkg=version,...` for that build), `LAUNCHER_APPS_MANIFEST_SHA256`
(the SHA256 of the app definitions manifest, not the resolved versions) and
`LAUNCHER_APPS_COMPAT` in `/etc/buildinfo`. The apps are not self-updated on
the device; a new build resolves the latest releases again and records them
in `/etc/buildinfo`. The app binaries' runtime behaviour on UNO Q hardware
(in particular the Cap-CC1101/LoRa radio paths behind the sudo helpers and
FactoryTest's hardware probes) still needs on-device acceptance.

**Install and startup.** Stage 27 mounts the rootfs and the separate home
partition (`HOME_PARTITION`, mounted at `/home/arduino/`), then runs
the installer inside the arm64 chroot. The package and helper scripts are
staged in a private root-only directory under the image's `/tmp` and removed
afterwards; an existing `/tmp` is kept at `1777` (never `install -d -m 0755`).
The home partition is mounted at its real mountpoint, so the package's
per-user enable link
(`/home/arduino/.config/systemd/user/default.target.wants/APPLaunch.service`)
and the launcher's settings (`~/.config/cardputerzero/config.json`) persist on
`disk-sdcard.img3` rather than being shadowed by the home mount. The stage:

- normalizes the upstream 1001:1001 ownership of `/`, `/etc` and `/usr` to
  `root:root` (modes preserved; `/home` and user data are never touched). The
  upstream layout otherwise makes `systemd-tmpfiles` and `urm.service` abort
  with `Detected unsafe path transition / (owned by 1001) -> /run (owned by
  root)`; the platform-marker helper is still run in verify mode afterwards;
- writes `/etc/applaunch/platform` (`cardputerq`, root:root 0644 in a
  root:root 0755 directory) before `dpkg -i`, so the shared package knows it
  is on UNO Q and skips Raspberry Pi ADB migration/first-boot logic;
- installs `/etc/tmpfiles.d/applaunch-power.conf` before `dpkg -i` so the
  postinst's immediate tmpfiles application uses the UNO Q `gpiod` rule;
- keeps `/var/cache/APPLaunch/updates/installed.deb` (root:root 0600 in a
  root:root 0700 `updates/` directory) for the launcher's rollback/update
  path;
- repairs only the managed per-user enable link: an existing `.config` mode
  (for example `0700`) and existing user content are preserved, only missing
  directories are created, the home mount root and parent directories must be
  owned by the launcher UID/GID and traversable, parent symlinks escaping the
  home are refused, and an unknown symlink, regular file or foreign link
  target fails without being overwritten (`chown -h` is used for the link);
- enables `APPLaunch.service` (the package's user unit) only for UID 1000
  through linger, so it starts from `default.target` without a desktop login;
- in kiosk mode (`LAUNCHER_KIOSK=yes`, the default) runs the offline LightDM
  state machine (`lightdm-state.sh`): an installed, unmasked LightDM is first
  disabled with `systemctl --root=/ disable lightdm.service` and all managed
  enable links (`display-manager.service` aliases and `*.wants/` /
  `*.requires/` links) are then removed explicitly, because systemd 255 can
  return success from `disable` while leaving them in place. With
  `LAUNCHER_MASK_LIGHTDM=yes` (default) it then creates the persistent
  top-level mask `/etc/systemd/system/lightdm.service -> /dev/null`; with
  `no` it only disables. A valid pre-existing mask is preserved (`state=masked`,
  `premasked=yes`, no disable/unmask), `mask=no` never creates or removes one,
  an absent LightDM is recorded as `absent`, and unknown/corrupt top-level
  units, runtime masks, unrecognized aliases, other display managers,
  unknown/custom SysV paths or unsafe external dependencies fail the build
  instead of being deleted. Debian trixie's package-managed SysV layout
  (`/etc/init.d/lightdm` plus package-managed `/etc/rc0..6.d/[SK]##lightdm`
  links; Debian defaults are K01 in rc0/1/6 and S30 in rc2-5) is recognised
  as managed and verified: the installed native `lightdm.service` makes
  `systemd-sysv-generator` skip its own unit, so disable/mask remains
  effective; those package-owned files are left in place. LightDM autologin
  settings in `lightdm.conf`/`lightdm.conf.d` (including vendor
  `/usr/share/lightdm/lightdm.conf.d`) are reported as neutralized while
  LightDM is disabled/masked/absent and are not deleted; independent TTY or
  serial autologin (getty units/drop-ins or `inittab`) still fails the kiosk
  build. `default.target` is set to `multi-user.target` (equivalent relative
  targets are resolved and accepted during verification);
- installs the Q permission model: creates system groups `cpq-network` and
  `cpq-rfkill` (only the launcher user is added), ensures the launcher user
  is in the upstream `audio`, `video`, `input` and `gpiod` groups, installs
  `/etc/polkit-1/rules.d/49-cpq-network.rules` (the four NetworkManager
  actions for `cpq-network`) and `/etc/udev/rules.d/99-cardputerq-rfkill.rules`
  (`/dev/rfkill` group `cpq-rfkill` mode 0660);
- orders `user@1000.service` after `local-fs.target` and
  `cpq-audio-gpio.service` (`After` and `Wants`), and adds the
  `/etc/systemd/system/cpq-audio-gpio.service.d/40-cpq-timeout.conf` drop-in
  with `TimeoutStartSec=30s` so a wedged GPIO helper cannot hold up the user
  manager;
- installs a udev rule granting the `video` group write access to the panel
  backlight (`/sys/class/backlight/4a80000.spi:spidev@0:backlight`) and the
  `/etc/tmpfiles.d/applaunch-power.conf` override using the UNO Q `gpiod`
  group instead of CardputerZero's `gpio` group;
- applies the Q first-release update lock: `apt-mark hold applaunch` and a
  `/etc/systemd/system/applaunch-updater.service -> /dev/null` mask when the
  package ships that unit (the updater that touches `applaunch`). The
  AppStore/apps updater and normal system security updates are left alone;
  the image does not implement `X-APPLaunch-CardputerQ` or OTA;
- in kiosk mode installs the pinned Keyboard-Guide deb with `dpkg -i` after
  `applaunch` (validated payload, SHA256 and dependencies `libc6`,
  `libstdc++6`, `libgcc-s1`, `libpulse0`; the Q image already ships
  `libpulse0`). A preflight refuses any member already owned by `applaunch`
  (the deb only adds its binary, `keyboard-guide.desktop` and
  `/usr/share/Keyboard-Guide/audio`); failures print `dpkg --audit` and
  dependency status and abort. The stage verifies the binary is executable,
  the audio directory and desktop file exist, and `applaunch` remains
  installed and held; it then patches the desktop `Exec` with the Q keyboard
  node env so manual re-launch from APPLaunch reads the TCA8418 event node;
- resolves and installs the 13 CardputerZero apps defined in
  `stages/27-launcher/apps.tsv` from their repositories' latest releases,
  with their missing runtime dependencies
  (including `libcamera0.8`/`libcamera-ipa` from `trixie-backports`), the
  Cap-CC1101 raspi-utils compatibility provider, and the app-required `gpio`
  and `factory-test` groups; see the app subsection above;
- in kiosk mode installs `cardputerq-console-gui.service` (oneshot
  `chvt 9` + `KDSETMODE(KD_GRAPHICS)` on `/dev/tty9`, enabled in
  `multi-user.target.wants` and ordered before `user@1000`/LaunchWizard) and
  the APPLaunch user-unit drop-in
  `/usr/lib/systemd/user/APPLaunch.service.d/10-cardputerq-device.conf`
  (`LV_LINUX_FBDEV_DEVICE=/dev/fb0`,
  `LV_LINUX_KEYBOARD_DEVICE=<KEYBOARD_GUIDE_DEVICE>`). This restores the
  pre-OOBE CardputerQ APPLaunch startup method: without the VT9 graphics
  switch the kernel VT keyboard handler consumes keys and the fbcon
  cursor/terminal paints over the GUI. Stage 20 installs the `kbd` package
  (for `/usr/bin/chvt`), which the 20261109 upstream image no longer ships;
- in kiosk mode configures the Q first-boot account: `arduino` (UID 1000) gets
  the factory password `arduino` through `chpasswd -c SHA512` and its aging is
  normalized with `chage -d 1 -M 99999 -I -1 -E -1 arduino`. Day 1
  (1970-01-02) is used instead of the build date because the device clock can
  be earlier than the build date, and the upstream `sp_lstchg=0` would make
  `user@1000` PAM fail with `expired password for user arduino (root
  enforced)`. The installer verifies `passwd -S` reports `P`, `chage -l` does
  not say the password must be changed, and the shadow fields are a real
  crypt hash with last-change > 0 and no expiry/inactivity;
- in kiosk mode installs `/usr/lib/systemd/system/LaunchWizard.service`
  (root:root 0644, no Plymouth/LightDM dependencies; `After=local-fs.target
  systemd-user-sessions.service cpq-audio-gpio.service user@1000.service`,
  `Wants=cpq-audio-gpio.service`, `ExecStart=/usr/share/APPLaunch/bin/LaunchWizard`,
  `WantedBy=multi-user.target`), enables it through
  `/etc/systemd/system/multi-user.target.wants/LaunchWizard.service ->
  /usr/lib/systemd/system/LaunchWizard.service`, and never masks/overrides it
  in `/etc/systemd/system`. It creates `/var/lib/LaunchWizard` (root:root 0700)
  with root:root 0600 `run-oobe` and `run-keyboard-guide` markers, removes any
  stale `rootfs-expansion-attempted`/`account-migration.state`, and never
  creates Raspberry Pi OOBE markers;
- leaves Arduino's `adbd` configuration untouched: it preserves `/adb_keys`
  across `dpkg -i` and restores it by copying back the recorded backup, with
  an EXIT trap on failure. The before/after state records type, owner, mode,
  symlink target or content hash (never raw key content), and the stage fails
  if anything changed. Only CardputerZero's `cardputer-adb-hotplug` unit and
  links are removed; `adbd.service` is never disabled;
- rewrites `/etc/buildinfo` idempotently (no duplicate keys on rerun) with
  `LAUNCHER_PACKAGE`, `LAUNCHER_VERSION`, `LAUNCHER_SHA256`,
  `LAUNCHER_SOURCE`, `LAUNCHER_REPO`, `LAUNCHER_COMMIT`, `LAUNCHER_USER`,
  `LAUNCHER_KIOSK`, `LAUNCHER_MASK_LIGHTDM`, `LAUNCHER_PLATFORM`,
  `LAUNCHER_LIGHTDM_STATE`, `LAUNCHER_LIGHTDM_PREMASKED` and
  `LAUNCHER_ADBD_{BEFORE,AFTER}` / `LAUNCHER_ADB_KEYS_{BEFORE,AFTER}` plus
  `LAUNCHER_FIRSTBOOT` (`launchwizard`, or `none` with `LAUNCHER_KIOSK=no`)
  and `LAUNCHER_KEYBOARD_GUIDE_VERSION` (`KEYBOARD_GUIDE_VERSION`, or `none`),
  plus `LAUNCHER_APPS` (`pkg=version,...`), `LAUNCHER_APPS_MANIFEST_SHA256`
  and `LAUNCHER_APPS_COMPAT`.

`LAUNCHER_KIOSK=no` installs the package, platform marker, Q groups/rules,
audio timeout, update lock, user link and the same CardputerZero apps
but leaves LightDM, `default.target`, linger and the user-manager ordering
untouched; `LAUNCHER_LIGHTDM_STATE` is recorded as `unchanged` after
comparing against the pre-existing mask state. It also skips the
LaunchWizard first-boot flow, Keyboard-Guide and the factory password/aging
setup, and records `LAUNCHER_FIRSTBOOT=none` /
`LAUNCHER_KEYBOARD_GUIDE_VERSION=none`.
Switching an existing work image from kiosk to desktop (or vice versa) should
start from a clean baseline; the `no` switch is not a rollback mechanism.

**Q first-boot flow.** With `LAUNCHER_KIOSK=yes` the device boots into
`LaunchWizard.service` rather than directly into APPLaunch. The Q-specific flow
starts with the Q graphical console setup (`cardputerq-console-gui.service`
runs `chvt 9` and sets `KD_GRAPHICS` on `/dev/tty9`, and LaunchWizard repeats
the same `ExecStartPre` guard), so the kernel VT keyboard handler and fbcon
cursor do not consume keys or show a terminal over the panel; the one-shot
Keyboard-Guide runs first (consuming `run-keyboard-guide`),
then LaunchWizard configures the `arduino` account (password; the account name
stays `arduino`), then hands the display off to APPLaunch (starting/re-enabling
the UID 1000 user service). LaunchWizard stops APPLaunch before drawing and
runs after `user@1000.service` and `cardputerq-console-gui.service`, so the
user manager is ready for the user-scoped stop/start and the panel VT is
already in graphics mode; `Restart=on-failure` with `StartLimitInterval=0`
matches the handoff exit-code contract. It treats `arduino/arduino` as factory
state, skips all Zero-only pieces (account migration, desktop/LightDM setup,
`raspi-config`/rootfs expansion and `piwiz`), and disables its own unit after a
successful first boot. Keyboard-Guide uses its Q evdev fallback on the TCA8418
node for both the first-boot run and the patched APPLaunch desktop entry. No
Raspberry Pi OOBE artifacts are installed: there is
no `piwiz` autostart, no `99-cardputerzero-firstboot.conf`/
`50-launchwizard-autologin.conf` LightDM autologin configuration, no
Raspberry Pi `userconfig` service, and no partition resizing. Run
`tests/verify-launcher.sh` (root) after a build to check the package, platform
marker, top-level ownership, groups/rules, LightDM state, user link,
LaunchWizard unit/markers and Keyboard-Guide, the arduino factory account, ADB
preservation, update lock and provenance. It also checks the console-gui
unit/link and the fb0/TCA8418 environment on the LaunchWizard/APPLaunch units.

When `LAUNCHER_ENABLE` / `CPQ_ENABLE` is not `yes`, `verify-launcher.sh`,
`verify-driver.sh`, `verify-efi.sh` and `verify-devcfg.sh` fail by default
instead of reporting a skipped product stage as verified. Pass
`--allow-disabled` or `VERIFY_ALLOW_DISABLED=1` only for an intentional skip;
the full-build workflow asserts that stages 25/26/27/28 actually ran.

`verify-launcher.sh --require-q-capabilities` (or
`VERIFY_REQUIRE_Q_CAPABILITIES=1`) additionally requires the installed package
to carry the concrete Q updater guards
(`ConditionPathExists=!/etc/applaunch/platform` and the updater script's
marker fail-closed branch). It is off by default for standalone runs so an
older launcher pin can still be verified with an explicit opt-out; the
full-build workflow passes it explicitly, and the pinned `LAUNCHER_REF`
always carries the Q-capable package payload.

> **Hardware dependency:** the launcher auto-detects the CardputerQ hardware
> through its compiled `cpos` defaults (SPI keyboard, `fb_lcd`/`/dev/fb0`
> panel, SPI backlight and `m5io-hub-gpio`). Those devices only exist when
> the merged DTB from stages 25/26 is booted **and** the SE0-SPI devcfg from
> stage 28 is programmed (`devcfg_a`/`devcfg_b`). With the stock devcfg the
> SPI controller fails with `Invalid proto 3`, so the backlight, keyboard and
> M5IO GPIO do not exist and APPLaunch has no display/input even though it
> uses `/dev/fb0`; the stock boot entry has no JD9852 panel or M5IO hub
> either.
>
> **ADB caveat:** do not use APPLaunch's Settings → ADB toggle on UNO Q
> without testing: the bundled CardputerZero helper targets the RPi USB
> gadget and can change `adbd.service` state. The image build itself leaves
> `adbd` alone.
>
> **Desktop fallback:** to return a flashed image to LightDM/desktop on the
> device, first remove the persistent mask if present
> (`sudo systemctl unmask lightdm.service`; `mask=no` images have none), then
> run `sudo systemctl set-default graphical.target`,
> `sudo systemctl enable lightdm.service` and remove
> `/var/lib/systemd/linger/arduino` and
> `/home/arduino/.config/systemd/user/default.target.wants/APPLaunch.service`;
> optionally `sudo apt-mark unhold applaunch` and remove the
> `applaunch-updater.service` mask only when moving to a supported update
> path. The package's native LightDM unit and managed SysV files are still
> present; check/remove any LightDM autologin configuration first if
> automatic desktop login is not desired. To rebuild the desktop variant
> instead, start from a clean baseline with `LAUNCHER_KIOSK=no` (do not flip
> the switch on an already-modified rootfs and treat it as a rollback).

## Output and artifact

Every build writes to `dist/`:

```
dist/unoq-product-20261109-806.tar.zst
dist/unoq-product-20261109-806.tar.zst.sha256
dist/info.json
dist/SHA256SUMS
```

The standard CI output is the `unoq-image-mask-<yes|no>` Actions artifact (the
full-build matrix runs both LightDM modes; the `ci.yml` self-hosted job still
uses `unoq-image`). It contains the whole `dist/` directory (the 2.5 GB image
plus metadata), uses `compression-level: 0` because the image is already
zstd-compressed, and is kept for 30 days. Download it with:

```bash
gh run download <run-id> -n unoq-image-mask-yes
```

Actions artifacts are limited to 10 GiB each; the current image is well below
that. GitHub Release assets are limited to 2 GiB per file, so publishing the
image as a release asset requires splitting it (see `docs/design.md`).

The archive still carries the upstream layout, including the ESP
(`disk-sdcard.img1`, modified by stage 25/upstream installer), the rootfs (`disk-sdcard.img2`)
and home (`disk-sdcard.img3`, modified by stage 27 to add the launcher user's
systemd enable link), plus the `flash/` programming set with `devcfg_a`/
`devcfg_b` mapped to the SPI `devcfg_SPI.mbn` by stage 28. The result can be
flashed with Arduino's tool:

```bash
arduino-flasher-cli flash dist/unoq-product-20261109-806.tar.zst
```

> **Devcfg requirement:** the full-image flash must include the `flash/`
> directory so `devcfg_a`/`devcfg_b` receive `devcfg_SPI.mbn`. A flash that
> only writes the disk images (or an image built before stage 28) leaves the
> stock I2C devcfg in place; the device then boots with a black panel, no
> keyboard and `geni_spi 4a80000.spi: Invalid proto 3`. See
> [SE0 SPI devcfg](#se0-spi-devcfg-stage-28-devcfg).

To let the flasher discover your own index while serving `dist/` over HTTP:

```bash
python3 -m http.server 8000 -d dist &
ARDUINO_FLASHER_ADDITIONAL_URLS=http://127.0.0.1:8000/info.json \
    arduino-flasher-cli list
```

## CI

- `.github/workflows/ci.yml` runs lint and `--plan` on GitHub-hosted runners.
  `tests/lint.sh` includes the root-free stage 27 fixture tests
  (`tests/fixtures.sh`) and stage 28 devcfg fixture tests
  (`tests/devcfg-fixtures.sh`).
  Its optional build job is gated behind `FULL_BUILD=true` and a self-hosted
  runner.
- `.github/workflows/full-build.yml` runs the whole pipeline on a
  GitHub-hosted runner (manual dispatch, or push to `test/full-build`) with a
  matrix over `LAUNCHER_MASK_LIGHTDM=yes` and `no`, shown in the run list as
  `build (lightdm-masked)` (disable + persistent mask, the default image) and
  `build (lightdm-disable-only)` (disable only, no mask). Each job builds the
  CardputerZeroQ drivers inside the arm64 chroot in the same pass, verifies
  them with `tests/verify-driver.sh`, cross-builds and installs APPLaunch with
  stage 27 and verifies it with `tests/verify-launcher.sh`, verifies the ESP
  boot layout with `tests/verify-efi.sh`, verifies the SPI devcfg payload and
  `devcfg_a`/`devcfg_b` mapping with `tests/verify-devcfg.sh`, and writes
  launcher, driver, EFI, devcfg, LightDM/update-lock/group, top-level
  ownership, LaunchWizard/Keyboard-Guide/account first-boot inventory,
  CardputerZero app/compat-provider status and `/tmp` status into
  `size-report-mask-<yes|no>`. Before verification it asserts that stages
  25/26/27/28 actually ran (no `SKIP` marker/`SKIP_STAGES`/disabled stage) and
  that the recorded `LAUNCHER_LIGHTDM_STATE` is `masked` for `yes` and
  `disabled` for `no`. It also asserts stage 27's ownership-normalization,
  LaunchWizard first-boot, Keyboard-Guide and `CardputerZero apps` log lines,
  and checks the size report for the manifest's app rows (including Camera,
  FactoryTest, Cap-CC1101-NFC and Cap-LoRa-1262), the compat provider,
  `LAUNCHER_APPS_COMPAT`, `LAUNCHER_FIRSTBOOT=launchwizard`,
  `LAUNCHER_KEYBOARD_GUIDE_VERSION`, the LaunchWizard unit ordering/enable
  link, first-boot markers, Keyboard-Guide version/files, `arduino` shadow
  aging/`passwd -S`, root-owned `/`, `/etc`, `/usr`, and absent Raspberry Pi
  OOBE artifacts. Builds are uploaded as `unoq-image-mask-<yes|no>` and
  `build-log-mask-<yes|no>` (retained 7 days). The workflow installs
  `device-tree-compiler` and `dosfstools` for the DTB/ESP checks and the
  aarch64 cross toolchain, `libfreetype-dev`, `libpng-dev`, `unzip` and a
  `scons` venv for the launcher build.
- The upstream 2.8 GB archive is cached with `actions/cache`, keyed by
  `config/build.conf` (which pins the upstream version/sha256 and the
  launcher ref/version); the launcher SDK/third-party source cache in
  `cache/launcher-github-source` is part of the same cache entry. The app
  definitions manifest is not part of the key: the app debs are resolved
  from GitHub on every build and are not stored in `cache/`.

## Repository

<https://github.com/OnlineCompilerEnyone/unoq-image-pipeline>

## Safety and legal notes

- Verify the upstream sha256, and keep your own pinned copy of it in
  `config/build.conf`. `info.json` alone is not a signature.
- The pipeline resets `/etc/machine-id` and SSH host keys and installs a
  first-boot `ssh-keygen -A` unit. Test SSH after flashing.
- Redistributing Arduino firmware, kernel binaries and the "Arduino" name may
  be subject to licenses/trademarks; review before publishing.
- The pipeline does not regenerate U-Boot `boot.img`, `qupfw` or replace the
  vendor kernel or stock DTB. The only vendor firmware payload it changes is
  the `devcfg` programming target: stage 28 maps `devcfg_a`/`devcfg_b` in
  `flash/rawprogram*.xml` to Arduino's `devcfg_SPI.mbn` so SE0 boots in SPI
  mode for CardputerQ; stock `flash/devcfg.mbn` stays in the archive. This
  devcfg mapping is required: without it the M5IO-HUB/backlight/keyboard do
  not probe. If you change the kernel/initramfs, update the ESP boot files
  yourself; a different boot kernel also needs a rebuilt merged DTB and boot
  entry.
- The `devcfg_SPI.mbn` payload is Arduino firmware redistributed for this
  product image; its origin, SHA256 and runtime checks are documented in
  [stages/28-devcfg/README.md](stages/28-devcfg/README.md). Review upstream
  licenses/trademarks before publishing artifacts.
- Stage `25-cardputerzeroq` mounts the ESP (`disk-sdcard.img1`) and the upstream
  CardputerQ installer adds a merged DTB, a second systemd-boot entry and
  changes `loader.conf` default/timeout so the driver scheme boots by default;
  stage `26-efi-boot` only verifies that layout and records provenance. The
  vendor bootloader, kernel, stock DTB and stock entries stay intact and the
  stock entry remains the fallback; hold a key during boot or run
  `cardputerzeroq-boot-mode stock` to select it (see
  [EFI boot scheme](#efi-boot-scheme)).
- Stage `27-launcher` modifies the home partition (`disk-sdcard.img3`) to add
  the per-user systemd enable link for `/home/arduino`; in kiosk mode it also
  normalizes `/`, `/etc` and `/usr` to root:root, installs the pinned
  Keyboard-Guide deb, sets the `arduino` factory password/aging, installs and
  enables the Q-specific `LaunchWizard.service` with `run-oobe`/
  `run-keyboard-guide` markers, disables and (by default) persistently masks
  LightDM, sets `default.target` to `multi-user.target` in the rootfs, creates
  the `cpq-network`/`cpq-rfkill` groups and polkit/udev rules, adds the audio
  GPIO timeout drop-in, holds `applaunch` for the first release and masks
  `applaunch-updater.service`. It never changes the home or rootfs filesystem
  UUIDs, never reformats or grows a partition, never disables or rewrites
  Arduino's `adbd` state (except removing CardputerZero's own hotplug unit),
  and does not write Raspberry Pi OOBE markers (`piwiz`, `99-cardputerzero`,
  `50-launchwizard`, `userconfig`); the image's first-boot markers are
  LaunchWizard's own Q markers for the keyboard guide and account setup. In
  both modes it also installs the latest releases of the 13 CardputerZero
  apps and records their versions in `/etc/buildinfo`, their apt
  runtime dependencies (about 168 MiB installed on 20261109), the empty
  `cardputerq-raspi-utils-compat` provider and the app-required `gpio` and
  `factory-test` groups (only the launcher user); it does not run
  `apt-get upgrade` and fails if any preinstalled package is removed or its
  version changes. Real acceptance still requires flashing hardware; see
  `AGENTS.md` and `docs/design.md`.
