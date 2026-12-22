# AGENTS.md

Guidance for coding agents working in this repository. Read `README.md` for
user-facing docs and `docs/design.md` for invariants and the stage contract.

## What this repo does

It derives a product image from Arduino's official UNO Q Debian image. It
does not build a distro. The pipeline downloads the pinned upstream
`tar.zst`, mounts the ext4 rootfs (`disk-sdcard.img2`), customizes it in an
arm64 chroot, builds and installs the CardputerZeroQ drivers in a second
chroot pass, adds a merged DTB and a second systemd-boot entry on the FAT32
ESP (`disk-sdcard.img1`), builds and installs the CardputerZero APPLaunch
launcher (updating the home partition `disk-sdcard.img3` for its per-user
service link), cleans the rootfs, and repacks it in the upstream tar layout.

The vendor bootloader (systemd-boot/ABL/U-Boot/firehose/QDL XML), partition
layout, kernel, stock DTB and stock boot entries are vendor-owned and must
stay intact. Stage 26 only adds a new DTB and entry and switches
`loader.conf` default/timeout; the stock entry remains the fallback.

## Layout

- `build.sh`: orchestrator. Sources `config/build.conf` with `set -a`, then
  runs every `stages/<NN-name>/run.sh` in sorted order as a subprocess.
- `config/build.conf`: bash-sourced config (upstream + CardputerZeroQ +
  systemd-boot + launcher pins, product name, zstd level). Must stay valid
  shell.
- `lib/common.sh`: `log`, `warn`, `die`, `require_cmd`, `source_state`,
  `as_root`. Sourced, not executed.
- `lib/chroot.sh`: loop-mount/chroot helpers (`chroot_setup`,
  `chroot_teardown`, `chroot_run`), sourced after `lib/common.sh`. Callers
  set `SUDO=()` or `SUDO=(sudo)` and must call `chroot_teardown` from an EXIT
  trap.
- `lib/parse_release.py`: selects one release from upstream `info.json` and
  prints `KEY=value` lines for `eval`.
- `stages/00-fetch` → `10-extract` → `20-customize` → `25-cardputerzeroq` →
  `26-efi-boot` → `27-launcher` → `30-clean` → `40-repack` → `50-publish`.
- `stages/20-customize/{packages.list,files/,post-install.sh}`: the main
  places for product customization (the CardputerZeroQ driver stack is
  installed by stage 25).
- `stages/25-cardputerzeroq/{run.sh,build-in-chroot.sh,patches/}`:
  sparse-fetches the pinned `m5stack-linux-dtoverlays` `main` source
  (`modules/CardputerQ`, `modules/tca8418-1.0`, `modules/jd9852a`,
  `modules/bq27220-1.0`, `modules/imu-1.0`, `modules/m5pmic`) on the host,
  applies the local backports in `patches/`, mounts
  the rootfs, and drives the upstream `modules/CardputerQ/Makefile`
  `install-drivers` target per kernel plus `install-dtbs`, `install-rules`
  and `install-uapi` inside the arm64 chroot (`ROOTFSPATH=/` and one
  `EXTRADIR=/lib/modules/<kver>/extra/m5io`). It also merges and validates
  the boot kernel's DTB and exports it to `work/cardputerzeroq-efi/`.
  `build-in-chroot.sh` only runs inside the image chroot. Upstream calls the
  platform Cardputer.Q (module dir `modules/CardputerQ/`); the pipeline keeps
  CardputerZeroQ for the stage, product, config and EFI names.
- `stages/26-efi-boot/`: mounts the ESP (`ESP_PARTITION` =
  `disk-sdcard.img1`) and rootfs, installs the merged DTB, creates
  `/loader/entries/<CPQ_EFI_ENTRY>` from the stock boot-kernel entry, sets
  `loader.conf` default/timeout, and installs `cardputerzeroq-boot-mode` from
  `files/usr/local/bin/`. It validates the entry name/timeout, refuses to
  overwrite the stock entry, and requires the ESP stock DTB and video/sound
  overlay to be byte-identical to the rootfs copies stage 25 merged.
