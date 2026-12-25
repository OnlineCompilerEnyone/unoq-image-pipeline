# AGENTS.md

Guidance for coding agents working in this repository. Read `README.md` for
user-facing docs and `docs/design.md` for invariants and the stage contract.

## What this repo does

It derives a product image from Arduino's official UNO Q Debian image. It
does not build a distro. The pipeline downloads the pinned upstream
`tar.zst`, mounts the ext4 rootfs (`disk-sdcard.img2`), customizes it in an
arm64 chroot, mounts the rootfs and the FAT32 ESP (`disk-sdcard.img1`), runs
the upstream `modules/CardputerQ/install.sh` inside the arm64 chroot (which
installs the drivers, merges the DTB and configures the second systemd-boot
entry + kernel `video=` option), verifies the EFI layout, builds and installs
the CardputerZero APPLaunch
launcher (updating the home partition `disk-sdcard.img3` for its per-user
service link), updates the flash devcfg programming payload so SE0 boots in
SPI mode for the M5IO-HUB, cleans the rootfs, and repacks it in the upstream
tar layout.
Stage 27 applies the UNO Q no-desktop policy: it writes
`/etc/applaunch/platform=cardputerq`, disables (and by default persistently
masks) LightDM, sets `default.target=multi-user.target`, normalizes the
upstream 1001:1001 ownership of `/`, `/etc` and `/usr` to root:root, adds the Q
group/polkit/udev/audio policy, and locks `applaunch` for the first release
while keeping Arduino's ADB path and leaving partitions unchanged. In kiosk
mode it also installs the CardputerQ first-boot flow (pinned Keyboard-Guide
release deb, `LaunchWizard.service` and first-boot markers, `arduino/arduino`
factory credentials with normalized aging) so the device boots into
LaunchWizard (keyboard guide → account/password setup → APPLaunch handoff).
In both kiosk and desktop mode it also installs the latest releases of the 13
CardputerZero apps defined in `stages/27-launcher/apps.tsv`, letting apt add
their missing runtime dependencies (including `libcamera0.8`/`libcamera-ipa`
from `trixie-backports`), with a local `raspi-utils` compat provider and the
app-required `gpio`/`factory-test` groups.

The vendor bootloader (systemd-boot/ABL/U-Boot/firehose/QDL XML), partition
layout, kernel, stock DTB and stock boot entries are vendor-owned and must
stay intact. Stage 25's upstream installer only adds a new DTB and entry,
appends `CPQ_EFI_VIDEO` to `/etc/kernel/cmdline`, and switches `loader.conf`
default/timeout; stage 26 verifies them, and the stock entry remains the
fallback. The one
deliberate vendor-firmware change is the `devcfg_a`/`devcfg_b` programming
mapping in `flash/rawprogram*.xml` (stage 28), which points at Arduino's
`devcfg_SPI.mbn` because CardputerQ needs SE0 as SPI; stock
`flash/devcfg.mbn` is kept and no `boot.img`/`qupfw`/U-Boot binary is
modified.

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
- `lib/buildinfo.sh`: idempotent `/etc/buildinfo` helpers (`buildinfo_value`,
  `buildinfo_compose`, `buildinfo_duplicate_keys` and the drop patterns shared
  by stages 25/27 and the verifiers/fixtures). Sourced, not executed.
- `lib/rootpath.sh`: root-confined symlink/path resolution helpers used by the
  stage 27 LightDM and per-user link scripts; never dereferences an absolute
  symlink against the host. Sourced, not executed.
- `lib/parse_release.py`: selects one release from upstream `info.json` and
  prints `KEY=value` lines for `eval`.
- `stages/00-fetch` → `10-extract` → `20-customize` → `25-cardputerzeroq` →
  `26-efi-boot` → `27-launcher` → `30-clean` → `40-repack` → `50-publish`.
- `stages/20-customize/{packages.list,files/,post-install.sh}`: the main
  places for product customization (the CardputerZeroQ driver stack is
  installed by stage 25).
- `stages/25-cardputerzeroq/{run.sh,build-in-chroot.sh}` (plus optional `patches/`):
  sparse-fetches `m5stack-linux-dtoverlays` at `CPQ_REF` (default `main` =
  latest upstream; the resolved commit is recorded as `CPQ_COMMIT`; set a
  full commit for reproducible builds) (`modules/CardputerQ`, `modules/tca8418-1.0`, `modules/jd9852a`,
  `modules/bq27220-1.0`, `modules/imu-1.0`, `modules/m5pmic`) on the host,
  applies any local backports in `patches/` (currently none), mounts the
  rootfs and the ESP at `$ROOTFS_MNT/boot/efi`, and runs the upstream
  `modules/CardputerQ/install.sh --no-deps` inside the arm64 chroot
  (`ROOTFSPATH=/`). The upstream installer owns the driver build/install,
  DTB merge/validation, ESP DTB + driver entry, `video=` kernel option,
  `cardputerzeroq-boot-mode`, audio enable and cleanup, so online installs
  and image builds share one path. `build-in-chroot.sh` only runs inside the
  image chroot. Upstream calls the
  platform Cardputer.Q (module dir `modules/CardputerQ/`); the pipeline keeps
  CardputerZeroQ for the stage, product, config and EFI names.
  Its `/etc/buildinfo` `CPQ_REPO`/`CPQ_COMMIT`/`CPQ_KVERS`/`CPQ_PATCHES`
  keys are replaced as a group on rerun (no `tee -a` duplicates; `CPQ_EFI_*`
  from stage 26 are preserved).
- `stages/26-efi-boot/`: mounts the ESP (`ESP_PARTITION` =
  `disk-sdcard.img1`) read-only and the rootfs, verifies what the upstream
  installer produced (merged DTB validation, `/loader/entries/<CPQ_EFI_ENTRY>`
  with `CPQ_EFI_VIDEO` appended once, `/etc/kernel/cmdline` containing it
  once, stock entry still present and without an active devicetree,
  `loader.conf` default/timeout, `cardputerzeroq-boot-mode`, ESP stock
  DTB/overlay identical to rootfs copies), and appends `CPQ_EFI_*` to
  `/etc/buildinfo`. It does not modify the ESP.
- `stages/28-devcfg/`: host-side, root-free stage that installs the pinned
  Arduino `devcfg_SPI.mbn` as `EXTRACT_DIR/<top>/flash/devcfg_SPI.mbn` and
  maps the `devcfg_a`/`devcfg_b` entries in `flash/rawprogram*.xml` to it
  (`apply-devcfg.py` apply/verify). Stock `flash/devcfg.mbn`, other flash
  files, partition offsets and `boot.img`/`qupfw`/U-Boot stay untouched.
  `work/devcfg.env` records the pinned SHA256 and flash path;
  `tests/devcfg-fixtures.sh` and `tests/verify-devcfg.sh` cover the XML edit
  and the extracted payload. Provenance is in `stages/28-devcfg/README.md`.