- `stages/27-launcher/`: obtains the launcher `.deb` on the build host
  (`build-launcher.sh` cross-compiles the pinned `LAUNCHER_REF` at
  `LAUNCHER_VERSION`; `LAUNCHER_DEB_FILE`/`LAUNCHER_DEB_URL` override), mounts
  the rootfs and the home partition (`HOME_PARTITION` = `disk-sdcard.img3`) at
  `/home/arduino`, installs the package inside the chroot with
  `install-in-chroot.sh`, and sets up kiosk startup (per-user
  `APPLaunch.service` for UID 1000, linger, no LightDM, `multi-user.target`,
  backlight udev rule, `gpiod` tmpfiles override). It leaves Arduino's
  `adbd`/`/adb_keys` untouched and removes only `cardputer-adb-hotplug`.
- `tests/`: `lint.sh` (static), `verify-image.sh` (artifact checks),
  `verify-driver.sh` (rootfs driver/EFI-bootinfo checks, needs root),
  `verify-launcher.sh` (applaunch package, home-partition user link, kiosk
  startup, LAUNCHER_* buildinfo; needs root),
  `verify-efi.sh` (ESP entries, loader.conf, merged DTB; needs root),
  `size-report.sh` (rootfs/ESP/home size + launcher/driver/EFI inventory,
  needs root).
- `work/`, `cache/`, `dist/`: git-ignored build state, upstream cache and
  output. The driver source is fetched into `work/cardputerzeroq-src`, the
  launcher source into `work/launcher-src`, the launcher SDK/third-party
  downloads into `cache/launcher-github-source`, and the merged DTB handoff
  is `work/cardputerzeroq-efi/`.

## Commands

```bash
./tests/lint.sh          # bash -n, py_compile, shellcheck -S error, exec bits
./build.sh --list        # list stages
./build.sh --plan        # resolve the pinned release over the network, no download
git ls-remote https://github.com/m5stack/m5stack-linux-dtoverlays.git main  # check CPQ_REF
git ls-remote https://github.com/CardputerZero/launcher.git refs/heads/master  # check LAUNCHER_REF
./build.sh               # full build: ~30 GiB free, sudo, arm64 binfmt
./build.sh --only 30-clean
./build.sh --from 40-repack
./tests/verify-image.sh  # after a build
./tests/verify-driver.sh # driver checks on the built rootfs (root; runs in CI)
./tests/verify-launcher.sh # APPLaunch package/link/kiosk checks (root; runs in CI)
./tests/verify-efi.sh    # ESP boot layout checks (root; runs in CI)
./tests/size-report.sh   # rootfs/ESP/home + launcher/driver/EFI inventory (root; runs in CI)
```

`make lint|plan|build|verify|clean|clean-all` wraps the same commands.

Run `./tests/lint.sh` after every change. Install `shellcheck` if it is
missing; CI runs it. `--plan` needs network access only.

Builds run only on GitHub-hosted runners, never on the developer machine.
Do not run `./build.sh` (any stage, including `00-fetch`), kernel module
builds, launcher builds or `sudo` mounts locally. To test a pipeline change, push it and run
`.github/workflows/full-build.yml` (manual dispatch or push to
`test/full-build`), then read the run logs and the `unoq-image` /
`size-report` artifacts. Local work is limited to editing, `tests/lint.sh`,
`./build.sh --list` and `./build.sh --plan`.

Stage 25 needs network on the host (pinned driver fetch) and inside the
chroot (`apt-get`); both are available on the hosted runner.
Stage 26 needs the merged DTB exported by stage 25 and loop-mounts both the
ESP and rootfs; run them together or rerun `25-cardputerzeroq` before
`26-efi-boot`.
Stage 27 needs the build host to have the aarch64 cross toolchain,
`libfreetype-dev`, `libpng-dev`, `unzip`, `pkg-config`, `dpkg-deb` and `scons`
(`parse`, `requests`, `tqdm`); `LAUNCHER_SCONS` selects the scons executable.
It also needs the home image (`HOME_PARTITION`) and network for the pinned
launcher fetch/SDK download unless a prebuilt package is configured.

## Invariants (do not break)

1. Never change the rootfs or home filesystem UUIDs. Never run `mkfs` or
   `tune2fs -U` on the images. `30-clean` asserts the rootfs UUID is
   unchanged; stage 27 must not alter the home partition's UUID.
2. Keep the tar layout: same top-level directory name and the
   `disk-sdcard.img1`/`.img2`/`.img3` file names, so
   `arduino-flasher-cli` still accepts it.
3. Keep the partition size. Growing or shrinking it requires matching QDL
   partition definition changes, which are out of scope.
4. Bump `UPSTREAM_VERSION` and `UPSTREAM_SHA256` together. Never let the
   build follow upstream `latest` silently; it lags the `releases` array.
5. No machine identity in the output: empty `/etc/machine-id`, no SSH host
   keys, no logs, apt lists or shell history.
6. No `apt-get upgrade` / `dist-upgrade` in the chroot. The upstream package
   set is vendor-tested; install only what is listed. Stage `25-cardputerzeroq`
   may install build-only deps for the driver build and must purge them unless
   `CPQ_KEEP_BUILD_DEPS=yes` (see invariant 8).
7. Build CardputerZeroQ modules against the image's own kernel headers inside
   the arm64 chroot. The boot kernel from `info.json` must always be built,
   `depmod` must run, and every installed `.ko` must pass the `vermagic` check.
8. Keep build-only toolchain packages out of the default image: stage 25
   purges the packages it added (`gcc`, `make`, `cpp`,
   `device-tree-compiler`, `linux-headers-*`, `CPQ_BUILD_PACKAGES`) unless
   `CPQ_KEEP_BUILD_DEPS=yes`. `kmod` is kept if the stage installed it because
   depmod/modinfo/modprobe are runtime tools. Do not add `libc6-dev` to the
   default build dependencies: gcc only recommends it, installing it upgrades
   the image's glibc, and kernel module builds do not need libc headers.
9. Never replace the vendor bootloader (`systemd-bootaa64.efi`), boot kernel,
   stock DTB (`/dtb/qcom/qrb2210-arduino-imola.dtb` and its overlays) or stock
   systemd-boot entries, and never change the partition layout. Stage 26 only
   adds `/dtb/qcom/qrb2210-arduino-imola-cardputerzeroq.dtb` and
   `/loader/entries/<CPQ_EFI_ENTRY>`, switches `loader.conf` default/timeout,
   and installs `cardputerzeroq-boot-mode`; the stock entry stays as the
   fallback. Never regenerate U-Boot `boot.img`.
10. Build the merged DTB only from the image's own boot-kernel DTB and
    overlays (`qrb2210-arduino-imola.dtb` + `qrb2210-arduino-imola-video_sound-usbc.dtbo`
    + `cardputerq-overlay.dtbo` + `jd9852a.dtbo`), and keep the validation
    (SE0 SPI `okay`, SE0 I2C and `encoder@58` `disabled`, `spidev@0` =
    `m5stack,m5io-hub`, `elida,jd9852` and `m5stack,bq27220-m5` present). The
    default scheme must stay switchable back to the stock entry via the boot
    menu or `cardputerzeroq-boot-mode {normal|driver|stock|status}`, without
    relying on `/etc/machine-id`. `cardputerzeroq-boot-mode` updates both
    `loader.conf` and the systemd-boot EFI variables via `bootctl`, because a
    menu-selected entry (`LoaderEntryDefault`) or timeout
    (`LoaderConfigTimeout`) overrides `loader.conf`.
11. Keep the driver source pinned. `CPQ_REF` pins
    `m5stack-linux-dtoverlays` `main` (currently
    `ccc84b6392e4f37fa037205e7aa942042770f451`; the `cpQ` branch was merged
    into `main`); bump it together with a verified build after checking
    `git ls-remote <url> main`. Local backports live in
    `stages/25-cardputerzeroq/patches/` and must be recorded; `/etc/buildinfo`
    carries `CPQ_REPO`, `CPQ_COMMIT`, `CPQ_KVERS`, `CPQ_PATCHES` and the EFI
    keys `CPQ_EFI_DTB`, `CPQ_EFI_ENTRY`, `CPQ_BOOT_TIMEOUT` and
    `CPQ_STOCK_ENTRY`.