- `stages/27-launcher/`: obtains the launcher `.deb` on the build host
  (`build-launcher.sh` cross-compiles the pinned `LAUNCHER_REF` at
  `LAUNCHER_VERSION`; `LAUNCHER_DEB_FILE`/`LAUNCHER_DEB_URL` override) and, in
  kiosk mode, the pinned Keyboard-Guide release deb (`KEYBOARD_GUIDE_*`;
  downloaded/SHA256-verified or `KEYBOARD_GUIDE_DEB_FILE`). In both modes it
  also resolves each application's latest non-prerelease GitHub release from
  `LAUNCHER_APPS_MANIFEST` (`apps.tsv`; repo/asset-prefix definitions),
  downloads/verifies the matching deb into `work/cardputerzero-apps` and
  records the resolved versions in `/etc/buildinfo`. It mounts the
  rootfs and the home partition (`HOME_PARTITION` = `disk-sdcard.img3`) at
  `/home/arduino`, stages the packages/helpers in a private root-only
  `/tmp/unoq-launcher.XXXXXXXX` directory (existing `/tmp` stays `1777`) and
  runs `install-in-chroot.sh`. That script first normalizes `/`, `/etc` and
  `/usr` to root:root (upstream 1001:1001 breaks systemd-tmpfiles/urm.service),
  then before `dpkg -i` writes `/etc/applaunch/platform` (and runs the marker
  verifier) and the `gpiod` tmpfiles override; around `dpkg -i` it guards
  Arduino's `adbd`/`/adb_keys` (restoring by backup on failure) and removes
  only `cardputer-adb-hotplug`. After install it sets the first-release update
  lock (`apt-mark hold applaunch`, mask `applaunch-updater.service`), installs
  the Keyboard-Guide deb (kiosk; payload preflight, dpkg diagnostics, binary/
  audio/desktop checks, patches `keyboard-guide.desktop`'s `Exec` with the Q
  `KEYBOARD_GUIDE_KEYBOARD_DEVICE` env for manual re-launch, `applaunch`
  unchanged), installs the resolved latest CardputerZero apps in both modes (empty
  `cardputerq-raspi-utils-compat` provider; `apt-get update`; installs
  `libcamera-ipa/trixie-backports`; local app debs with apt; fails on any
  removed/changed preinstalled package, wrong app version, missing binary or
  desktop entry, lost `applaunch` hold, `dpkg --audit` or `apt-get check`
  problems), creates
  `cpq-network`/`cpq-rfkill` plus the app-required `gpio`/`factory-test`
  groups and adds the launcher user to
  `audio/video/input/gpiod/gpio/factory-test`, installs the
  polkit/udev/rules/drop-ins, repairs
  the per-user `APPLaunch.service` link only on the mounted home partition
  (home root/parent dirs must be owned by the launcher UID/GID and traversable),
  and (kiosk mode only) enables linger, sets `default.target` to
  `multi-user.target`, orders `user@1000` after `local-fs`/`cpq-audio-gpio`,
  runs the LightDM state machine (disable + optional persistent mask,
  pre-masked preserved, Debian package SysV layout recognised, LightDM
  autologin neutralised while TTY/serial autologin stays fatal, unknown
  custom SysV conflicts/absent handled), and installs the Q first-boot flow:
  `arduino/arduino` factory password + `chage -d 1 -M 99999 -I -1 -E -1`,
  `/usr/lib/systemd/system/LaunchWizard.service` (After local-fs,
  systemd-user-sessions, cpq-audio-gpio, `user@1000`,
  `cardputerq-console-gui`; Wants both services; old-Q `chvt 9` +
  `KDSETMODE(KD_GRAPHICS)` ExecStartPre; `LV_LINUX_FBDEV_DEVICE=/dev/fb0` and
  `LV_LINUX_KEYBOARD_DEVICE`; `WantedBy=multi-user.target`; no
  Plymouth/LightDM), its
  `multi-user.target.wants` link, and `/var/lib/LaunchWizard` (0700) with
  root-only `run-oobe`/`run-keyboard-guide` markers (no stale
  expansion/migration journals, no Pi OOBE markers). It also installs
  `cardputerq-console-gui.service` (oneshot `chvt 9` + `KDSETMODE` on
  `/dev/tty9`, enabled and ordered before `user@1000`/LaunchWizard) and the
  Q APPLaunch device drop-in with the fb0/TCA8418 environment, matching the
  pre-OOBE APPLaunch startup so the kernel VT keyboard/fbcon stay off the
  panel. Stage 20 restores the `kbd` package for `/usr/bin/chvt`.
  `lightdm-state.sh`,
  `user-service-link.sh`, `platform-marker.sh`, `staging.sh` and
  `files/LaunchWizard.service` are injectable/static inputs exercised by
  `tests/fixtures.sh`.
- `tests/`: `lint.sh` (static + fixture tests), `fixtures.sh` (root-free
  stage 27 fixture tests), `devcfg-fixtures.sh` (root-free stage 28
  apply/verify fixtures), `verify-image.sh` (artifact checks),
  `verify-driver.sh` (rootfs driver/EFI-bootinfo checks, needs root),
  `verify-launcher.sh` (applaunch package/update lock, platform marker,
  top-level root ownership, groups/rules, LightDM state, kiosk startup,
  LaunchWizard first-boot unit/markers, console-gui unit/link, Q
  LaunchWizard/APPLaunch device env, Keyboard-Guide (incl. Q desktop Exec
  env), CardputerZero app packages/compat provider/sudoers/groups, arduino factory
  account, home-partition user link, ADB preservation, LAUNCHER_* buildinfo,
  `/tmp`; needs root),
  `verify-efi.sh` (ESP entries, loader.conf, merged DTB; needs root),
  `verify-devcfg.sh` (flash/devcfg_SPI.mbn SHA256, devcfg_a/b mapping, stock
  devcfg preservation; root-free), `size-report.sh` (rootfs/ESP/home size +
  launcher/driver/EFI/devcfg inventory, needs root).
- `work/`, `cache/`, `dist/`: git-ignored build state, upstream cache and
  output. The driver source is fetched into `work/cardputerzeroq-src`, the
  launcher source into `work/launcher-src`, the launcher SDK/third-party
  downloads into `cache/launcher-github-source`. The upstream installer
  writes the merged DTB directly to the mounted ESP.

## Commands

```bash
./tests/lint.sh          # bash -n, py_compile, shellcheck -S error, exec bits, fixtures
./tests/fixtures.sh      # root-free stage 27 LightDM/link/tmp/buildinfo fixtures
./tests/devcfg-fixtures.sh # root-free stage 28 devcfg XML patch/verify fixtures
./build.sh --list        # list stages
./build.sh --plan        # resolve the pinned release over the network, no download
git ls-remote https://github.com/m5stack/m5stack-linux-dtoverlays.git main  # compare upstream main
git ls-remote https://github.com/CardputerZero/launcher.git refs/heads/master  # check LAUNCHER_REF
./build.sh               # full build: ~30 GiB free, sudo, arm64 binfmt
./build.sh --only 30-clean
./build.sh --from 40-repack
./tests/verify-image.sh  # after a build
./tests/verify-driver.sh # driver checks on the built rootfs (root; runs in CI)
./tests/verify-launcher.sh # APPLaunch package/link/kiosk checks (root; runs in CI)
./tests/verify-efi.sh    # ESP boot layout checks (root; runs in CI)
./tests/verify-devcfg.sh # flash/devcfg_SPI.mbn + rawprogram mapping (root-free; runs in CI)
./tests/size-report.sh   # rootfs/ESP/home + launcher/driver/EFI inventory (root; runs in CI)
```

`make lint|plan|build|verify|clean|clean-all` wraps the same commands.

When `LAUNCHER_ENABLE` / `CPQ_ENABLE` is not `yes`, the four verifiers
(`verify-driver.sh`, `verify-launcher.sh`, `verify-efi.sh`,
`verify-devcfg.sh`) **fail by default**
so a skipped product stage cannot look verified. For an intentional skip pass
`--allow-disabled` or `VERIFY_ALLOW_DISABLED=1`; the full-build workflow asserts
that stages 25/26/27/28 ran, so it never needs the opt-in.

`verify-launcher.sh --require-q-capabilities` (or
`VERIFY_REQUIRE_Q_CAPABILITIES=1`) is an optional check for the post-pin Q
launcher package: it requires the concrete updater guards
(`ConditionPathExists=!/etc/applaunch/platform` and the updater script's
platform-marker fail-closed branch). It is off by default for standalone
runs; the full-build workflow passes it, and the pinned `LAUNCHER_REF`
contains the Q-capable package payload.

Run `./tests/lint.sh` after every change. Install `shellcheck` if it is
missing; CI runs it. `--plan` needs network access only.

Builds run only on GitHub-hosted runners, never on the developer machine.
Do not run `./build.sh` (any stage, including `00-fetch`), kernel module
builds, launcher builds or `sudo` mounts locally. To test a pipeline change, push it and run
`.github/workflows/full-build.yml` (manual dispatch or push to
`test/full-build`), then read the run logs and the
`unoq-image-mask-<yes|no>` / `size-report-mask-<yes|no>` artifacts (the
matrix runs both LightDM modes). Local work is limited to editing,
`tests/lint.sh`, `tests/fixtures.sh`, `./build.sh --list` and
`./build.sh --plan`. A one-off devcfg correction on an already-built image
may be applied locally with `stages/28-devcfg/apply-devcfg.py apply` followed
by a plain tar/zstd repack (see `tests/verify-devcfg.sh`); that does not run
the pipeline and is not a substitute for a successful CI full build.

`verify-launcher.sh` reads `LAUNCHER_MASK_LIGHTDM` from the environment to
match the image request; run it as
`sudo env LAUNCHER_MASK_LIGHTDM=no ./tests/verify-launcher.sh` when overriding
the config default (as the full-build matrix does).

Stage 25 needs network on the host (driver fetch) and inside the
chroot (`apt-get`); both are available on the hosted runner. It mounts the
rootfs and ESP and runs the upstream installer, so rerun
`25-cardputerzeroq` before `26-efi-boot` (stage 26 only verifies and records
provenance).
Stage 27 needs the build host to have the aarch64 cross toolchain,
`libfreetype-dev`, `libpng-dev`, `unzip`, `pkg-config`, `dpkg-deb` and `scons`
(`parse`, `requests`, `tqdm`); `LAUNCHER_SCONS` selects the scons executable.
It also needs the home image (`HOME_PARTITION`) and network for the pinned
launcher fetch/SDK download unless a prebuilt package is configured, plus the
pinned Keyboard-Guide deb download in kiosk mode unless
`KEYBOARD_GUIDE_DEB_FILE` is provided, and GitHub release API access to
resolve the 13 app definitions (set `GH_TOKEN` or `GITHUB_TOKEN` to avoid the
anonymous 60/hour API limit). The host running
`verify-launcher.sh`/`size-report.sh` needs `passwd` and `chage` for their
`-R "$MNT"` account checks (`openssl` or `perl` recomputes the SHA-512 crypt
hash; if neither exists the verifier warns and keeps the shadow-state checks).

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
   systemd-boot entries, and never change the partition layout. Stage 25
   mounts the ESP and the upstream CardputerQ installer only adds
   `/dtb/qcom/qrb2210-arduino-imola-cardputerzeroq.dtb` and
   `/loader/entries/<CPQ_EFI_ENTRY>` (with `CPQ_EFI_VIDEO` in its `options`),
   appends `CPQ_EFI_VIDEO` once to `/etc/kernel/cmdline`,
   switches `loader.conf` default/timeout, and installs
   `cardputerzeroq-boot-mode`; stage 26 only verifies those changes. The stock
   entry stays as the fallback. Never
   regenerate U-Boot `boot.img`. The only allowed vendor
   firmware change is stage 28's `devcfg_a`/`devcfg_b` programming mapping in
   `flash/rawprogram*.xml` pointing at Arduino's `devcfg_SPI.mbn`; keep stock
   `flash/devcfg.mbn` and never alter `boot.img`, `qupfw` or other flash files.
10. The merged DTB may only be built from the image's own boot-kernel DTB and
    overlays (`qrb2210-arduino-imola.dtb` + `qrb2210-arduino-imola-video_sound-usbc.dtbo`
    + `cardputerq-overlay.dtbo` + `jd9852a.dtbo`) by the upstream installer;
    stage 26 verifies the installed DTB (SE0 SPI `okay`, SE0 I2C and
    `encoder@58` `disabled`, `spidev@0` = `m5stack,m5io-hub`, `elida,jd9852`
    and `m5stack,bq27220-m5` present). The
    default scheme must stay switchable back to the stock entry via the boot
    menu or `cardputerzeroq-boot-mode {normal|driver|stock|status}`, without
    relying on `/etc/machine-id`. `cardputerzeroq-boot-mode` updates both
    `loader.conf` and the systemd-boot EFI variables via `bootctl`, because a
    menu-selected entry (`LoaderEntryDefault`) or timeout
    (`LoaderConfigTimeout`) overrides `loader.conf`.