12. Keep the launcher source pinned. `LAUNCHER_REF` pins the full
    `CardputerZero/launcher` commit and `LAUNCHER_VERSION` pins the package
    version; bump both together and keep `LAUNCHER_VERSION` newer than the
    matching release (`+cpq.<commit>`). The package must be validated
    (`applaunch`, arm64, expected version) before install; a prebuilt URL
    requires `LAUNCHER_SHA256`. Record the `LAUNCHER_*` keys in
    `/etc/buildinfo` (`LAUNCHER_VERSION` is required for every acquisition
    path).
13. Install APPLaunch for UID 1000 without changing Arduino's ADB path.
    Enable `APPLaunch.service` only for the launcher user on the persistent
    home partition (no global `/etc/systemd/user` link). In kiosk mode disable
    LightDM and set `default.target` to `multi-user.target`; leave
    `adbd.service` and `/adb_keys` as the upstream image provides them and
    never enable `cardputer-adb-hotplug.service`. Do not enable the
    Raspberry Pi `LaunchWizard` OOBE on UNO Q. `install-in-chroot.sh` guards
    `/adb_keys` and the hotplug unit with an EXIT trap around `dpkg -i`,
    restores them on failure, and records the before/after ADB states in
    `/etc/buildinfo`.

## Stage contract

- Each `run.sh` starts with `set -euo pipefail`, sources
  `$REPO_ROOT/lib/common.sh` and calls `require_cmd` for the tools it uses.
- Stages get `REPO_ROOT`, `STAGE_DIR`, `WORK_DIR`, `CACHE_DIR`, `DIST_DIR`,
  `CONFIG_FILE` and all config variables from the environment.
- State passes only through `work/*.env`, written with `printf '%s=%q\n'`
  and read with `source_state`:
  - `upstream.env` (00-fetch): `VERSION URL SHA256 KERNEL OS BOARD TARBALL`
  - `image.env` (10-extract): `EXTRACT_DIR EXTRACT_TOP ROOTFS_IMG ROOTFS_UUID VERSION`
  - `artifact.env` (40-repack): `ARTIFACT ARTIFACT_SHA256 VERSION`
- Stages must be rerunnable on their own with `--only` once the earlier
  state files exist (stage 25 also needs the rootfs modified by
  `20-customize`; stage 26 also needs the merged DTB exported by stage 25 in
  `work/cardputerzeroq-efi/`; stage 27 needs the home image and, for a source
  build, the launcher host toolchain/network).
- Stages that mount must register a `trap cleanup EXIT` that unmounts every
  mount (in reverse order where mounts are nested) and restores anything they
  replaced (see `20-customize`: `resolv.conf`, `policy-rc.d`;
  `25-cardputerzeroq` uses `lib/chroot.sh` and calls `chroot_teardown` from
  its EXIT trap; `26-efi-boot` mounts the ESP and rootfs and unmounts both
  from its EXIT trap). A failed build must not leave mounts behind.
- Stages that enter the arm64 chroot should use `lib/chroot.sh`: source
  `lib/common.sh` first, set `SUDO`, call `chroot_setup`, trap
  `chroot_teardown`, and run commands with `chroot_run`. `25-cardputerzeroq`
  fetches the pinned driver source on the host and needs network inside the
  chroot for `apt-get`.
- Multi-image stages must mount each image on its own mountpoint and unmount
  every mount from the EXIT trap. `26-efi-boot` mounts
  `$(dirname "$ROOTFS_IMG")/$ESP_PARTITION` (ESP, with a search fallback) and
  `$ROOTFS_IMG` (rootfs); it derives the stock entry from the boot kernel and
  the image's fixed
  `/etc/kernel/entry-token`, never from `/etc/machine-id`.
- `27-launcher` builds/fetches the package on the host (never inside the
  chroot), then mounts the rootfs with `lib/chroot.sh`, mounts `HOME_PARTITION`
  at the launcher user's real home, runs `install-in-chroot.sh` through
  `chroot_run`, appends the `LAUNCHER_*` buildinfo lines, and unmounts the
  home image before `chroot_teardown` from its EXIT trap.
- Root operations go through the `SUDO=()` array (empty when already root),
  so the pipeline works both as a normal user with sudo and as root.