11. Track the driver source explicitly. `CPQ_REF` selects the
    `m5stack-linux-dtoverlays` ref (the `cpQ` branch was merged into `main`);
    default `main` fetches the latest upstream commit on every build and
    records the resolved commit as `CPQ_COMMIT` in `/etc/buildinfo`. Set
    `CPQ_REF` to a full commit when a reproducible build is required. Optional
    local backports live in `stages/25-cardputerzeroq/patches/` (currently
    none) and must be recorded; `/etc/buildinfo`
    carries `CPQ_REPO`, `CPQ_COMMIT`, `CPQ_KVERS`, `CPQ_PATCHES` and the EFI
    keys `CPQ_EFI_DTB`, `CPQ_EFI_ENTRY`, `CPQ_EFI_VIDEO`, `CPQ_BOOT_TIMEOUT`
    and `CPQ_STOCK_ENTRY`.
12. Keep the launcher source pinned. `LAUNCHER_REF` pins the full
    `CardputerZero/launcher` commit and `LAUNCHER_VERSION` pins the package
    version; bump both together and keep `LAUNCHER_VERSION` newer than the
    matching release (`+cpq.<commit>`). The package must be validated
    (`applaunch`, arm64, expected version) before install; a prebuilt URL
    requires `LAUNCHER_SHA256`. Record the `LAUNCHER_*` keys in
    `/etc/buildinfo` (`LAUNCHER_VERSION` is required for every acquisition
    path). Keyboard-Guide is pinned separately (`KEYBOARD_GUIDE_VERSION`,
    `KEYBOARD_GUIDE_URL`, `KEYBOARD_GUIDE_SHA256`) and uses the release deb,
    not a source build; `KEYBOARD_GUIDE_DEB_FILE` is a local override that
    must match the same SHA256. Bump all three together after verifying the
    release asset. The 13 CardputerZero app definitions live in
    `stages/27-launcher/apps.tsv` (`package`, GitHub repository, asset prefix,
    binary and desktop entry). On every build stage 27 resolves each
    repository's latest non-prerelease release, selects the single matching
    `m5stack1_arm64.deb`, verifies GitHub's SHA256 digest when present and the
    package metadata on the host and again in the chroot, and records the
    resolved versions in `/etc/buildinfo` as `LAUNCHER_APPS`. The static
    definitions manifest SHA256 is recorded as
    `LAUNCHER_APPS_MANIFEST_SHA256`; app versions are intentionally not
    pinned.
13. Install APPLaunch for UID 1000 without changing Arduino's ADB path.
    Enable `APPLaunch.service` only for the launcher user on the persistent
    home partition (no global `/etc/systemd/user` link); repair only the
    managed link and preserve existing `.config` permissions/user content
    (`user-service-link.sh`). Write `/etc/applaunch/platform=cardputerq`
    before `dpkg -i` (root:root 0644 in root:root 0755 `/etc/applaunch`).
    In kiosk mode disable LightDM, explicitly remove managed enable links and
    (unless `LAUNCHER_MASK_LIGHTDM=no`) create/keep the exact top-level
    `/etc/systemd/system/lightdm.service -> /dev/null` mask, then set
    `default.target` to `multi-user.target`; a valid pre-existing mask is
    preserved, `mask=no` never creates/unmasks one, absent LightDM is
    `absent`, `kiosk=no` records `unchanged` (and verifies return nonzero on
    mismatch), and corrupt/unknown/other-DM conflicts fail. Debian trixie's
    package-managed `/etc/init.d/lightdm` + `/etc/rc0..6.d/[SK]##lightdm`
    layout (Debian defaults: K01 in rc0/1/6, S30 in rc2-5) is verified as
    managed because the
    native unit prevents `systemd-sysv-generator` from generating an override;
    unknown/custom SysV paths still fail. LightDM autologin configs
    (`lightdm.conf`, `lightdm.conf.d`, vendor `lightdm.conf.d`) are
    warning/neutralized when LightDM is disabled/masked/absent; independent
    TTY/serial autologin (getty units/drop-ins, `inittab`) is still a hard
    conflict. The link helper also requires the home mount root to be owned by
    the launcher UID/GID and checks its traversal. Leave `adbd.service` and `/adb_keys` exactly as
    upstream provides them (type, owner, mode, target/content restored from a
    backup; EXIT trap on `dpkg -i` failure) and never enable
    `cardputer-adb-hotplug.service`. Normalize the upstream 1001:1001
    ownership of `/`, `/etc` and `/usr` to root:root before package work
    (`chown` only; modes preserved, `/home` and user data untouched) so
    systemd-tmpfiles/`urm.service` do not hit the unsafe path transition.
    In kiosk mode install the Q first-boot flow: the pinned Keyboard-Guide deb
    (payload preflight; no overwrite of `applaunch` files; deps
    `libc6`/`libstdc++6`/`libgcc-s1`/`libpulse0`), `/usr/lib/systemd/system/
    LaunchWizard.service` (root:root 0644, `After` local-fs,
    systemd-user-sessions, cpq-audio-gpio and `user@1000`, `Wants`
    cpq-audio-gpio, `ExecStart=/usr/share/APPLaunch/bin/LaunchWizard`,
    `WantedBy=multi-user.target`, no Plymouth/LightDM), its absolute
    `multi-user.target.wants` symlink (never masked), `/var/lib/LaunchWizard`
    root:root 0700 with root:root 0600 `run-oobe`/`run-keyboard-guide` markers,
    no stale `rootfs-expansion-attempted`/`account-migration.state`, and the
    `arduino` factory credentials (`chpasswd -c SHA512` for
    `arduino:arduino`, then `chage -d 1 -M 99999 -I -1 -E -1 arduino`; verify
    `passwd -S` shows P, `chage -l` does not say must-change and shadow aging
    is valid). Kiosk mode requires `LAUNCHER_USER=arduino`,
    `LAUNCHER_DEFAULT_PASSWORD=arduino` and `KEYBOARD_GUIDE_ENABLE=yes`;
    `LAUNCHER_KIOSK=no` skips LaunchWizard/Keyboard-Guide/password setup and
    records `LAUNCHER_FIRSTBOOT=none` /
    `LAUNCHER_KEYBOARD_GUIDE_VERSION=none`. Never create Raspberry Pi OOBE
    artifacts (`piwiz`, `99-cardputerzero-firstboot.conf`,
    `50-launchwizard-autologin.conf`, `userconfig`) or resize partitions on
    UNO Q; LaunchWizard's Q flow skips Zero's account migration, desktop/
    LightDM setup and `raspi-config` expansion. In both modes resolve and
    install the latest release of each of the 13 CardputerZero apps defined in
    the manifest: build and install
    the empty `cardputerq-raspi-utils-compat` provider for the Cap-CC1101
    packages' Raspberry Pi-only `raspi-utils-*` dependencies, run
    `apt-get update`, install `libcamera-ipa/trixie-backports` (with
    `--no-upgrade`, pulling `libcamera0.8`) and install the local app debs
    with apt so `libfmt10`, `libcjson1`, `ffmpeg`, `pulseaudio-utils` and the
    FactoryTest tools are resolved. The installer must fail if any
    preinstalled package is removed or changes version (app packages and the
    compat provider excluded), an app is not `install ok installed` at the
    version recorded in `LAUNCHER_APPS`, its binary/desktop entry is missing or mismatched,
    `applaunch` loses `hold ok installed`, `dpkg --audit` is non-empty or
    `apt-get check` fails. Never run `apt-get upgrade`; `LAUNCHER_KIOSK=no`
    still installs the apps, update lock and groups.
14. Keep the Q permission model narrow. Stage 27 creates system groups
    `cpq-network` and `cpq-rfkill` containing only the launcher user, ensures
    the launcher user is in the upstream `audio`, `video`, `input` and
    `gpiod` groups, and creates the app-required `gpio` and `factory-test`
    groups (only the launcher user): `gpio` is required by the `%gpio`
    sudoers rules shipped by Cap-CC1101-NFC, Cap-CC1101-SubG-Chat and
    Cap-LoRa-1262-GPS (root for those three binaries only), and
    `factory-test` is used by FactoryTest's Wi-Fi/power polkit rules (the
    package postinst creates it but leaves membership to image provisioning).
    Do not add other unrelated groups. It installs
    `/etc/polkit-1/rules.d/49-cpq-network.rules` (the four NetworkManager
    actions for `cpq-network`) and
    `/etc/udev/rules.d/99-cardputerq-rfkill.rules` (`/dev/rfkill` group
    `cpq-rfkill`, mode 0660), and adds the
    `cpq-audio-gpio.service.d/40-cpq-timeout.conf` (`TimeoutStartSec=30s`)
    drop-in plus `user@1000` `After`/`Wants` ordering. Do not grant broad
    polkit/admin rights or world-writable device nodes.
15. Q first-release update lock: Stage 27 runs `apt-mark hold applaunch` and
    masks only `applaunch-updater.service` (when shipped) to block the
    applaunch self-updater; leave the AppStore/apps updater, `apt update` and
    normal system security updates unmasked. Do not add
    `X-APPLaunch-CardputerQ`/OTA logic or change partition sizes on UNO Q;
    the image stays an integral-flash deliverable for this first release.
16. SE0 SPI devcfg pinning: stage 28 must keep `CPQ_DEVCFG_SPI_SHA256` equal
    to `stages/28-devcfg/files/devcfg_SPI.mbn` and the installed
    `flash/devcfg_SPI.mbn`. `apply-devcfg.py` may only rewrite the `filename`
    attribute on `devcfg_a`/`devcfg_b` entries; every other rawprogram
    attribute/entry, the stock `devcfg.mbn`, partition offsets and other flash
    files must remain byte-identical. `tests/verify-devcfg.sh` and
    `tests/devcfg-fixtures.sh` must stay green; the full-build asserts stage
    28 ran and that `size-report.txt` maps both devcfg partitions to the SPI
    payload.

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
  `20-customize` and the ESP image; stage 26 also needs the ESP/rootfs state
  produced by stage 25's upstream install; stage 27 needs the home image and, for a source
  build, the launcher host toolchain/network).
- Stages that mount must register a `trap cleanup EXIT` that unmounts every
  mount (in reverse order where mounts are nested) and restores anything they
  replaced (see `20-customize`: `resolv.conf`, `policy-rc.d`;
  `25-cardputerzeroq` uses `lib/chroot.sh`, mounts the ESP at
  `$MNT/boot/efi`, and unmounts ESP + rootfs from its EXIT trap;
  `26-efi-boot` mounts the ESP read-only and rootfs and unmounts both from
  its EXIT trap). A failed build must not leave mounts behind.
- Stages that enter the arm64 chroot should use `lib/chroot.sh`: source
  `lib/common.sh` first, set `SUDO`, call `chroot_setup`, trap
  `chroot_teardown`, and run commands with `chroot_run`. `25-cardputerzeroq`
  fetches the driver source on the host and needs network inside the
  chroot for `apt-get`.
- Multi-image stages must mount each image on its own mountpoint and unmount
  every mount from the EXIT trap. `25-cardputerzeroq` mounts the ESP as
  `/boot/efi` inside the chroot for the upstream installer; `26-efi-boot` mounts
  `$(dirname "$ROOTFS_IMG")/$ESP_PARTITION` (ESP, with a search fallback) and
  `$ROOTFS_IMG` (rootfs); it derives the stock entry from the boot kernel and
  the image's fixed
  `/etc/kernel/entry-token`, never from `/etc/machine-id`.