- A new stage is a new `stages/NN-name/run.sh` with the exec bit set. Use a
  number that sorts into the right position, and add it to the `usage` text
  in `build.sh`, the README layout and `docs/design.md`.
- A `SKIP` file in a stage directory, or `SKIP_STAGES` in the config, skips
  a stage.

## Code style

- Bash: 4-space indent, quote every expansion, arrays for argument lists,
  `mapfile` instead of word splitting, `die` for errors, `log` for progress.
  Code must pass `shellcheck -x -S error`.
- Comments explain why, not what. Every script starts with a header comment
  that says what the stage does.
- Python: standard library only, `argparse`, type hints where useful.
- Keep `README.md` and `docs/design.md` in sync with behavior changes
  (config variables, state files, invariants, outputs).
- Commit messages: Conventional Commits with lowercase type and short
  imperative subject, e.g. `ci: fix qemu package name on ubuntu 26.04`,
  `test: ...`, `feat: ...`.

## CI

- `.github/workflows/ci.yml`: lint and `--plan` on every push and PR. The
  full build job needs `FULL_BUILD=true` and a self-hosted runner.
- `.github/workflows/full-build.yml`: full pipeline on a GitHub-hosted
  Ubuntu 26.04 runner (manual dispatch or push to `test/full-build`),
  including the CardputerZeroQ driver build (stage 25), EFI boot setup
  (stage 26) and the launcher build/install (stage 27). It uses
  `ZSTD_LEVEL=12`, caches `cache/` keyed by
  `hashFiles('config/build.conf')` (the cache also holds
  `cache/launcher-github-source`), installs `device-tree-compiler`,
  `dosfstools`, the aarch64 cross toolchain, `libfreetype-dev`,
  `libpng-dev`, `unzip`, `pkg-config`, `curl` and `python3-venv` plus a `scons` venv
  (`LAUNCHER_SCONS`), runs `tests/verify-image.sh`,
  `tests/verify-driver.sh`, `tests/verify-launcher.sh`,
  `tests/verify-efi.sh` and `tests/size-report.sh`, and uploads `dist/` as
  the `unoq-image` artifact (`compression-level: 0`) plus `size-report`
  (which includes launcher, driver and EFI inventories).
- On Ubuntu 26.04 install `qemu-user-binfmt`; `qemu-user-static` is only a
  virtual package there. The runner's Microsoft apt source is removed because
  it intermittently returns 403.
- Artifact limits: 10 GiB per Actions artifact, 2 GiB per Release asset.

## Known caveats

- `20-customize` copies the `files/` overlay before `apt-get install`, so a
  package that ships the same path overwrites the overlay file.
- `/etc/buildinfo` uses the current time for `BUILD_DATE`, so the rootfs is
  not bit-for-bit reproducible even though tar mtimes are fixed by
  `SOURCE_DATE_EPOCH`.
- Upstream calls the platform Cardputer.Q (`modules/CardputerQ/`), while the
  pipeline keeps CardputerZeroQ for stage 25, config keys, `cardputerzeroq.conf`
  and `qrb2210-arduino-imola-cardputerzeroq.dtb`. Upstream installs every
  non-audio module through one `EXTRADIR`, so `panel-elida-jd9852a.ko` (and
  the BQ27220, IMU and M5PMIC modules) live under
  `/lib/modules/<kver>/extra/m5io/`, not `extra/`. On rerun over an old
  rootfs the stage also removes the old `/lib/modules/<kver>/extra/panel-elida-jd9852a.ko`
  copy and the superseded overlay/udev-rule filenames.
- Upstream's IMU recipe forces only `CONFIG_BMI270`, `CONFIG_BMI270_I2C`,
  `CONFIG_BMC150_MAGN`, `CONFIG_BMC150_MAGN_BMI270`, `CONFIG_BMM350` and
  `CONFIG_BMM350_I2C`. `bmi270_spi.ko`, `bmc150_magn_i2c.ko` and
  `bmc150_magn_spi.ko` are only produced if the image kernel config enables
  `CONFIG_BMI270_SPI`, `CONFIG_BMC150_MAGN_I2C` and `CONFIG_BMC150_MAGN_SPI`
  (the pinned 7.2.11 kernel config leaves them unset, so the image gets the
  six modules above). Stage 25 installs whatever upstream builds into
  `extra/m5io/` and the `vermagic` check covers every installed `.ko`.