- `27-launcher` builds/fetches the package (and, in kiosk mode, the pinned
  Keyboard-Guide deb; and in both modes resolves the latest app debs) on the host
  (never inside the chroot), then mounts the
  rootfs with `lib/chroot.sh`, mounts `HOME_PARTITION` at the launcher user's
  real home, prepares the private `/tmp` staging directory (`staging.sh`; an
  existing `/tmp` stays 1777), runs `install-in-chroot.sh` and the helper
  scripts through `chroot_run`, removes the staging directory, rewrites only
  its owned `LAUNCHER_*` buildinfo keys (`lib/buildinfo.sh`), and unmounts the
  home image before `chroot_teardown` from its EXIT trap. The installer keeps
  its own private work directory and ADB guard under `/tmp` and removes them
  (guards are recovered on the next run after an interruption). The host owns
  `LAUNCHER_FIRSTBOOT` (`launchwizard` for kiosk, `none` otherwise) and
  `LAUNCHER_KEYBOARD_GUIDE_VERSION`, plus `LAUNCHER_APPS`,
  `LAUNCHER_APPS_MANIFEST_SHA256` and `LAUNCHER_APPS_COMPAT`; the installer
  owns the runtime keys.
  `lightdm-state.sh`, `user-service-link.sh`, `platform-marker.sh` and
  `staging.sh` must stay injectable through `--root` and covered by
  `tests/fixtures.sh`; `files/LaunchWizard.service` is covered as a static
  fixture.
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
  Ubuntu 26.04 runner (manual dispatch or push to `test/full-build`) with a
  matrix over `LAUNCHER_MASK_LIGHTDM=yes`/`no`,
  including the CardputerZeroQ driver build and EFI boot setup (stage 25),
  EFI verification/provenance (stage 26), the launcher build/install
  (stage 27) and the SE0 SPI devcfg
  update (stage 28). It uses
  `ZSTD_LEVEL=12`, caches `cache/` keyed by
  `hashFiles('config/build.conf')` (the cache also holds
  `cache/launcher-github-source`; app debs are resolved per build under
  `work/`, not cached), installs `device-tree-compiler`,
  `dosfstools`, the aarch64 cross toolchain, `libfreetype-dev`,
  `libpng-dev`, `unzip`, `pkg-config`, `curl` and `python3-venv` plus a `scons` venv
  (`LAUNCHER_SCONS`), runs `tests/verify-image.sh`,
  `tests/verify-driver.sh`, `tests/verify-launcher.sh`,
  `tests/verify-efi.sh`, `tests/verify-devcfg.sh` and `tests/size-report.sh`,
  asserts stages 25/26/27/28 actually ran (no SKIP/disabled stage), that
  `LAUNCHER_LIGHTDM_STATE` is `masked` for `yes` and `disabled` for `no`,
  that stage 27 logged ownership normalization, the LaunchWizard first-boot
  flow, `Keyboard-Guide <version> installed` and `CardputerZero apps installed:
  <N> packages`, that `devcfg_a`/`devcfg_b` map to the pinned SPI payload, and
  that `size-report.txt` contains `LAUNCHER_FIRSTBOOT=launchwizard`,
  `LAUNCHER_KEYBOARD_GUIDE_VERSION`, `LAUNCHER_APPS_COMPAT`, every manifest
  app row and the compat provider, LaunchWizard unit ordering/enable link,
  first-boot markers, Keyboard-Guide version/files, `arduino` shadow
  aging/`passwd -S`, root-owned `/`, `/etc`, `/usr`, and absent Raspberry Pi
  OOBE artifacts; and uploads `dist/` as
  `unoq-image-mask-<yes|no>` (`compression-level: 0`), plus
  `size-report-mask-<yes|no>` (including launcher, driver, EFI, devcfg,
  LaunchWizard/Keyboard-Guide/account, CardputerZero app/compat-provider,
  LightDM, group/update-lock and `/tmp` inventory) and
  `build-log-mask-<yes|no>`.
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
- The upstream CardputerQ installer (`scripts/install-system.sh`, invoked by
  stage 25) makes the merged-DTB entry (`cardputerzeroq.conf`) the default and
  sets `timeout 0`, so the systemd-boot menu is not shown unless a key is held
  during boot. The stock entry remains the fallback; select it from the boot
  menu or run `cardputerzeroq-boot-mode stock` then reboot. The script finds
  the stock entry for the running kernel by version and does not depend on
  `/etc/machine-id`. Online installs also update the EFI variables when
  efivarfs is writable.
- Image stages cannot clear EFI variables already stored in a used device's
  NVRAM. If an old `LoaderEntryDefault` or `LoaderConfigTimeout` exists, the
  first boot may follow it instead of the image's `loader.conf`; run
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
  remain separate upstream/manual steps. SE0 SPI **is** handled by stage 28
  (devcfg only); it does not flash the M5IO-HUB MCU firmware.
- The stock UNO Q `devcfg` programs SE0 as I2C, which makes `geni_spi` fail
  with `Invalid proto 3` and prevents `m5io-hub-*`/backlight/keyboard/audio
  GPIO from probing (symptoms: black panel, `cpq-audio-gpio.service`
  "MIC_EN line not found", APPLaunch "No keyboard device found"). Stage 28
  maps `devcfg_a`/`devcfg_b` to Arduino's `devcfg_SPI.mbn` in
  `flash/rawprogram*.xml`; a full-image flash writes the SPI payload. A
  partial flash that skips `devcfg_a`/`devcfg_b`, or an image built before
  stage 28, leaves the stock devcfg in place and the failure persists. The
  stock `flash/devcfg.mbn` remains in the archive for reference/stock boot;
  never overwrite it with the SPI payload.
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
- The tracked driver source currently needs no local backports: the 7.2.11
  PM4125 audio override guard (`pm4125_codec_free` hw_free guard in
  `modules/CardputerQ/audio/kernel/pm4125.c`) was merged upstream (commit
  `43ca211f42451d2bb75052a05616954ff748b6c8`, included in `main`), and
  `stages/25-cardputerzeroq/patches/` is empty. If pinning `CPQ_REF` to an
  older commit, re-check patches; record any future backport in `CPQ_PATCHES`.
  The Raspberry Pi-only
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
- The launcher version is deliberately `0.6.112+cpq.2b9281f`: the `+cpq`
  suffix makes it newer than the matching `launcher-v0.6.112` release so the
  launcher's in-app updater does not overwrite it. For the Q first release the
  image additionally holds `applaunch` (`Status: hold ok installed`) and masks
  `applaunch-updater.service`; the AppStore/apps updater and normal system
  security updates stay enabled. Bump `LAUNCHER_REF` and `LAUNCHER_VERSION`
  together; enabling Q OTA later requires a separate review of the updater
  compatibility/rollback contract (the image does not implement
  `X-APPLaunch-CardputerQ`).