- Stage 26 makes the merged-DTB entry (`cardputerzeroq.conf`) the default and
  sets `timeout 0`, so the systemd-boot menu is not shown unless a key is held
  during boot. The stock entry remains the fallback; select it from the boot
  menu or run `cardputerzeroq-boot-mode stock` then reboot. The script finds
  the stock entry for the running kernel by version and does not depend on
  `/etc/machine-id`.
- Stage 26 cannot clear EFI variables already stored in a used device's NVRAM.
  If an old `LoaderEntryDefault` or `LoaderConfigTimeout` exists, the first
  boot may follow it instead of the image's `loader.conf`; run
  `cardputerzeroq-boot-mode driver` once after flashing (or use the boot menu)
  to rewrite the EFI variables via `bootctl`.
- Only the boot kernel from `info.json` (`7.2.11-arduino1+`) is merged into a
  DTB; extra `CPQ_KVERS` kernels get modules but no merged DTB or boot entry.
  Kernel upgrades or a new `UPSTREAM_VERSION` may require updating the
  DTB/overlay paths and stock-entry lookup; stage 26 fails fast if the stock
  boot-kernel entry is missing.
- MCU firmware (App/IAP/OTA) flashing and the spidev boot mode are not handled
  by this image; upstream's raw-spidev IAP helper
  (`scripts/cardputerq/device/spidev_iap_flash.py`) is not installed, so they
  remain separate upstream/manual steps.
- Stage 25 only builds for kernels installed in the image. `CPQ_KVERS` must
  include the boot kernel from `info.json`; a missing kernel fails quickly.
  Re-check driver source compatibility with the image kernel when bumping
  `CPQ_REF` or `UPSTREAM_VERSION`.
- `CPQ_KEEP_BUILD_DEPS=yes` keeps `gcc`, `make` and `linux-headers-*` in the
  image (larger rootfs) for on-device rebuilds; the default `no` purges the
  stage-added build packages except runtime `kmod`.
- Stage 25 deliberately does not install `libc6-dev`: gcc only recommends it
  and installing it upgrades the image's `libc6` (a preinstalled vendor
  package). If a future module needs user-space libc headers, add `libc6-dev`
  through `CPQ_BUILD_PACKAGES` and expect a glibc upgrade; the stage reports
  any preinstalled package whose version changed.
- The pinned driver source carries a small 7.2.11 backport for the PM4125
  audio override (`pm4125_codec_free` hw_free guard) at
  `modules/CardputerQ/audio/kernel/pm4125.c`. Upstream `pm4125.c` is unchanged
  from the old `cpQ` branch; re-check the patch when bumping `CPQ_REF` and
  remove it once upstream `main` contains the fix. The Raspberry Pi-only
  `tca8418_m5stack.dtbo` installed by `install-tca8418` is removed from
  `/boot/firmware/overlays/`; do not merge it into the QRB2210 DTB.
- `27-launcher` builds the launcher `.deb` on the host by default. A clean
  first checkout downloads the launcher SDK BSP (~1.3 GiB extracted) and
  third-party sources into `SDK/github_source`; the stage redirects that to
  `cache/launcher-github-source` so the `cache/` Actions cache keeps it. Some
  `github_source` files are tracked by the SDK submodule at this commit;
  `build-launcher.sh` merges them into the cache instead of deleting them, and
  pre-downloads C-Thread-Pool at pinned commit `2b56942...`. `LAUNCHER_DEB_FILE`
  or `LAUNCHER_DEB_URL`+`LAUNCHER_SHA256` skips the source build; the package
  `Version` must still match `LAUNCHER_VERSION`.
- The launcher version is deliberately `0.6.111+cpq.59c73f5`: the `+cpq`
  suffix makes it newer than the matching `launcher-v0.6.111` release so the
  launcher's in-app updater does not overwrite it. Bump `LAUNCHER_REF` and
  `LAUNCHER_VERSION` together; a future `launcher-vX.Y.Z` release newer than
  the suffix can still update the device through the launcher's updater.
- The launcher's per-user enable link lives on the separate home partition
  (`disk-sdcard.img3`, mounted at `/home/arduino/`). Do not write it to the
  rootfs `/home/arduino` directory: the home partition hides that path at
  boot. The home image exists only on UNO Q upstream images; stage 27 fails
  fast if `HOME_PARTITION` is missing.
- `27-launcher` leaves Arduino's `adbd` and `/adb_keys` untouched and removes
  only CardputerZero's `cardputer-adb-hotplug` unit. The ADB before/after
  states are recorded as `LAUNCHER_ADBD_*` / `LAUNCHER_ADB_KEYS_*` and checked
  by `verify-launcher.sh`. The APPLaunch Settings → ADB toggle still calls the
  CardputerZero helper, which targets the RPi USB gadget; do not use it on
  UNO Q without testing.
- `LaunchWizard` is installed by the launcher package but its service is not
  enabled: it expects the Raspberry Pi OOBE (`raspi-config`, `piwiz`,
  `rpi-first-boot-wizard`). UNO Q keeps Arduino's user/first-boot setup.
- Kiosk mode (`LAUNCHER_KIOSK=yes`) disables LightDM, removes the
  `display-manager.service` link and sets `default.target` to
  `multi-user.target`. `LAUNCHER_KIOSK=no` installs and enables APPLaunch for
  the user but keeps the desktop default. To revert a flashed kiosk image:
  `systemctl set-default graphical.target`, `systemctl enable lightdm.service`
  and remove `/var/lib/systemd/linger/arduino` plus the home-partition
  `APPLaunch.service` enable link.
- The launcher relies on the CardputerQ hardware from the merged DTB
  (`/dev/fb_lcd` from `msm_dpu`, SPI keyboard, `4a80000.spi:spidev@0:backlight`,
  `m5io-hub-gpio`). The stock boot scheme has none of these, so APPLaunch is
  only a target under the driver scheme. CardputerZero audio tuning
  (rtkit/rlimits/default volume) has not been ported; stage 25's UCM,
  `50-cpq-s16.conf` and `cpq-audio-gpio.service` remain the audio setup.
- A direct-framebuffer launcher can be overpainted by the kernel framebuffer
  console if it is active; if that shows up on hardware, add
  `fbcon=map:off` to the CPQ boot entry (not done yet).
- Real acceptance needs hardware: flash, then check the serial console,
  network, SSH (host keys regenerated on first boot), App Lab and
  `unoq-product-info`; for CardputerZeroQ also check the default
  merged-DTB boot and the stock fallback (boot menu key or
  `cardputerzeroq-boot-mode stock`), then the hub, keyboard, panel, battery
  and audio. With stage 27, also check the APPLaunch UI/keyboard/backlight on
  the CardputerQ panel, that the UID 1000 user manager starts APPLaunch
  without LightDM, and that Arduino's ADB path still works.

## Safety

- Ask before deleting `cache/` (2.8 GB upstream + launcher SDK cache) or running
  `--clean-all`.
- Do not commit anything from `work/`, `cache/` or `dist/`.
- Do not run `stages/25-cardputerzeroq/build-in-chroot.sh` directly on the
  host or outside the image chroot; `run.sh` copies and runs it inside the
  mounted rootfs.
- Do not delete, rewrite or rename the stock systemd-boot entries, the stock
  DTB or `systemd-bootaa64.efi`; they are the fallback boot path. Change the
  default only through stage 26 or `cardputerzeroq-boot-mode`.
- Stage 26 modifies the ESP (`disk-sdcard.img1`) in place; keep the stock
  `loader.conf` comments/other options intact and leave the stock entry
  selectable.
- Stage 27 modifies the home partition (`disk-sdcard.img3`) in place and, in
  kiosk mode, disables LightDM and sets `default.target` in the rootfs. Never
  reformat the home partition or change its UUID; never touch Arduino's
  `adbd.service` enablement or `/adb_keys` (preserve them across `dpkg -i`).
  Do not enable `LaunchWizard.service` on UNO Q.
- Redistributing Arduino firmware, kernel binaries or the Arduino name may be
  subject to licenses and trademarks. Do not add publishing to public
  releases without the user's decision.