- Each build resolves the latest non-prerelease GitHub release for each of
  the 13 CardputerZero apps defined in `stages/27-launcher/apps.tsv` and
  records the resolved versions in `/etc/buildinfo` (`LAUNCHER_APPS`); the
  definitions manifest SHA256 is `LAUNCHER_APPS_MANIFEST_SHA256`. The
  resolver selects the single asset matching the manifest's prefix and
  `_m5stack1_arm64.deb`, verifies GitHub's SHA256 digest when the API provides
  one (otherwise records the downloaded file's SHA256), and fails on missing
  or ambiguous assets. API calls use `GH_TOKEN`/`GITHUB_TOKEN` when set (the
  full-build workflow passes `github.token`); otherwise the anonymous rate
  limit applies. There is no app updater on the device. Missing runtime dependencies come
  from the image's apt repositories (`apt-get update` inside the chroot):
  `libcamera-ipa`/`libcamera0.8` from `trixie-backports` (installed with
  `--no-upgrade`) plus `libfmt10`, `libcjson1`, `ffmpeg`, `pulseaudio-utils`
  and FactoryTest's tools; on 20261109 this is about 97 packages / 168 MiB
  installed. The Cap-CC1101 packages' Raspberry Pi-only `raspi-utils-*`
  dependencies are satisfied by the empty `cardputerq-raspi-utils-compat`
  provider (`0~unoq1`), because their arm64 binaries only use `libgpiod`.
  The installer fails if any preinstalled package is removed or changes
  version; never replace that guard with a blanket apt upgrade. The
  sudo-backed Cap-CC1101-NFC/SubG-Chat and Cap-LoRa-1262-GPS apps require the
  `gpio` group for their packaged sudoers rules, and FactoryTest's
  Wi-Fi/power polkit rules use the `factory-test` group; stage 27 adds only
  the launcher user to both. On-device app behaviour (radio paths, camera
  stack, FactoryTest probes) still needs hardware acceptance.
- The launcher's per-user enable link lives on the separate home partition
  (`disk-sdcard.img3`, mounted at `/home/arduino/`). Do not write it to the
  rootfs `/home/arduino` directory: the home partition hides that path at
  boot. The home image exists only on UNO Q upstream images; stage 27 fails
  fast if `HOME_PARTITION` is missing. `user-service-link.sh` only repairs
  the managed link: the home mount root and existing parent directories must
  be owned by the launcher UID/GID and traversable, existing `.config`
  permissions and user files are kept, only missing directories are created,
  parent symlinks escaping the home are rejected, and regular files/unknown
  links/foreign targets abort instead of being overwritten.
- `27-launcher` leaves Arduino's `adbd` and `/adb_keys` untouched and removes
  only CardputerZero's `cardputer-adb-hotplug` unit/links. The ADB guard
  records `LAUNCHER_ADBD_*` and `/adb_keys` state strings
  (`absent` or `present:file:uid:gid:mode:sha256` / `present:symlink:...`) and
  restores from backup on failure; the hash/metadata is never raw key content.
  `verify-launcher.sh` checks before/after equality, live type/owner/mode/
  content and hotplug/adbd drop-in absence. The APPLaunch Settings → ADB
  toggle still calls the CardputerZero helper, which targets the RPi USB
  gadget; do not use it on UNO Q without testing.
- The Q image boots into LaunchWizard first boot (kiosk mode): the pinned
  Keyboard-Guide release deb runs once from `run-keyboard-guide`, then
  LaunchWizard configures the fixed `arduino` account/password and hands off
  to APPLaunch. The launcher-side Q branch must keep `arduino` fixed, treat
  `arduino/arduino` as factory state, skip Zero-only account migration/
  desktop/LightDM/`raspi-config`/`piwiz`, and re-enable/start APPLaunch. The
  image side installs `LaunchWizard.service` (Q unit, `After` local-fs,
  systemd-user-sessions, cpq-audio-gpio and `user@1000`; no Plymouth/LightDM),
  enables it in `multi-user.target.wants`, writes `/var/lib/LaunchWizard`
  root:root 0700 with root:root 0600 `run-oobe`/`run-keyboard-guide` markers,
  removes stale expansion/migration journals, and sets `arduino:arduino` with
  `chage -d 1 -M 99999 -I -1 -E -1`. `verify-launcher.sh` checks the unit
  content/ordering/enable link/not-masked state, markers, Keyboard-Guide
  package/binary/audio/desktop, the `arduino` shadow hash/password match/
  `passwd -R -S` P/`chage -R -l`, and still rejects Raspberry Pi OOBE
  artifacts (`piwiz`, `99-cardputerzero-firstboot.conf`,
  `50-launchwizard-autologin.conf`, `userconfig`). `LAUNCHER_KIOSK=no` skips
  LaunchWizard/Keyboard-Guide/password setup and records `none` buildinfo
  values.
- The upstream image's `/`, `/etc` and `/usr` inodes are owned by 1001:1001,
  which makes systemd-tmpfiles/urm.service fail with an unsafe path
  transition. Stage 27 runs `chown 0:0 / /etc /usr` early (modes preserved,
  `/home`/user data untouched) and `verify-launcher.sh` checks all three are
  root:root and not group/other writable. Do not replace this with a broad
  recursive chown.
- The image-owned `/etc/applaunch/platform` marker contains exactly
  `cardputerq` or `cardputerq\n` (root:root 0644; `/etc/applaunch` root:root
  0755, no writable non-root parent path) and is written before `dpkg -i`.
  NUL padding, CRLF and extra lines are rejected, matching the launcher
  C++/shell validators; `platform-marker.sh` documents the fixture-only
  `PLATFORM_TEST_OWNER` override used by unprivileged tests (production
  default is 0:0). Stage 27 uses it to keep the shared package on the Q path
  (ADB migration/updater guards) and records `LAUNCHER_PLATFORM=cardputerq`.
- Q permission model: `cpq-network`, `cpq-rfkill`, `gpio` and `factory-test`
  are groups containing only `arduino`; the launcher user is also in upstream
  `audio`, `video`, `input` and `gpiod`. `gpio` exists for the packaged
  `%gpio` sudoers rules of the three sudo-backed apps; `factory-test` is the
  FactoryTest polkit group. `/etc/polkit-1/rules.d/49-cpq-network.rules`
  grants only the four NetworkManager actions to `cpq-network`;
  `/etc/udev/rules.d/99-cardputerq-rfkill.rules` sets `/dev/rfkill` to
  `cpq-rfkill` 0660. `verify-launcher.sh` scans `/etc`, `/run` and vendor
  (`/usr/lib`) udev rules: an earlier rfkill rule (e.g. Debian's
  `50-udev-default.rules` MODE 0664) is reported as overridden, while a later
  GROUP/MODE rule that would override ours fails verification.
  `cpq-audio-gpio.service.d/40-cpq-timeout.conf` adds
  `TimeoutStartSec=30s`; `user@1000` `After`/`Wants` the GPIO service. Do not
  turn these into broad polkit/sudo grants or world-writable nodes.
- Kiosk mode (`LAUNCHER_KIOSK=yes`) runs the offline LightDM state machine:
  installed + unmasked -> `systemctl --root=/ disable lightdm.service` plus
  explicit removal of `display-manager.service`/`*.wants`/`*.requires` enable
  links; `LAUNCHER_MASK_LIGHTDM=yes` (default) then creates
  `/etc/systemd/system/lightdm.service -> /dev/null`, `no` creates no mask.
  A valid pre-existing mask is preserved (`masked`, `premasked=yes`, no
  disable/unmask); `mask=no` never removes one; absent LightDM -> `absent`;
  `LAUNCHER_KIOSK=no` -> `unchanged` and leaves LightDM/`default.target`/
  linger unchanged. Debian's package-managed SysV layout
  (`/etc/init.d/lightdm` with LSB `Provides: lightdm`, `DAEMON=/usr/sbin/lightdm`,
  `DEFAULT_DISPLAY_MANAGER_FILE=...`, `start-stop-daemon`, plus
  `/etc/rc0..6.d/[SK]##lightdm` links, Debian defaults K01 in rc0/1/6 and S30
  in rc2-5, to `../init.d/lightdm`) is recognised and verified, not treated
  as a conflict: with the native unit
  present, `systemd-sysv-generator` logs "Native unit ... already exists,
  skipping", so the native disable/mask remains effective and the
  package-owned SysV files are left in place. Unknown/custom init scripts,
  wrong rc names/directories/targets, non-symlink rc entries and orphan SysV
  files without the installed native unit fail. LightDM autologin
  (`lightdm.conf`, `/etc/lightdm/lightdm.conf.d`, vendor
  `/usr/share/lightdm/lightdm.conf.d`) is reported as neutralized and does
  not fail kiosk builds; TTY/serial autologin (`getty`/`serial-getty`/
  `console-getty` units/drop-ins including vendor dirs, or `inittab`) remains
  a hard conflict. Corrupt/unknown top-level units, runtime masks,
  unrecognized aliases, other display managers and unsafe
  `Wants`/`Requires` dependencies still fail. Do not use
  `find -name lightdm.service -delete`: it removes the legitimate mask.
  `default.target` becomes `multi-user.target`; verification resolves
  equivalent relative/bare targets. Linger is root:root 0644.
  To revert a flashed masked kiosk image: `systemctl unmask lightdm.service`
  first, then `systemctl set-default graphical.target`,
  `systemctl enable lightdm.service` and remove
  `/var/lib/systemd/linger/arduino` plus the home-partition `APPLaunch.service`
  enable link; LightDM autologin configs remain on disk and would take effect
  again if LightDM is re-enabled, so review/remove them before expecting a
  login prompt; optionally unhold `applaunch`/remove the updater mask when
  moving to a supported update path. Rebuild the desktop variant from a clean
  baseline with `LAUNCHER_KIOSK=no`; switching flags on an already-modified
  rootfs is not a rollback.
- Rootfs `/tmp` must stay root:root 1777 (sticky bit). Stage 27 stages its
  package/helpers in `/tmp/unoq-launcher.XXXXXXXX` (0700) and removes it on
  success and failure; the installer's `/tmp/unoq-launcher-work.*` and ADB
  guard are also removed (a leftover guard is recovered on the next run).
  `staging.sh cleanup` only accepts a direct child of `ROOT/tmp` with the
  `unoq-launcher.*` name; paths containing `/`, `.` or `..` components are
  rejected so a crafted `--dir` cannot traverse outside `/tmp`.
  The cached `/var/cache/APPLaunch/updates/installed.deb` is root:root 0600
  inside a root:root 0700 `updates/` directory; `verify-launcher.sh` enforces
  owner, mode and `LAUNCHER_SHA256`.
  `/etc/buildinfo` keys are rewritten, never appended: `LAUNCHER_*` keys
  appear once on rerun and `verify-driver.sh`/`verify-launcher.sh` reject
  duplicate keys.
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
  the CardputerQ panel, that first boot runs the Keyboard-Guide once and then
  LaunchWizard (factory `arduino/arduino` detected, password changeable,
  account stays `arduino`), that LaunchWizard hands off to APPLaunch with
  LightDM disabled/masked and no Pi OOBE/desktop artifacts, that the UID 1000
  user manager runs APPLaunch (linger), that `arduino` has the expected
  groups and the polkit/rfkill rules work without a login, that `applaunch`
  is held and `applaunch-updater.service` is masked, that `/tmp` is 1777 and
  `/`, `/etc`, `/usr` are root:root, and that Arduino's ADB path and
  `/adb_keys` still work.

## Safety

- Ask before deleting `cache/` (2.8 GB upstream + launcher SDK cache) or running
  `--clean-all`.
- Do not commit anything from `work/`, `cache/` or `dist/`.
- Do not run `stages/25-cardputerzeroq/build-in-chroot.sh` directly on the
  host or outside the image chroot; `run.sh` copies and runs it inside the
  mounted rootfs.
- Do not delete, rewrite or rename the stock systemd-boot entries, the stock
  DTB or `systemd-bootaa64.efi`; they are the fallback boot path. Change the
  default only through the upstream installer (stage 25) or
  `cardputerzeroq-boot-mode`.
- Stage 25's upstream installer modifies the ESP (`disk-sdcard.img1`) in
  place; stage 26 mounts it read-only. Keep the stock `loader.conf`
  comments/other options intact and leave the stock entry selectable.
- Stage 27 modifies the home partition (`disk-sdcard.img3`) in place and, in
  kiosk mode, disables/masks LightDM and sets `default.target` in the rootfs;
  it also writes the platform marker, Q groups/rules, audio timeout drop-in
  and the first-release update lock, installs the latest CardputerZero apps
  and their apt dependencies/compat provider, and keeps `/tmp` 1777. Never reformat or
  grow the home/rootfs partitions or change their UUIDs; never touch Arduino's
  `adbd.service` enablement or `/adb_keys` content/permissions (preserve them
  across `dpkg -i`); do not enable `LaunchWizard.service` or write Raspberry
  Pi OOBE markers on UNO Q. Only chown the `/`, `/etc` and `/usr` top-level
  inodes (never `/home` or user data); in kiosk mode the Q-specific
  `LaunchWizard.service` and its `run-oobe`/`run-keyboard-guide` markers are
  expected, while `LAUNCHER_KIOSK=no` skips them.
- Stage 28 edits only `EXTRACT_DIR/<top>/flash/`: it installs
  `devcfg_SPI.mbn` and changes the `filename` attribute of the
  `devcfg_a`/`devcfg_b` lines in `rawprogram*.xml`. Do not edit other flash
  XML attributes, `devcfg.mbn`, `boot.img`, `qupfw`, rawprogram offsets or
  any partition/disk image from this stage. Keep `CPQ_DEVCFG_SPI_SHA256`
  equal to the asset, and do not add public publishing of the Arduino devcfg
  payload without the user's decision.
- Redistributing Arduino firmware, kernel binaries or the Arduino name may be
  subject to licenses and trademarks. Do not add publishing to public
  releases without the user's decision.
