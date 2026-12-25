# Design notes

## Goal

Produce a product-specific UNO Q image while keeping the vendor bootloader,
kernel, stock DTB, boot entries and partition layout. The pipeline modifies
the ext4 root filesystem (`disk-sdcard.img2`), the FAT32 ESP
(`disk-sdcard.img1`) and the ext4 home partition (`disk-sdcard.img3`) for the
launcher's per-user enable link. It also updates the flash-programming
payload for `devcfg_a`/`devcfg_b` so SE0 (QUP0) boots in SPI mode for the
M5IO-HUB; stock `flash/devcfg.mbn`, `boot.img`, `qupfw` and all other vendor
firmware files remain unchanged.

On top of that, the image carries the CardputerZeroQ driver stack (stage
`25-cardputerzeroq`): kernel modules built against the image's own kernel,
DT overlays, udev/keymap/UAPI files and the audio userspace glue, with
provenance recorded in `/etc/buildinfo`. Stage `25-cardputerzeroq` mounts the
rootfs and the ESP and runs the upstream `modules/CardputerQ/install.sh`,
which installs the drivers and configures the merged DTB, second
systemd-boot entry, kernel `video=` option and boot-mode helper while
leaving the stock entry as the fallback. Stage `26-efi-boot` verifies that
boot layout and records EFI provenance. Stage `27-launcher` cross-builds the pinned CardputerZero APPLaunch
launcher on the build host, installs its arm64 `.deb` in the rootfs and
configures the UNO Q no-desktop startup path (platform marker, top-level
ownership normalization, user service on UID 1000, linger, LightDM disabled
and by default persistently masked, `multi-user.target`), Q wireless/audio
permissions and the first-release update lock while leaving Arduino's `adbd`
configuration intact. In kiosk mode it also installs the CardputerQ first-boot
flow: the pinned Keyboard-Guide release deb, `LaunchWizard.service` with
`run-oobe`/`run-keyboard-guide` markers, and the `arduino/arduino` factory
credentials with normalized aging, so first boot runs the keyboard guide, then
LaunchWizard's account/password setup, then hands off to APPLaunch.
Stage 27 also installs the 13 CardputerZero application release debs
(resolved from each repository's latest non-prerelease GitHub release on
every build and recorded in `/etc/buildinfo`)
(Recorder, Compass, Camera, FactoryTest, Files, Music, IR-Chat, Piano,
IR-Remote, Cap CC1101 SubG-Chat/NFC, Cap LoRa-1262/GPS) that pi-gen installs
and the upstream image lacks, letting apt supply their missing runtime
dependencies from the image repositories.
Stage `28-devcfg` installs Arduino's `devcfg_SPI.mbn` into the upstream
`flash/` set and maps `devcfg_a`/`devcfg_b` to it in `rawprogram*.xml`, so
the flasher programs the SPI devcfg required by the CardputerQ M5IO-HUB.

## Non-goals

- Rebuilding the kernel, U-Boot, ABL, firehose binaries or QDL XML (stage 28
  only replaces the devcfg programming payload; it does not regenerate
  `boot.img`, `qupfw` or the QDL XML structure).
- Supporting arbitrary boards. `BOARD` is an exact match in `info.json`.
- Producing a rootfs smaller than the upstream partition. Shrinking or growing
  the partition requires updating the QDL partition definition too.
- Full OTA/A-B update design. That is a separate layer (RAUC, SWUpdate,
  Mender, or Arduino's own updater).
- Replacing the vendor bootloader, kernel, stock DTB or stock boot entries
  (the devcfg `devcfg_a`/`devcfg_b` programming mapping is the sole vendor
  firmware change; the stock `flash/devcfg.mbn` stays in the archive).
  Stage 25's upstream installer only adds a new DTB file and a new
  systemd-boot entry, appends `CPQ_EFI_VIDEO` to `/etc/kernel/cmdline`, and
  switches `loader.conf` default/timeout; stage 26 verifies them, and the
  stock scheme remains as the fallback.
- MCU firmware (App/IAP/OTA images) and the spidev boot mode; upstream's
  raw-spidev IAP helper (`scripts/cardputerq/device/spidev_iap_flash.py`) is
  not installed. Those are separate upstream/manual steps.
- Cross-compiling the CardputerZeroQ modules from the x86_64 build host. The
  headers package ships arm64 build tools, so the modules are built inside
  the arm64 chroot.
- Enabling the launcher's Raspberry Pi/Zero OOBE path on UNO Q. The Q flow runs
  LaunchWizard in its CardputerQ mode: fixed `arduino` account with factory
  password `arduino` (password configurable by the wizard), the pinned
  Keyboard-Guide release deb, and a Q-specific `LaunchWizard.service`. It must
  not run `raspi-config`/rootfs expansion, account migration, Zero desktop/
  LightDM finalization, `piwiz`, `rpi-first-boot-wizard` autologin or Pi
  markers; those remain Zero-only.
- Replacing Arduino's ADB stack. `adbd` and `/adb_keys` are left as shipped;
  only CardputerZero's `cardputer-adb-hotplug` unit is removed.
- Designing a new on-device update/OOBE policy. The launcher's own updater is
  installed by its package and runs against the `launcher-latest` release
  channel; the image does not add an A/B or rollback scheme. For the Q first
  release the image instead holds `applaunch` and masks the
  applaunch-touching `applaunch-updater.service`, and does not implement
  `X-APPLaunch-CardputerQ`/OTA.
- Resizing or growing partitions on UNO Q. The rootfs/ESP/home layout stays
  vendor-owned; LaunchWizard's Q flow skips `raspi-config` rootfs expansion
  (that path is CardputerZero/Zero-only).

## Invariants

1. **Filesystem UUIDs are stable.** `30-clean` asserts the rootfs UUID did not
   change; the home partition's UUID must also stay unchanged because
   `/etc/fstab` references it by UUID. Never `mkfs` or `tune2fs -U` either
   image.
2. **The tar layout is stable.** `40-repack` tars the top-level entries of the
   extracted upstream tree, preserving the original directory name and the
   `disk-sdcard.img2` file name. `arduino-flasher-cli` accepts the result. The
   `flash/` directory keeps its upstream file names and gains only
   `devcfg_SPI.mbn`; `rawprogram0.xml` (and `rawprogram0.nouser.xml` when
   present) changes only the `filename` attribute on the `devcfg_a`/`devcfg_b`
   entries.
3. **No machine identity leaks.** `/etc/machine-id` is emptied, SSH host keys
   are removed and regenerated before `ssh.service`, logs and apt caches are
   removed.
4. **Provenance is recorded.** `/etc/buildinfo` contains the product name,
   upstream version, upstream sha256 and build timestamp; stage 25 writes
   (replacing its own keys on rerun) `CPQ_REPO`, `CPQ_COMMIT`, `CPQ_KVERS` and
   `CPQ_PATCHES`, and stage 26
   appends `CPQ_EFI_DTB`, `CPQ_EFI_ENTRY`, `CPQ_EFI_VIDEO`, `CPQ_BOOT_TIMEOUT`
   and `CPQ_STOCK_ENTRY`. Stage 27 appends `LAUNCHER_PACKAGE`, `LAUNCHER_VERSION`,
   `LAUNCHER_SHA256`, `LAUNCHER_SOURCE`, `LAUNCHER_REPO`, `LAUNCHER_COMMIT`,
   `LAUNCHER_USER`, `LAUNCHER_KIOSK`, `LAUNCHER_MASK_LIGHTDM`,
   `LAUNCHER_PLATFORM`, `LAUNCHER_LIGHTDM_STATE`,
   `LAUNCHER_LIGHTDM_PREMASKED`, `LAUNCHER_FIRSTBOOT`,
   `LAUNCHER_KEYBOARD_GUIDE_VERSION` and the ADB preservation keys
   (`LAUNCHER_ADBD_*`, `LAUNCHER_ADB_KEYS_*`) plus `LAUNCHER_APPS`
   (`pkg=version,...`), `LAUNCHER_APPS_MANIFEST_SHA256` and
   `LAUNCHER_APPS_COMPAT`. Keys owned by a stage are
   replaced, never duplicated; the verifiers reject duplicate keys. Stage 28
   records the devcfg pin and flash path in `work/devcfg.env`; the artifact's
   flash payload and the mapping are verified by `tests/verify-devcfg.sh`,
   `tests/size-report.sh` and the full-build assertions rather than
   `/etc/buildinfo` (the stage is root-free and does not mount the rootfs).
5. **Pinned inputs.** `UPSTREAM_VERSION` + `UPSTREAM_SHA256` are checked
   against `info.json`; a mismatch fails the build. `CPQ_REF` selects the
   CardputerZeroQ driver source on `m5stack-linux-dtoverlays` (default `main`
   = latest upstream; the resolved commit is recorded as `CPQ_COMMIT`; set a
   full commit for reproducible builds). Optional local backports live in
   `stages/25-cardputerzeroq/patches/` (currently none) and are recorded as
   `CPQ_PATCHES`.
   `CPQ_DEVCFG_SPI_SHA256` pins the Arduino `devcfg_SPI.mbn` payload; stage 28
   refuses to install an asset whose SHA256 differs and the verifier reports
   the same pin.
   The launcher defaults to building a pinned `LAUNCHER_REF` at
   `LAUNCHER_VERSION`; a prebuilt override requires a sha256 for URLs and the
   package `Version` must match `LAUNCHER_VERSION`.
   Keyboard-Guide is pinned to a release deb
   (`KEYBOARD_GUIDE_VERSION`/`KEYBOARD_GUIDE_URL`/`KEYBOARD_GUIDE_SHA256`);
   every acquisition path (URL or `KEYBOARD_GUIDE_DEB_FILE`) verifies the
   SHA256 and the package name/`arm64`/version.
   The CardputerZero app definitions live in `stages/27-launcher/apps.tsv`
   (`package`, GitHub repository, release asset prefix, installed binary and
   desktop entry per app). On every build stage 27 resolves the latest
   non-prerelease release with a single matching `m5stack1_arm64.deb` asset,
   uses GitHub's SHA256 digest when provided, validates the package metadata
   on the host and again inside the chroot, and records the resolved versions
   as `LAUNCHER_APPS`. The static definitions manifest SHA256 is recorded as
   `LAUNCHER_APPS_MANIFEST_SHA256`; app versions are intentionally not pinned.
6. **Driver modules match the image kernel.** Stage 25 builds inside the
   arm64 chroot against `linux-headers-<kver>` from the image's apt repo,
   always includes the boot kernel from `info.json`, runs `depmod`, and fails
   if any installed `.ko`'s `vermagic` does not start with `<kver>`.
7. **Build-only toolchain is purged.** Unless `CPQ_KEEP_BUILD_DEPS=yes`, the
   stage removes the apt packages it added (`gcc`, `make`, `cpp`,
   `device-tree-compiler`, kernel headers, `CPQ_BUILD_PACKAGES`), except
   `kmod`: depmod/modinfo/modprobe are runtime tools, so `kmod` stays if the
   stage installed it. The image keeps no compiler or kernel headers from
   the driver build.
8. **Vendor bootloader, kernel, stock DTB and stock entries stay untouched**
   (except the devcfg programming payload below).
   The pipeline never replaces `systemd-bootaa64.efi`, the boot kernel or the
   stock DTB (`/dtb/qcom/qrb2210-arduino-imola.dtb` and its overlays), and
   never edits the stock entries under `/loader/entries/`. Stage 25 mounts the
   ESP and the upstream installer only adds
   `/dtb/qcom/qrb2210-arduino-imola-cardputerzeroq.dtb` and
   `/loader/entries/cardputerzeroq.conf` (extending its `options` with
   `CPQ_EFI_VIDEO`), appends `CPQ_EFI_VIDEO` once to `/etc/kernel/cmdline`,
   switches `loader.conf` to that entry with `CPQ_EFI_TIMEOUT`, and installs
   `cardputerzeroq-boot-mode`; stage 26 only verifies these changes. It never
   regenerates U-Boot `boot.img` or changes the partition layout.
   Stage 28 only adds `flash/devcfg_SPI.mbn` and maps `devcfg_a`/`devcfg_b` to
   it; stock `flash/devcfg.mbn`, `boot.img`, `qupfw` and all other flash files
   stay unchanged.
9. **Merged DTB comes from the image's own DTB.** The upstream installer
   (invoked by stage 25) merges the boot kernel's
   `/usr/lib/linux-image-<kver>/qcom/qrb2210-arduino-imola.dtb` with
   `qrb2210-arduino-imola-video_sound-usbc.dtbo`, `cardputerq-overlay.dtbo`
   and `jd9852a.dtbo`, and fails unless the result enables SE0 SPI, disables
   SE0 I2C and the ANX7625 encoder, binds `spidev@0` to `m5stack,m5io-hub`
   and contains `elida,jd9852` and `m5stack,bq27220-m5`. Stage 26 verifies
   the installed merged DTB.
10. **Stock scheme remains selectable.** The stock boot-kernel entry stays in
    place as the default-device-tree fallback. `loader.conf` selects the
    driver entry by default with `timeout 0` (menu forced by holding a key),
    and `cardputerzeroq-boot-mode {normal|driver|stock|status}` switches the
    default on the device without depending on `/etc/machine-id`.
11. **The launcher is installed for UID 1000 without changing ADB.** The
    package is validated (`applaunch`, arm64, expected version) before
    installation. Its user unit is enabled only for the launcher user on the
    persistent home partition; no global `/etc/systemd/user` enable link is
    shipped; the managed link is repaired conservatively (home mount root and
    existing parent directories owned by the launcher UID/GID and traversable,
    existing `.config` permissions/content preserved, only missing directories
    created, escaping parent links and unknown/foreign entries fail). Before
    `dpkg -i` the image-owned `/etc/applaunch/platform` marker is written
    (`cardputerq` or `cardputerq\n`, root:root 0644 in a root:root 0755
    directory; NUL padding, CRLF and extra lines rejected like the launcher
    validators). In kiosk mode LightDM is
    disabled and (unless `LAUNCHER_MASK_LIGHTDM=no`) persistently masked at
    the exact top-level `/etc/systemd/system/lightdm.service -> /dev/null`,
    managed enable links are explicitly removed, and `default.target` is
    `multi-user.target`; a valid pre-existing mask is preserved, `mask=no`
    never creates/unmasks one, absent LightDM is `absent`, `kiosk=no` is
    `unchanged` (verification fails nonzero on mismatch). Debian trixie's
    package-managed `/etc/init.d/lightdm` and
    `/etc/rc0..6.d/[SK]##lightdm` links (Debian defaults: K01 in rc0/1/6,
    S30 in rc2-5) are recognised/verified as managed: the installed native
    unit makes
    `systemd-sysv-generator` skip generation, so disable/mask stays effective
    and the package-owned SysV files remain; unknown/custom SysV paths,
    orphan SysV files, corrupt top-level units, runtime masks,
    unrecognized aliases and other display managers fail. LightDM autologin
    configs (`lightdm.conf`, `/etc/lightdm/lightdm.conf.d`, vendor
    `/usr/share/lightdm/lightdm.conf.d`) are recorded/reported as neutralized
    while LightDM is disabled/masked/absent; TTY/serial autologin remains a
   hard conflict. The cached
   `/var/cache/APPLaunch/updates/installed.deb` is root:root 0600 inside a
   root:root 0700 directory. `adbd.service` and `/adb_keys`
   type/owner/mode/target/content are
   preserved (backup restored via an EXIT trap), and
   `cardputer-adb-hotplug.service` is not shipped/enabled. The upstream
   1001:1001 ownership of `/`, `/etc` and `/usr` is normalized to root:root
   (modes preserved; `/home` and user data untouched) so systemd-tmpfiles/
   `urm.service` do not hit an unsafe path transition. In kiosk mode
   `LaunchWizard.service` (root:root 0644, enabled in
   `multi-user.target.wants`, not masked, `After` local-fs,
   `systemd-user-sessions`, `cpq-audio-gpio` and `user@1000`, no Plymouth/
   LightDM), its root:root 0700 state dir with root:root 0600 `run-oobe`/
   `run-keyboard-guide` markers, the pinned Keyboard-Guide deb and the
   `arduino/arduino` factory password/aging are installed; stale expansion/
   migration journals are removed. No Raspberry Pi OOBE artifacts (`piwiz`
   autostart, `99-cardputerzero-firstboot.conf`,
   `50-launchwizard-autologin.conf`, `userconfig`) are written, and
   `LAUNCHER_KIOSK=no` skips LaunchWizard/Keyboard-Guide/password setup and
   records `LAUNCHER_FIRSTBOOT=none`/`LAUNCHER_KEYBOARD_GUIDE_VERSION=none`.
12. **Launcher hardware depends on the boot scheme.** The launcher's compiled
    `cpos` defaults expect the CardputerQ JD9852 panel (`/dev/fb_lcd` from
    `msm_dpu`), the M5IO-hub keyboard/backlight and `m5io-hub-gpio`. These
    exist only under the merged DTB installed by the upstream installer in
    stage 25; the stock boot
    entry remains a fallback for stock hardware, not a launcher target.
13. **Q permissions are narrow and explicit.** Stage 27 creates system groups
    `cpq-network` and `cpq-rfkill` containing only the launcher user, ensures
    the launcher user is in the upstream `audio`, `video`, `input` and
    `gpiod` groups, and installs `/etc/polkit-1/rules.d/49-cpq-network.rules`
    (four NetworkManager actions for `cpq-network`) and
    `/etc/udev/rules.d/99-cardputerq-rfkill.rules` (`/dev/rfkill`, group
    `cpq-rfkill`, mode 0660). Verification scans `/etc`, `/run` and vendor
    udev rule directories and fails on a later rule that would override the
    rfkill GROUP/MODE, while reporting earlier overridden rules. It adds the
    `cpq-audio-gpio.service.d/40-cpq-timeout.conf` (`TimeoutStartSec=30s`)
    drop-in and `user@1000` `After`/`Wants` ordering. No unrelated groups,
    broad admin polkit rules or world-writable device nodes are added.
14. **Q first-release update lock.** Stage 27 runs `apt-mark hold applaunch`
    (recorded as `Status: hold ok installed`) and masks only
    `applaunch-updater.service` when shipped; the apps updater and normal
    system security updates remain available. No `X-APPLaunch-CardputerQ`
    field or OTA path is added, and no partition resizing/expansion is done.

## Stage contract

`build.sh` exports the config and directories, then runs each
`stages/<name>/run.sh` as a subprocess. Stages communicate through:

- `work/upstream.env`: `VERSION`, `URL`, `SHA256`, `KERNEL`, `OS`, `BOARD`,
  `TARBALL`
- `work/image.env`: `EXTRACT_DIR`, `EXTRACT_TOP`, `ROOTFS_IMG`, `ROOTFS_UUID`
- `work/devcfg.env`: `DEVCFG_SPI_FILE`, `DEVCFG_SPI_SHA256`, `DEVCFG_FLASH_DIR`
- `work/artifact.env`: `ARTIFACT`, `ARTIFACT_SHA256`, `VERSION`

Stages run in sorted order: `00-fetch` → `10-extract` → `20-customize` →
`25-cardputerzeroq` → `26-efi-boot` → `27-launcher` → `28-devcfg` →
`30-clean` → `40-repack` → `50-publish`.

`25-cardputerzeroq` uses `lib/chroot.sh` for the mount/chroot lifecycle. It
sources the helpers, loop-mounts the rootfs, binds `/dev`, `/dev/pts`,
`/proc` and `/sys`, replaces `/etc/resolv.conf` and blocks service starts
with `policy-rc.d`, mounts the ESP (`$(dirname "$ROOTFS_IMG")/$ESP_PARTITION`)
at `$MNT/boot/efi`, and calls `chroot_run` to execute
`stages/25-cardputerzeroq/build-in-chroot.sh` inside the chroot. After the
build deps are installed, `build-in-chroot.sh` delegates to the upstream
`modules/CardputerQ/install.sh --no-deps`, which owns the driver build,
DTB merge/validation, ESP DTB/entry, `video=` option, boot-mode helper,
audio enable and cleanup. An EXIT trap unmounts the ESP and calls
`chroot_teardown`, which restores the replaced files and unmounts in reverse
order. The stage needs network on the host (sparse git fetch of the driver
source at `CPQ_REF`, default `main`, into `work/cardputerzeroq-src`) and
inside the chroot (`apt-get`). It writes no new state file; its output is the
modified rootfs, the modified ESP and the replaced `/etc/buildinfo` `CPQ_*`
driver lines. `CPQ_ENABLE=no` makes it exit 0 without touching the image.

`26-efi-boot` mounts the ESP
(`$(dirname "$ROOTFS_IMG")/$ESP_PARTITION`, usually `disk-sdcard.img1`)
read-only at `work/esp` and the rootfs (`ROOTFS_IMG`) at `work/rootfs`. Its
EXIT trap unmounts both. It verifies the layout produced by stage 25's
upstream install (stock DTB/overlay equality, merged DTB validation, stock
entry untouched, driver entry/devicetree/options/linux/initrd, loader.conf
default/timeout, installed boot-mode helper), appends the
`CPQ_EFI_*`/`CPQ_BOOT_TIMEOUT`/`CPQ_STOCK_ENTRY` lines to
`/etc/buildinfo`, and is rerunnable with `--only 26-efi-boot`.
`CPQ_ENABLE=no` skips it.

`27-launcher` obtains the launcher `.deb` on the host: by default it runs
`stages/27-launcher/build-launcher.sh` for the pinned `LAUNCHER_REF`/version
(reusing `cache/launcher-github-source` for the launcher SDK/third-party
downloads), or uses `LAUNCHER_DEB_FILE` / `LAUNCHER_DEB_URL`+`SHA256`. It then
obtains the pinned Keyboard-Guide release deb in kiosk mode
(`KEYBOARD_GUIDE_URL`+`KEYBOARD_GUIDE_SHA256` cached under
`work/keyboard-guide-deb/`, or `KEYBOARD_GUIDE_DEB_FILE`, always SHA256- and
metadata-validated). In both kiosk and desktop mode it also reads
`LAUNCHER_APPS_MANIFEST`, queries each repository's latest non-prerelease
GitHub release (authenticated with `GH_TOKEN`/`GITHUB_TOKEN` when set),
selects the single asset matching the manifest's prefix, downloads/validates
that app deb into `work/cardputerzero-apps` (or `LAUNCHER_APPS_CACHE_DIR`) and
stages the resolved versions with a generated manifest. It then
mounts the rootfs with `lib/chroot.sh`, mounts `HOME_PARTITION` at the
launcher user's `/home/arduino` mountpoint, validates the image `/tmp`
(1777, never chmod'ed) and creates a private root-only staging directory
under it, copies the package, installer, injectable helpers (`lightdm-state.sh`,
`user-service-link.sh`, `platform-marker.sh`, `staging.sh`), `lib/rootpath.sh`,
`lib/buildinfo.sh`, the app debs plus generated `apps.tsv` and the managed
rule/drop-in/unit files (including `keyboard-guide.deb` in kiosk mode), and runs
`install-in-chroot.sh` inside the chroot. The installer writes
top-level ownership normalization (`chown 0:0 / /etc /usr`), then
`/etc/applaunch/platform` (and runs its verifier) and the `gpiod` tmpfiles
override before `dpkg -i`,
guards `/adb_keys`/`adbd` and removes `cardputer-adb-hotplug` residues,
applies the update lock, installs Keyboard-Guide (kiosk) and CardputerZero
apps, applies groups/rules/audio timeout, per-user link repair and
kiosk/LightDM state,
and in kiosk mode configures the arduino factory credentials, LaunchWizard
unit/enable link/markers, and writes its `/etc/buildinfo` keys. The host script
then removes the staging directory, checks that no private work directory or
ADB guard leaked and that the platform marker/keyboard-guide/LaunchWizard
artifacts exist, checks the app binaries/desktop entries, rewrites only its
own `LAUNCHER_*` keys (including `LAUNCHER_FIRSTBOOT`,
`LAUNCHER_KEYBOARD_GUIDE_VERSION`, `LAUNCHER_APPS`,
`LAUNCHER_APPS_MANIFEST_SHA256` and `LAUNCHER_APPS_COMPAT`), and records the
launcher provenance. The
EXIT trap unmounts the home image first and then calls `chroot_teardown`. It
leaves no new state file; `LAUNCHER_ENABLE=no` skips it. It is rerunnable with
`--only 27-launcher` once earlier state exists. The stage does not create new
static state for later stages; its output is the modified rootfs, the home
partition and the buildinfo lines.

`28-devcfg` is host-side and root-free. It locates the upstream
`$(dirname "$ROOTFS_IMG")/flash` directory, checks the pinned devcfg asset
SHA256, copies it to `flash/devcfg_SPI.mbn`, rewrites the
`filename` attribute of the `devcfg_a`/`devcfg_b` `<program>` entries in
`flash/rawprogram*.xml` (the current image has `rawprogram0.xml`; older
layouts also have `rawprogram0.nouser.xml`), and writes `work/devcfg.env`.
It leaves stock `flash/devcfg.mbn` and every other flash file untouched.
`40-repack` includes the modified `flash/` directory in the artifact.
`CPQ_ENABLE=no` skips it; it is rerunnable with `--only 28-devcfg` once
`work/image.env` exists and is idempotent.

Stages are individually rerunnable as long as the state files exist. The
directories `work/`, `cache/` and `dist/` are git-ignored.

## CardputerZeroQ driver stage

Stage `25-cardputerzeroq` adds M5Stack CardputerZeroQ hardware support to the
rootfs between customization and cleanup. Upstream calls the platform
**Cardputer.Q** and keeps its sources in `modules/CardputerQ/`; the pipeline
keeps **CardputerZeroQ** for the product, stage, config and EFI names (stage
`25-cardputerzeroq`, `CPQ_*`, `cardputerzeroq.conf`,
`qrb2210-arduino-imola-cardputerzeroq.dtb` and the boot-entry title).

**Source and tracking.** `run.sh` sparse-fetches `m5stack-linux-dtoverlays`
`main` at `CPQ_REF` on the host (the `cpQ` branch was merged into `main`;
default `CPQ_REF=main` resolves the latest upstream commit on every build,
recorded as `CPQ_COMMIT`; set a full commit for reproducible builds) into
`work/cardputerzeroq-src`. The sparse checkout contains only the modules the
build needs: `modules/CardputerQ`, `modules/tca8418-1.0`, `modules/jd9852a`,
`modules/bq27220-1.0`, `modules/imu-1.0` and `modules/m5pmic`. `run.sh`
resolves the commit, logs the resolved `CPQ_COMMIT` when `CPQ_REF` is a
branch, applies local
backports from `stages/25-cardputerzeroq/patches/` (currently none), and copies the modules
tree into the chroot. Bump `CPQ_REF` only together with a verified build,
after checking `git ls-remote <url> main`; when tracking `main`, the resolved
commit is recorded in `/etc/buildinfo`. The previous 7.2.11
`pm4125_codec_free` guard against removing a stale SoundWire stream on a
repeated `hw_free` was merged upstream (commit
`43ca211f42451d2bb75052a05616954ff748b6c8`, included in `main`);
upstream `modules/CardputerQ/audio/kernel/pm4125.c` already returns early
when no stream is attached and clears `sruntime` after removal. Applied
patches, if any, are recorded as `CPQ_PATCHES` in `/etc/buildinfo`.

**Kernels.** The boot kernel is derived from the `KERNEL` field selected from
`info.json` (`linux-image-7.2.11-arduino1+` → `7.2.11-arduino1+`). It is
always built and must be installed in the image. `CPQ_KVERS` (comma or space
separated) can add other kernels installed in the image; it must include the
boot kernel, or the stage fails before building.

**Build inside the chroot.** The stage mounts the rootfs with `lib/chroot.sh`
and runs `build-in-chroot.sh` inside the arm64 chroot:

- Installs build-only dependencies with apt: `gcc`, `make`, `cpp`,
  `device-tree-compiler`, `kmod`, and `linux-headers-<kver>` for each kernel,
  plus any packages in `CPQ_BUILD_PACKAGES`. `libc6-dev` is intentionally not
  installed: gcc only recommends it, and installing it would drag in a newer
  `libc6` and upgrade the vendor glibc package set. If the install does
  change a preinstalled package, the stage warns; it does not downgrade it.
- Instead of reimplementing the install steps, it runs the upstream
  `modules/CardputerQ/install.sh --no-deps --arch arm64` inside the chroot
  with `ROOTFSPATH=/`, `KVERS`, `BOOT_KVER`, `ESP_PATH=/boot/efi`,
  `OVERLAYDIR=/boot/firmware/overlays`, `KERNEL_CMDLINE=/etc/kernel/cmdline`,
  `BOOT_ENTRY`, `BOOT_TIMEOUT` and `BOOT_VIDEO_ARG` (from `CPQ_EFI_*`). The
  installer builds with the image's own compiler and headers, so vermagic
  matches the booting kernel. `install.sh` finds each kernel's headers in
  `<rootfs>/lib/modules/<kver>/build` or `<rootfs>/usr/src/linux-headers-<kver>`;
  the sibling module dirs
  (`TCA8418_DIR`, `JD9852A_DIR`, `BQ27220_DIR`, `IMU_DIR`, `M5PMIC_DIR`) and
  audio `UPDATESDIR` resolve through the upstream defaults because
  `$SRC/modules` is copied as a whole.
- For every target kernel the installer runs the upstream Makefile
  `install-drivers` target, which builds and installs the M5IO-HUB, TCA8418
  keypad, JD9852A panel, BQ27220, BMI270/BMM350 IMU (plus
  `bmi270-init-data.fw`), M5PMIC and audio codec override modules plus audio
  userspace. Stale module objects are cleaned between kernels, then
  `depmod -a <kver>` runs and `modinfo -F vermagic` is checked for every
  installed `.ko`. It then runs `install-dtbs install-rules install-uapi`
  once with the boot kernel's headers, removes the Raspberry Pi-only
  `tca8418_m5stack.dtbo` and superseded names, installs the userspace tools,
  creates the `multi-user.target.wants/cpq-audio-gpio.service` symlink
  offline, and checks `bmi270-init-data.fw`.
- `ROOTFSPATH=/` is deliberate: the upstream Makefile treats it as an
  offline install and creates the audio service symlink instead of calling
  `systemctl`; `install-system.sh` skips `bootctl` as well. Unlike a plain
  Makefile invocation, the upstream `install.sh` handles `depmod`; the ESP is
  mounted at `<rootfs>/boot/efi` by stage 25, so the upstream installer can
  write the merged DTB/entry directly.
- Purges the packages added by the stage (detected with `dpkg-query`
  before/after), except `kmod` which stays as a runtime tool, then runs
  `apt-get clean`; build files under `/tmp/cardputerzeroq-build` are removed
  from the rootfs. With `CPQ_KEEP_BUILD_DEPS=yes` nothing is purged; the
  compiler and kernel headers are kept for on-device rebuilds.
- Merges and validates the boot kernel's DTB from the image's own DTB and
  overlays via `scripts/install-system.sh` after the rootfs install (see
  [EFI boot stage](#efi-boot-stage-26-efi-boot)); the merged DTB, driver
  entry and `video=` option are written directly to the mounted rootfs/ESP.

**Installed files.** For every `<kver>`:

| Path | Contents |
|---|---|
| `/lib/modules/<kver>/extra/m5io/` | `m5io-hub-{core,gpio,i2c,spi,backlight,uart,ir}.ko` (7 modules), `tca8418_keypad_m5stack.ko`, `panel-elida-jd9852a.ko`, `m5_bq27xxx_battery.ko`, `m5_bq27xxx_battery_i2c.ko`, `bmi270_core.ko`, `bmi270_i2c.ko`, `bmc150_magn.ko`, `bmc150_magn_bmi270.ko`, `bmm350.ko`, `bmm350_i2c.ko`, `m5pmic.ko` (upstream uses one `EXTRADIR`; `panel-elida-jd9852a.ko` moved here from `extra/`) |
| `/lib/modules/<kver>/updates/cardputerzeroq-audio/` | `snd-soc-pm4125.ko`, `snd-soc-wcd-mbhc.ko` (same names as the in-tree codecs; `updates/` wins in depmod order) |
| `/lib/firmware/` | `bmi270-init-data.fw` (BMI270 init data) |
| `/boot/firmware/overlays/` | `cardputerq-overlay.dtbo`, `jd9852a.dtbo` (the Raspberry Pi-only `tca8418_m5stack.dtbo` installed by `install-tca8418` is removed: the QRB2210 keypad node is in `cardputerq-overlay.dts`) |
| `/etc/udev/rules.d/` | `99-cardputerq-keyboard.rules`, `99-cardputerq-lcd.rules`, `99-cardputer-keyboard.rules` |
| `/usr/share/keymaps/` | `tca8418_keypad_m5stack_keymap.map` |
| `/usr/include/linux/` | `m5io-hub-uapi.h` |
| `/usr/share/alsa/ucm2/` | `conf.d/qcm2290/Arduino-Imola-1.0.conf`, `Qualcomm/qcm2290/Arduino-Imola-HiFi.conf` |
| `/etc/wireplumber/wireplumber.conf.d/` | `50-cpq-s16.conf` |
| `/usr/local/bin/` | `cpq-audio-gpio.sh`, `m5hub_main_probe.py`, `m5io_hubdev.py`, `m5io_hub_ota.py` |
| `/etc/systemd/system/` | `cpq-audio-gpio.service` plus the `multi-user.target.wants/` symlink |

The raw-spidev IAP script under upstream
`scripts/cardputerq/device/spidev_iap_flash.py` is not installed; spidev boot
mode and MCU firmware flashing remain manual steps.

Upstream's IMU recipe forces only `CONFIG_BMI270`, `CONFIG_BMI270_I2C`,
`CONFIG_BMC150_MAGN`, `CONFIG_BMC150_MAGN_BMI270`, `CONFIG_BMM350` and
`CONFIG_BMM350_I2C`. The extra variants (`bmi270_spi.ko`,
`bmc150_magn_i2c.ko`, `bmc150_magn_spi.ko`) are only produced if the image
kernel config enables `CONFIG_BMI270_SPI`, `CONFIG_BMC150_MAGN_I2C` and
`CONFIG_BMC150_MAGN_SPI`; the pinned 7.2.11 kernel config leaves them unset,
so the image carries the six modules above. The stage installs whatever
upstream builds into `extra/m5io/` and the `vermagic` check covers every
installed `.ko`.

When rerunning on a rootfs that still carries files from the old `cpQ` layout,
the stage also removes the superseded overlay and udev-rule filenames and the
old `/lib/modules/<kver>/extra/panel-elida-jd9852a.ko` copy, so the image does
not end up with both old and new names (the panel module now lives under
`extra/m5io/`).

`run.sh` appends `CPQ_REPO`, `CPQ_COMMIT`, `CPQ_KVERS` and `CPQ_PATCHES` to
`/etc/buildinfo`.

**Boot activation.** The QRB2210 boot flow does not dynamically load `.dtbo`
files, so stage 25's upstream install merges them into a complete DTB and
installs that DTB plus a systemd-boot entry that references it; stage 26
verifies the result. See
[EFI boot stage](#efi-boot-stage-26-efi-boot).

## EFI boot stage (26-efi-boot)

Stage `25-cardputerzeroq` mounts the ESP and runs the upstream
`modules/CardputerQ/install.sh`, whose `scripts/install-system.sh` turns the
merged DTB into the default boot scheme while keeping the stock scheme as the
fallback. Stage `26-efi-boot` verifies the resulting layout and records EFI
provenance.

**ESP layout (stock image).** The ESP is the 512 MB FAT32 image
`disk-sdcard.img1` (label `esp`, UUID `91F6-6DBE`); the rootfs is
`disk-sdcard.img2` and the home partition is `disk-sdcard.img3`. The rootfs's
`/boot/efi` is an empty mountpoint. The stock ESP contains:

```
/EFI/systemd/systemd-bootaa64.efi
/EFI/BOOT/BOOTAA64.EFI
/6e0f57921e594a3780eaab3ebe58180d/<kver>/linux
/6e0f57921e594a3780eaab3ebe58180d/<kver>/initrd.img-<kver>
/dtb/qcom/qrb2210-arduino-imola.dtb
/dtb/qcom/qrb2210-arduino-imola-video_sound-usbc.dtbo
/loader/loader.conf
/loader/entries/6e0f57921e594a3780eaab3ebe58180d-7.0.0-g122c2c22d838.conf
/loader/entries/6e0f57921e594a3780eaab3ebe58180d-7.2.11-arduino1+.conf
```

`6e0f57921e594a3780eaab3ebe58180d` is the image's fixed
`/etc/kernel/entry-token`, not a per-device machine-id. The stock entries
have no `devicetree` line (the kernel uses the hardware/firmware-provided
DTB) and reference `linux /6e0f.../<kver>/linux` and
`initrd /6e0f.../<kver>/initrd.img-<kver>`. The stock `loader.conf` selects
`default 6e0f...-*` and has a commented `#timeout 3`.

**Merged DTB chain and validation.** The upstream installer builds the merged
DTB inside the arm64 chroot for `BOOT_KVER` only (extra `CPQ_KVERS` kernels
are not merged):

```
qrb2210-arduino-imola.dtb                              (rootfs, image)
  + qrb2210-arduino-imola-video_sound-usbc.dtbo        (rootfs, image)
  + cardputerq-overlay.dtbo                            (built by stage 25)
  + jd9852a.dtbo                                       (built by stage 25)
  = qrb2210-arduino-imola-cardputerzeroq.dtb
```

The base DTB and video/sound overlay come from
`/usr/lib/linux-image-<kver>/qcom/` in the rootfs; `fdtoverlay` chains the
four files inside `modules/CardputerQ/scripts/install-system.sh`, which fails
unless the result passes:

- `spi@4a80000` (SE0 SPI) `status` = `okay`,
- `i2c@4a80000` (SE0 I2C) `status` = `disabled`,
- `i2c@4a84000/encoder@58` (ANX7625 bridge) `status` = `disabled`,
- `spi@4a80000/spidev@0` `compatible` = `m5stack,m5io-hub`,
- strings `m5stack,m5io-hub`, `elida,jd9852` and `m5stack,bq27220-m5`
  present. The battery node's `m5stack,bq27220-m5` compatible (added by
  `cardputerq-overlay.dts`) is matched by the M5Stack out-of-tree
  `m5_bq27xxx_battery_i2c.ko` (with `m5_bq27xxx_battery.ko` as its core) and
  replaces the built-in `ti,bq27220` binding.

The installer writes the merged DTB directly to the mounted ESP; no
`work/cardputerzeroq-efi/` handoff is needed.

**ESP changes (upstream install).** `install-system.sh` (online, or in
stage 25's chroot with the ESP mounted at `/boot/efi`):

- verifies that the ESP's stock `qrb2210-arduino-imola.dtb` and
  `qrb2210-arduino-imola-video_sound-usbc.dtbo` are byte-identical to the
  rootfs copies used for the merge (fails otherwise, so the merged DTB
  cannot be based on a different DTB than the ESP boots with);
- installs the merged DTB at
  `/dtb/qcom/qrb2210-arduino-imola-cardputerzeroq.dtb`;
- appends `CPQ_EFI_VIDEO` (default `video=DSI-1:320x170-16`; empty disables
  it) once to `/etc/kernel/cmdline` so later `kernel-install` entries also
  carry the option;
- derives `/loader/entries/cardputerzeroq.conf` from the stock boot-kernel
  entry: it removes any active `devicetree` line, sets the title to
  `Debian GNU/Linux 13 (trixie) - CardputerZeroQ`, keeps the stock
  `linux`/`initrd`/`options` lines, appends `CPQ_EFI_VIDEO` to the active
  `options` line when non-empty (once), and appends
  `devicetree /dtb/qcom/qrb2210-arduino-imola-cardputerzeroq.dtb`;
- rewrites `/loader/loader.conf` by dropping the active `default` and
  `timeout` lines (other lines and comments stay) and appending
  `default cardputerzeroq.conf` and `timeout 0`; online it also updates the
  systemd-boot EFI variables via `bootctl` when efivarfs is writable;
- installs `/usr/local/bin/cardputerzeroq-boot-mode` in the rootfs.

Stage `26-efi-boot` mounts the ESP read-only and rootfs read-write, verifies
the layout above (including the stock entry still being present and free of
an active devicetree, and the installed boot-mode helper), and appends
`CPQ_EFI_DTB`, `CPQ_EFI_ENTRY`,
`CPQ_EFI_VIDEO`, `CPQ_BOOT_TIMEOUT` and `CPQ_STOCK_ENTRY` to
`/etc/buildinfo`; it never writes to the ESP.

The entry name comes from `CPQ_EFI_ENTRY` (validated as a plain `.conf`
filename, and rejected if it would overwrite the stock entry); the stock
entry for the boot kernel is looked up through `/etc/kernel/entry-token` (or
by scanning for a `version <kver>` match in `/loader/entries/`, skipping any
entry with an active `devicetree` line). `CPQ_EFI_TIMEOUT` is validated as a
non-negative number or `menu-force`/`menu-hidden`/`menu-disabled`. Stock
entries, the stock DTB, the kernel/initrd files and `systemd-bootaa64.efi`
are never modified.

**Q 16bpp RGB565 fbdev.** `CPQ_EFI_VIDEO` (default
`video=DSI-1:320x170-16`) is validated as a single `video=...` token and
installed by the upstream installer into `/etc/kernel/cmdline` and the driver
entry's active `options`; it makes the `msm_dpu` DRM
fbdev expose 16bpp RGB565 `/dev/fb0` (320x170, stride 640, smem 110592). The
Q DPU scans RGB565 directly, so Cardputer Zero applications such as cpzcat
work without a virtual framebuffer, relay or GPU conversion, and
APPLaunch/LVGL 9.5/Keyboard-Guide adapt to 16bpp. `DSI-1` and `320x170` must
match the Q panel's connector/mode; set `CPQ_EFI_VIDEO=""` to keep the
upstream 32bpp XRGB8888 fbdev (Q-native apps that hardcode XRGB8888 must
query `FBIOGET_VSCREENINFO` instead). Verified on Q (7.2.11-arduino1+) on
2026-12-25.

**Timeout and scheme selection.** `CPQ_EFI_TIMEOUT=0` means systemd-boot
boots the default entry immediately; per systemd-boot behavior, holding a key
during boot still forces the menu. On a running device,
`cardputerzeroq-boot-mode` (root) edits the active `default` line in
`/boot/efi/loader/loader.conf` and also runs `bootctl set-default` /
`bootctl set-timeout` so an EFI variable (`LoaderEntryDefault` /
`LoaderConfigTimeout`) stored by a previous menu selection cannot override
the requested scheme; reboot to apply:

- `normal` or `driver` — select `cardputerzeroq.conf` (merged DTB);
- `stock` — select the stock entry for the running kernel (no `devicetree`
  line, firmware/U-Boot-provided DTB);
- `status` — print the current default/timeout, entries, kernel, model and
  live SE0 SPI/I2C/spidev state.

The script finds stock entries by kernel version, so it does not depend on
`/etc/machine-id`. It sets both the default entry and the timeout (baked
from `CPQ_EFI_TIMEOUT`). An image build cannot clear EFI variables already
present in a used device's NVRAM; run `cardputerzeroq-boot-mode driver` once
after flashing if an old `LoaderEntryDefault` (or `LoaderConfigTimeout`)
exists. Online, the installer updates the EFI variables when efivarfs is
writable.

**Kernel changes.** Only the boot kernel selected from `info.json` is merged,
and the driver entry is derived from that kernel's stock entry. Bumping
`UPSTREAM_VERSION` (or adding kernels only in `CPQ_KVERS`) may require
re-checking the DTB/overlay paths and rebuilding the merged DTB and entry;
the upstream installer (and stage 26 verification) fails fast if the stock
boot-kernel entry is missing.

## SE0 SPI devcfg stage (28-devcfg)

The QRB2210 QUP0 serial engine (`SE0`, `4a80000`) is shared between I2C and
SPI. The stock Arduino UNO Q `devcfg` programs it as **I2C** before Linux
boots; the CardputerQ M5IO-HUB is wired as **SPI**, so with the stock devcfg
the kernel reports:

```
geni_spi 4a80000.spi: Invalid proto 3
geni_spi 4a80000.spi: probe with driver geni_spi failed with error -22
```

The M5IO-HUB core and its GPIO/backlight/I2C/SPI/UART/IR children then never
probe, the TCA8418 keypad is absent and `cpq-audio-gpio.service` fails with
`MIC_EN line not found (m5io-hub-gpio not registered?)`. The device still
boots to a shell, `/dev/fb0`/DRM and APPLaunch come up, but the panel stays
dark (no backlight) and APPLaunch logs `No keyboard device found`.

The QUP firmware and devcfg are vendor-signed; Linux cannot reprogram SE0 at
runtime. Arduino's supported fix (issue `arduino/arduino-deb-images#16`) is
to replace the `devcfg_a`/`devcfg_b` programming payload with the supplied
`devcfg_SPI.mbn`. The pipeline keeps the upstream tar layout and boot flow
and changes only the flash-programming inputs:

- `stages/28-devcfg/files/devcfg_SPI.mbn` is pinned by
  `CPQ_DEVCFG_SPI_SHA256`
  (`1fc502a99c7478f74b53496f3efe6bd6a50f0951bde670c741e1df9bb5b85c5d`).
  `run.sh` installs it as `flash/devcfg_SPI.mbn`.
- `apply-devcfg.py` rewrites only the `filename` attribute of the
  `devcfg_a`/`devcfg_b` `<program>` entries in `flash/rawprogram*.xml`
  (current image: `rawprogram0.xml`; older images also have
  `rawprogram0.nouser.xml`) to `devcfg_SPI.mbn`. All other attributes,
  partition offsets, other entries and `flash/devcfg.mbn` are untouched.
- `40-repack` copies `flash/` into the artifact, so a full-image flash with
  `arduino-flasher-cli`/QDL programs `devcfg_a` and `devcfg_b` from the SPI
  payload. A partial flash that skips those partitions, or an image built
  before stage 28, leaves the stock I2C devcfg and the same failure remains.

`tests/devcfg-fixtures.sh` covers apply/idempotency/negative XML cases;
`tests/verify-devcfg.sh` verifies the extracted flash payload (SPI SHA256,
both mappings, stock `devcfg.mbn` preserved and not overwritten);
`size-report.sh` records the flash files and mappings; the full-build asserts
stage 28 ran and the mappings in `size-report.txt`. The stage is host-side
and root-free, so it is not recorded in `/etc/buildinfo`; `work/devcfg.env`
carries its state. Provenance and on-device checks are in
`stages/28-devcfg/README.md`.

## Launcher stage (27-launcher)

Stage `27-launcher` installs the CardputerZero APPLaunch launcher and makes it
the device UI. The upstream image boots XFCE through LightDM and has no
launcher; pi-gen solves this by downloading a launcher release `.deb` and
gluing a Raspberry Pi OOBE around it. This stage keeps the package-install
model but builds the package from the pinned launcher source and adapts the
startup path to UNO Q. In kiosk mode it also installs the CardputerQ
first-boot flow (pinned Keyboard-Guide release deb, `LaunchWizard.service`,
first-boot markers and the `arduino/arduino` factory credentials), so the
device boots into LaunchWizard (keyboard guide → account/password setup →
APPLaunch handoff) rather than directly into APPLaunch.

**Source and pinning.** `LAUNCHER_REF` pins a full launcher commit and
`LAUNCHER_VERSION` pins the Debian package version (`0.6.112+cpq.<commit>`;
the launcher binary is built with the part before `+`).
The Debian `+` suffix makes the image package newer than the matching
`launcher-vX.Y.Z` release, so the launcher's in-app updater will not downgrade
it; the version and ref must be bumped together. With the default configuration
`build-launcher.sh` fetches the pinned commit and its `SDK`, `AppStore` and
`Calculator` submodules into `work/launcher-src`, redirects
`SDK/github_source` to `cache/launcher-github-source` (so the CI `cache/` entry
keeps the 1.3 GiB SDK BSP and third-party sources between runs), and runs the
launcher repository's own `scripts/build_cardputerzero_release_local.sh` on
the x86_64 host. That script cross-compiles `APPLaunch`, `AppStore`,
`Calculator`, `LaunchWizard` and `ZClaw` with `aarch64-linux-gnu-gcc` and
packages `applaunch_<version>-<revision>_arm64.deb`; the stage does not
reimplement the launcher's packaging. The host needs the aarch64 toolchain,
`libfreetype-dev`, `libpng-dev`, `unzip`, `pkg-config`, `dpkg-deb`, and
`scons` with `parse`, `requests` and `tqdm` (`LAUNCHER_SCONS` selects the
scons executable). The SDK's tracked `github_source` files are merged into
the cache before the symlink is created, so an incomplete cache cannot delete
tracked SDK files. `build-launcher.sh` also pre-downloads the pinned
C-Thread-Pool commit (`2b56942...`) used by the launcher CI.

`LAUNCHER_DEB_FILE` or `LAUNCHER_DEB_URL`+`LAUNCHER_SHA256` bypass the source
build for local testing or for a future release that contains the CardputerQ
support. The URL path refuses an unverified download. Regardless of source,
the stage checks `Package: applaunch`, `Architecture: arm64` and
`Version == LAUNCHER_VERSION` before touching the image; `LAUNCHER_VERSION`
is required for every acquisition path.

Keyboard-Guide is not built from source: `KEYBOARD_GUIDE_VERSION`,
`KEYBOARD_GUIDE_URL` and `KEYBOARD_GUIDE_SHA256` pin the
`CardputerZero/Keyboard-Guide` release deb
(`m5cardputerzero-keyboard-guide_<version>_m5stack1_arm64.deb`). The host
downloads it into `work/keyboard-guide-deb/` (or uses
`KEYBOARD_GUIDE_DEB_FILE`), verifies the SHA256 on every path and checks
`Package: m5cardputerzero-keyboard-guide`, `Architecture: arm64` and
`Version == KEYBOARD_GUIDE_VERSION`. Kiosk mode requires
`KEYBOARD_GUIDE_ENABLE=yes`; `LAUNCHER_KIOSK=no` skips it. The release deb
installs `/usr/share/APPLaunch/bin/M5CardputerZero-Keyboard-Guide`,
`/usr/share/APPLaunch/applications/keyboard-guide.desktop` and
`/usr/share/Keyboard-Guide/audio` (the paths LaunchWizard's keyboard-guide
marker expects) and depends on `libc6`, `libstdc++6`, `libgcc-s1` and
`libpulse0`. Because v1.0.1 hardcodes CardputerZero's keyboard node,
`KEYBOARD_GUIDE_DEVICE` pins the Q TCA8418 by-path; LaunchWizard passes it as
`KEYBOARD_GUIDE_KEYBOARD_DEVICE` for the first-boot guide and Stage 27 injects
the same env into the desktop `Exec` (`/usr/bin/env ...`) so manual re-launch
from APPLaunch works on Q. The Q guide uses its evdev modifier fallback; Q has
no Zero `modifier_state` sysfs/legacy I2C layout.

**Installation.** The stage mounts the rootfs with `lib/chroot.sh` and also
mounts the home image (`HOME_PARTITION`, `disk-sdcard.img3`) at the launcher
user's real home (`/home/arduino`). The rootfs `/tmp` must already be a real
root:root 1777 directory; `staging.sh prepare` validates it without changing
its mode (creating it as 1777 only when missing) and creates a private
root-only `/tmp/unoq-launcher.XXXXXXXX` directory. `staging.sh cleanup` only
removes a direct child of `ROOT/tmp` with the `unoq-launcher.*` name and
rejects `/`, `.` or `..` components so a crafted `--dir` cannot traverse
outside `/tmp`. The package, installer,
injectable helpers, `lib/rootpath.sh`/`lib/buildinfo.sh` and managed
rule/drop-in/unit templates (`files/LaunchWizard.service`) are copied there,
plus `keyboard-guide.deb` in kiosk mode, so no helper files remain in the
image. Before package work the installer normalizes the upstream 1001:1001
ownership of `/`, `/etc` and `/usr` to `root:root` with `chown` (modes
preserved; `/home` and user data untouched); systemd-tmpfiles and
`urm.service` otherwise fail with `Detected unsafe path transition / (owned
by 1001) -> /run (owned by root)`. The package postinst enables
`APPLaunch.service` for UID 1000 offline through
`/home/arduino/.config/systemd/user/default.target.wants`; mounting the home
partition there makes that link write to `disk-sdcard.img3` instead of the
shadowed rootfs `/home/arduino` directory. The stage verifies that the image
maps UID 1000 to `LAUNCHER_USER`, that the rootfs `/etc/fstab` entry for the
home mountpoint names the same UUID as the home image, and that the home image
is not the rootfs image; it installs `xdg-user-dirs` if missing (the package
also lists it in `20-customize/packages.list`), keeps
`/var/cache/APPLaunch/updates/installed.deb` (root:root 0600 in a root:root
0700 `updates/` directory) for the updater's rollback path,
and repairs the per-user link through `user-service-link.sh` if the chroot
lacked `runuser` or the link is wrong. That helper only touches the managed
link: the home mount root and existing parent directories must be owned by
the launcher UID/GID and traversable, existing `.config` mode (for example
0700) and user files are preserved, only missing directories are created
(`install -d -o 1000 -g 1000`), existing directories are never chmod/chown'ed,
parent symlinks that escape the user's home are refused, and a regular file,
unknown symlink target or foreign link fails without being overwritten; the
link itself is repaired with `chown -h`.

Before `dpkg -i`, `platform-marker.sh` writes `/etc/applaunch/platform`
(exactly `cardputerq` or `cardputerq\n`, root:root 0644; `/etc/applaunch`
root:root 0755, no symlink or unprivileged-writable parent; NUL padding,
CRLF and extra lines are rejected like the launcher validators) and the
installer places
`/etc/tmpfiles.d/applaunch-power.conf` so the postinst's immediate tmpfiles
application uses UNO Q's `gpiod` rule rather than falling back to the
`gpio`-group `/usr/lib` copy. The marker is image-owned and never overwritten
by package upgrades; the installer also runs `platform-marker.sh verify`
after normalization so the root-owned parent path is checked before `dpkg`.

The package postinst runs CardputerZero's `cardputer-adb migrate`, which can
touch `/adb_keys` and enable `cardputer-adb-hotplug.service` when `adbd` is
enabled. UNO Q uses Arduino's ADB stack, so `install-in-chroot.sh` installs an
EXIT trap that restores `/adb_keys` from a `cp -a` backup and removes only the
`cardputer-adb-hotplug` unit/links (including on a failed `dpkg -i`), and
leaves `adbd.service` untouched. The before/after state strings record
`absent`, `present:file:uid:gid:mode:sha256`, `present:symlink:uid:gid:target`
or `present:other:...` (public-key content is represented only by a hash);
the stage fails if `adbd.service` or any `/adb_keys` field changed and writes
`LAUNCHER_ADBD_*`/`LAUNCHER_ADB_KEYS_*` to `/etc/buildinfo`. A leftover guard
directory from an interrupted run is validated and recovered before a new
backup is made, so a retry never backs up already-mutated state; an incomplete
unused guard is discarded. (The launcher's own Settings → ADB toggle still
calls the CardputerZero helper; that is documented as a hardware caveat, not
changed by the image build.)

**Keyboard-Guide, LaunchWizard first boot and factory account (kiosk).** After
the launcher package and its first-release hold, the installer validates the
staged `keyboard-guide.deb` again (SHA256, package name, arm64, version),
preflights its file list against `applaunch` ownership so it cannot overwrite
launcher files (it only adds its binary, `keyboard-guide.desktop` and
`/usr/share/Keyboard-Guide/audio`), and runs `dpkg -i`. Failures print
`dpkg --audit`, package state and the four dependency states and abort; no
network fallback is attempted. The installer then verifies the keyboard-guide
package state, executable binary, audio directory and desktop file, patches
the desktop `Exec` to carry `KEYBOARD_GUIDE_KEYBOARD_DEVICE=<KEYBOARD_GUIDE_DEVICE>`
so the APPLaunch entry reads Q's TCA8418 event node, verifies that the
launcher files and `applaunch` hold are unchanged, removes the staged deb and
logs `Keyboard-Guide <version> installed`.

For the first-boot account, kiosk mode requires `LAUNCHER_USER=arduino` and
`LAUNCHER_DEFAULT_PASSWORD=arduino` (LaunchWizard's Q factory detection treats
only `arduino/arduino` as unconfigured; the wizard configures the password and
keeps the account name fixed). The installer sets the password with
`chpasswd -c SHA512` (`arduino:arduino`) and normalizes aging with
`chage -d 1 -M 99999 -I -1 -E -1 arduino`. Day 1 (1970-01-02) is used rather
than the build date because a device's first-boot clock can precede the build
date; `sp_lstchg=0` from the upstream rootfs would make `user@1000` PAM fail
with `expired password for user arduino (root enforced)`. It verifies
`passwd -S` reports `P`, `chage -l` does not say the password must be changed,
the shadow hash is a real crypt hash, last change is > 0, and inactivity/
expiry are unset, then logs
`LaunchWizard first-boot flow: arduino factory credentials installed
(arduino/arduino)`.

The Q-specific unit (from `files/LaunchWizard.service`) is installed as
`/usr/lib/systemd/system/LaunchWizard.service` (root:root 0644) with:

```ini
[Unit]
Description=LaunchWizard First Boot Setup
After=local-fs.target systemd-user-sessions.service cpq-audio-gpio.service user@1000.service
Wants=cpq-audio-gpio.service

[Service]
Type=simple
ExecStart=/usr/share/APPLaunch/bin/LaunchWizard
WorkingDirectory=/usr/share/APPLaunch
Restart=on-failure
RestartSec=1
StartLimitInterval=0

[Install]
WantedBy=multi-user.target
```

There is no Plymouth or LightDM dependency on UNO Q. The installer refuses
any existing `/etc/systemd/system/LaunchWizard.service` override/mask or
duplicate unit, creates the absolute enable link
`/etc/systemd/system/multi-user.target.wants/LaunchWizard.service ->
/usr/lib/systemd/system/LaunchWizard.service`, and leaves the unit unmasked.
It creates `/var/lib/LaunchWizard` (root:root 0700) with empty root:root 0600
`run-oobe` and `run-keyboard-guide` markers, removes any stale
`rootfs-expansion-attempted`/`account-migration.state`, and fails if any
Raspberry Pi OOBE artifact is present. It logs `LaunchWizard first-boot flow
installed`. The existing kiosk state (linger, LightDM disable/mask,
`default.target`, `user@1000` ordering and the home-partition APPLaunch enable
link) is kept: LaunchWizard starts after `user@1000`, stops APPLaunch before
drawing, and hands off by re-enabling/starting APPLaunch.

**CardputerZero applications (both kiosk and desktop).** The upstream
20261109 image ships none of the CardputerZero apps that
`pi-gen/stage2/05-cardputerzero/03-run.sh` installs; Keyboard-Guide is already
handled above, so stage 27 installs the other 13 from
`stages/27-launcher/apps.tsv`. `LAUNCHER_APPS_MANIFEST` selects the manifest
(absolute or repo-relative); each tab-separated row defines `package`, GitHub
repository, release asset prefix, the installed executable path and
desktop-entry path. On every build the host queries the repository's releases
API (`/releases/latest`). The release GitHub designates as Latest must be
published and stable. There is no fallback to older tags. The resolver
`resolve-release.py` requires exactly one asset named
`<prefix><version>_m5stack1_arm64.deb`. It downloads that deb into
`work/cardputerzero-apps` (`LAUNCHER_APPS_CACHE_DIR` overrides; cached files
are reused only on an exact GitHub SHA256 digest match), verifies the GitHub
digest when the API provides one (otherwise it records the downloaded file's
SHA256), and reads the package `Version` from the deb's control data. The
host validates the archive, `Package`, `Version` and `Architecture: arm64`
before staging; the resolved versions are what `LAUNCHER_APPS` records in
`/etc/buildinfo`. The chroot re-validates the staged
manifest and debs, refuses any payload member owned by `applaunch` or
Keyboard-Guide, snapshots the installed package versions, and installs:

1. an empty local compat provider `cardputerq-raspi-utils-compat`
   (`0~unoq1`, `Architecture: all`, `Provides: raspi-utils-dt,
   raspi-utils-core`) because the two Cap-CC1101 packages declare Raspberry
   Pi-only `raspi-utils-*` dependencies while their arm64 binaries only use
   `libgpiod`;
2. `apt-get update` and `libcamera-ipa/trixie-backports` with
   `--no-install-recommends --no-upgrade`, pulling the matching
   `libcamera0.8` that Camera and FactoryTest link (the image otherwise has
   only `libcamera0.4`-era packages and no IPA; the suite-qualified package
   avoids unrelated upgrades);
3. all local app debs in one `apt-get install --no-install-recommends`
   transaction (with `APT::Sandbox::User=root` because the staging directory
   is root-only), letting apt add `libfmt10`, `libcjson1`, `ffmpeg`,
   `pulseaudio-utils`, `libiperf0`, `liblirc0t64`, `libserialport0`,
   `libsctp1`, `sysbench`, `stress-ng` and `fio`. On 20261109 this is about
   97 new packages and 168 MiB installed, with no preinstalled package
   upgraded.

Afterwards the installer compares the pre/post snapshots and fails if any
preinstalled package was removed or changed version (the manifest app
packages and compat provider are exempt), or if any app is not
`install ok installed` at the resolved version, its binary is not executable,
its desktop entry is missing or its `Exec=` does not reference the binary,
`applaunch` is no longer `hold ok installed`, `dpkg --audit` is non-empty or
`apt-get check` fails. It logs `CardputerZero apps installed: <N> packages`;
the host records the app summary, manifest SHA256 and compat pin in
`/etc/buildinfo`. The build does not run an app updater on the device; each
new build resolves the latest releases again and `LAUNCHER_APPS` captures the
versions that were actually installed. A manifest change (repository, asset
prefix, binary or desktop path) changes `LAUNCHER_APPS_MANIFEST_SHA256`, while
an upstream-only app release changes `LAUNCHER_APPS` without changing the
static manifest hash.

**Q permissions and update lock.** After package installation the stage:

- holds `applaunch` for the first release with `apt-mark hold applaunch`
  (`Status: hold ok installed`) and masks only
  `/etc/systemd/system/applaunch-updater.service -> /dev/null` when the
  package ships that unit (the first-release updater that can replace
  `applaunch`); the AppStore/apps updater, `apt update` and normal system
  security updates are not masked;
- creates system groups `cpq-network` and `cpq-rfkill` (refusing unexpected
  members) and adds only `arduino` to them; ensures `arduino` is in the
  upstream `audio`, `video`, `input` and `gpiod` groups, and in the
  app-required `gpio` and `factory-test` groups. `gpio` is required by the
  `%gpio` sudoers rules shipped by Cap-CC1101-NFC, Cap-CC1101-SubG-Chat and
  Cap-LoRa-1262-GPS (root for those three binaries only); `factory-test` is
  created by FactoryTest's postinst and used by its Wi-Fi/power polkit rules
  (its membership is left to image provisioning). Both groups contain only
  `arduino`; no broad sudo or polkit grant is added;
- installs `/etc/polkit-1/rules.d/49-cpq-network.rules` (four NetworkManager
  actions for `cpq-network`) and
  `/etc/udev/rules.d/99-cardputerq-rfkill.rules` (`/dev/rfkill` group
  `cpq-rfkill`, mode 0660), plus the existing backlight rule and
  `applaunch-power.conf` tmpfiles override (root:root 0644);
- installs `/etc/systemd/system/cpq-audio-gpio.service.d/40-cpq-timeout.conf`
  with `TimeoutStartSec=30s` and requires the stage 25 unit, executable
  `cpq-audio-gpio.sh` and `multi-user.target.wants` link (a missing GPIO unit
  fails a kiosk build instead of silently degrading).

**Startup and LightDM state machine.** `APPLaunch.service` is the package's
systemd **user** unit (`After/Wants=pipewire-pulse.service`, UID 1000). In
kiosk mode (`LAUNCHER_KIOSK=yes`, default) the stage:

- creates `/var/lib/systemd/linger/arduino` (root:root 0644) so the UID 1000
  user manager starts at boot without a login;
- installs and enables `cardputerq-console-gui.service` (root:root 0644): a
  oneshot `chvt 9` + `KDSETMODE(KD_GRAPHICS)` on `/dev/tty9`, ordered before
  `user@1000` and LaunchWizard, reproducing the old CardputerQ APPLaunch system
  unit's display/VT handoff; the user APPLaunch unit gets
  `LV_LINUX_FBDEV_DEVICE=/dev/fb0` and `LV_LINUX_KEYBOARD_DEVICE` through
  `/usr/lib/systemd/user/APPLaunch.service.d/10-cardputerq-device.conf`, and
  LaunchWizard repeats the chvt/KDSETMODE pair in `ExecStartPre` plus the same
  environment; `/usr/bin/chvt` comes from the `kbd` package restored in
  stage 20 (the 20261109 upstream image no longer ships it);
- removes any global `/etc/systemd/user` or stale system-level
  `/etc/systemd/system` APPLaunch enable link (only UID 1000 should run it),
  then repairs the managed home-partition link;
- runs `lightdm-state.sh apply` (see below) to disable/mask LightDM and
  explicitly remove its enable links, sets `default.target` to
  `multi-user.target` (replacing a `graphical.target` link, resolving valid
  relative/bare targets such as `../../../usr/lib/systemd/system/multi-user.target`
  or `multi-user.target`, and refusing to overwrite an unknown
  `default.target` file/symlink);
- adds `user@1000.service.d/10-cardputerzeroq.conf` with `After=local-fs.target`,
  `After=cpq-audio-gpio.service` and `Wants=cpq-audio-gpio.service`;
- installs `/etc/udev/rules.d/10-cardputerzeroq-backlight.rules` (grant the
  `video` group write access to the M5IO backlight brightness) and
  `/etc/tmpfiles.d/applaunch-power.conf` (override the package's `gpio`
  group lines with UNO Q's `gpiod` group for the status LED and cpufreq
  paths; also applied before `dpkg -i`).

The LightDM state machine (`lightdm-state.sh`, injectable `--root` and
`--systemctl`) runs for both kiosk modes and records `LIGHTDM_STATE` and
`LIGHTDM_PREMASKED`:

- `kiosk=yes`, LightDM package + vendor unit present, no mask: run
  `systemctl --root=ROOT disable lightdm.service` (nonzero exit fails), then
  explicitly remove managed enable links — the declared
  `display-manager.service` alias and `*.wants/` / `*.requires/` links for
  `lightdm.service`/`display-manager.service` — because systemd 255 returns 0
  for `disable` on a masked unit while leaving them in place. With
  `LAUNCHER_MASK_LIGHTDM=yes` (default) create the top-level
  `/etc/systemd/system/lightdm.service -> /dev/null` mask via
  `systemctl --root=ROOT mask lightdm.service`; state `masked`, premasked
  `no`. With `mask=no` create no mask; state `disabled`, premasked `no`.
- valid pre-existing top-level mask: preserve it, never unmask or run
  `disable`, clear residual managed links (state `masked`, premasked `yes`);
  this also applies when `mask=no` (never create or delete an upstream mask).
- package and unit absent: no enable links/mask may remain; state `absent`,
  premasked `no`.
- `kiosk=no`: no writes; state `unchanged`, premasked reflects the existing
  mask; `default.target`, linger and user-manager ordering are untouched;
  verification exits nonzero on a state/premasked mismatch.
- Debian trixie's package-managed SysV layout: `/etc/init.d/lightdm` (regular
  executable with LSB `Provides: lightdm`, `DAEMON=/usr/sbin/lightdm`,
  `DEFAULT_DISPLAY_MANAGER_FILE=/etc/X11/default-display-manager` and
  `start-stop-daemon`) plus `rc0..6.d/[SK]##lightdm` package links to
  `/etc/init.d/lightdm` (Debian defaults: K01 in rc0/1/6, S30 in rc2-5) are
  validated and
  tracked as managed, not treated as conflicts. Because the native
  `/usr/lib/systemd/system/lightdm.service` exists, `systemd-sysv-generator`
  logs "Native unit ... already exists, skipping" and never overrides the
  disabled/masked native unit; the package-owned SysV files are left in
  place. Unknown/custom init scripts, wrong rc names/runlevels/targets,
  non-symlink rc entries and SysV files without the installed native unit
  fail.
- LightDM autologin settings in `/etc/lightdm/lightdm.conf`,
  `/etc/lightdm/lightdm.conf.d/*.conf` and vendor
  `/usr/share/lightdm/lightdm.conf.d/*.conf` are detected and reported as
  neutralized while LightDM is disabled/masked/absent (files are left
  untouched so the upstream desktop image is not damaged); independent
  TTY/serial/console autologin (getty unit/drop-in files in `/etc`, vendor
  systemd dirs and `/run/systemd/system`, `autologin.conf`, `inittab`) stays
  a hard conflict.
- fatal conflicts (before any modification): malformed/missing vendor unit,
  package/unit mismatch, non-`/dev/null` top-level `lightdm.service`
  (regular file/symlink), runtime/temporary `/run/systemd/system` mask,
  display-manager alias to a non-LightDM target, other enabled display
  managers, unrecognized/nested LightDM aliases, unknown/custom SysV
  `/etc/init.d`/`rc*.d` paths, active TTY/serial autologin configuration, and
  strong `Wants`/`Requires` dependencies on `lightdm.service` in disable-only
  mode (a persistent mask neutralizes them with a warning). The old
  `find -name lightdm.service -delete` approach that removed the legitimate
  top-level mask is gone.

With `LAUNCHER_KIOSK=no` the package, platform marker, groups/rules, audio
timeout, update lock and per-user link are installed but LightDM,
`default.target`, linger and the user-manager ordering are left alone, so
APPLaunch starts only after the launcher user logs in. Kiosk=no also skips the
LaunchWizard first-boot flow, Keyboard-Guide and the factory password/aging
setup (no `LaunchWizard.service`, `run-oobe`/`run-keyboard-guide`, `piwiz`,
`99-cardputerzero-firstboot.conf`/`50-launchwizard-autologin.conf` or
`userconfig`), and records `LAUNCHER_FIRSTBOOT=none` /
`LAUNCHER_KEYBOARD_GUIDE_VERSION=none`. Switching an existing work image
between kiosk and non-kiosk modes should start from a clean baseline; the
non-kiosk switch is not a rollback mechanism.

**Q first-boot sequence and handoff.** With kiosk=yes, `multi-user.target`
starts `cardputerq-console-gui.service` (VT9 + KD_GRAPHICS; before
`user@1000`/LaunchWizard), `cpq-audio-gpio.service`, `user@1000.service`
(linger; its drop-in waits for local filesystems, the GPIO service and the
graphical console) and `LaunchWizard.service` (`After` all of them; `Wants`
the GPIO and console services; its own `ExecStartPre` repeats `chvt 9` +
`KDSETMODE` and sets the fb0/TCA8418 env). Without the graphics VT switch the
kernel VT keyboard handler consumes keys and fbcon cursor/terminal shows over
the GUI. LaunchWizard's Q branch runs
the one-shot Keyboard-Guide (consuming `run-keyboard-guide` on success) and
then draws the account/password setup; it best-effort stops the UID 1000
`APPLaunch.service` before drawing and, after the factory `arduino/arduino`
state is configured, hands off by re-enabling/starting APPLaunch and disabling
its own unit; `Restart=on-failure`/`StartLimitInterval=0` keeps handled exits
from restarting the wizard. The Q branch skips Zero-only account migration,
desktop/LightDM finalization, `raspi-config` rootfs expansion and `piwiz`.
`run-oobe`/`run-keyboard-guide` exist in the factory image;
`rootfs-expansion-attempted` and `account-migration.state` must not.

The launcher's hardware discovery uses the compiled `cpos` defaults: the SPI
keyboard node, `/dev/fb_lcd` (the `99-cardputerq-lcd.rules` symlink for
`msm_dpu` framebuffer, falling back to `/dev/fb0`), the
`4a80000.spi:spidev@0:backlight` sysfs device and the `m5io-hub-gpio`
expander. Those exist only when the merged DTB from stages 25/26 is booted
**and** SE0 is programmed as SPI through the `devcfg_a`/`devcfg_b` payload
from stage 28; with the stock I2C devcfg `geni_spi` fails with `Invalid
proto 3` and neither the M5IO hub nor backlight/keyboard probe. The stock
boot entry does not provide CardputerQ display/input either.

**Provenance and reruns.** The host script and the chroot installer use
`lib/buildinfo.sh` (`buildinfo_compose`) to replace only the keys they own:
the installer owns `LAUNCHER_PLATFORM`, `LAUNCHER_LIGHTDM_STATE`,
`LAUNCHER_LIGHTDM_PREMASKED`, `LAUNCHER_ADBD_*` and
`LAUNCHER_ADB_KEYS_*`; the host script owns `LAUNCHER_PACKAGE`,
`LAUNCHER_VERSION`, `LAUNCHER_SHA256`, `LAUNCHER_SOURCE`, `LAUNCHER_REPO`,
`LAUNCHER_COMMIT`, `LAUNCHER_USER`, `LAUNCHER_KIOSK` and
`LAUNCHER_MASK_LIGHTDM`, `LAUNCHER_FIRSTBOOT` (`launchwizard` for kiosk,
`none` otherwise) and `LAUNCHER_KEYBOARD_GUIDE_VERSION`
(`KEYBOARD_GUIDE_VERSION` for kiosk, `none` otherwise), plus
`LAUNCHER_APPS` (`pkg=version,...`), `LAUNCHER_APPS_MANIFEST_SHA256` and
`LAUNCHER_APPS_COMPAT`. The old
`awk '!/^LAUNCHER_ADB_/'` bug that left
`LAUNCHER_ADBD_*` duplicates on rerun is fixed, and `verify-launcher.sh` /
`verify-driver.sh` reject duplicate keys. After the chroot run the host
script removes the staging directory and fails if the installer left its
private work directory, ADB guard, or a missing/invalid platform marker; in
kiosk mode it also verifies the LaunchWizard unit/enable link/markers and the
Keyboard-Guide binary, and in both modes it verifies every manifest app
binary is executable and its desktop entry is a regular file before
unmounting. The
home mount is unmounted before `chroot_teardown`; cleanup checks that no
home/rootfs/bind mount survived and fails the stage if one leaked, and failed
mounts/packages trigger the EXIT cleanup. The home partition is never
reformatted and its UUID is not changed. Stage 30 cleans only the rootfs; the
home partition keeps its content and link.

## Why not modify the ext4 with libguestfs?

`virt-customize --install` needs to execute guest binaries (apt) inside the
appliance. On an x86_64 host with an arm64 image it refuses with
`host cpu and guest arch are not compatible`. The chroot + `qemu-user` binfmt
path is the standard way to install arm64 packages. libguestfs remains useful
for read-only inspection and file-level injection:

```bash
virt-filesystems -a work/upstream/*/disk-sdcard.img2 --all --long -h
virt-customize -a work/upstream/*/disk-sdcard.img2 --copy-in ./file:/opt/
```

## Cleanup details

- `/etc/machine-id` is truncated (systemd regenerates it at boot).
- SSH host keys are removed; `unoq-ssh-hostkeys.service` runs
  `ssh-keygen -A` before `ssh.service` on every boot (a no-op once keys exist).
- `/var/log/*`, apt lists/caches, shell history, `/tmp` and
  `/var/lib/systemd/random-seed` are removed.
- `25-cardputerzeroq` removes its `/tmp/cardputerzeroq-build` tree and purges
  its build-only apt packages unless `CPQ_KEEP_BUILD_DEPS=yes`; it also runs
  `apt-get clean`. The installed modules, `/lib/firmware/bmi270-init-data.fw`,
  DT overlays, udev rules and audio userspace remain in the rootfs.
- `25-cardputerzeroq`'s upstream installer modifies the ESP
  (`disk-sdcard.img1`) and installs `/usr/local/bin/cardputerzeroq-boot-mode`;
  `26-efi-boot` mounts the ESP read-only, verifies the layout and writes
  `/etc/buildinfo` in the rootfs. `30-clean` still cleans only the rootfs and
  checks its UUID; the ESP boot files are left in place.
- `27-launcher` runs after `26-efi-boot` and modifies the rootfs, the home
  partition (`disk-sdcard.img3`, for the per-user enable link) and
  `/etc/buildinfo`. It creates the platform marker, Q groups/rules/audio
  drop-in, update lock and LightDM mask in the rootfs, keeps `/tmp` at 1777
  and removes its private staging directory; the installer removes its
  private work directory and ADB guard. Debian's package-managed SysV files
  and LightDM autologin configs are left in place (native unit + mask still
  governs boot) and recorded by the state machine/verifier. It runs before
  `30-clean`; stage 30
  removes `/tmp` contents without changing the directory mode, does not clean
  the home partition and does not change its UUID. The host-side launcher
  source/build state lives in `work/launcher-src`, its SDK/third-party
  download cache lives in `cache/launcher-github-source`, and the latest
  resolved app debs are cached in `work/cardputerzero-apps` (all ignored by git; `--clean`
  keeps `cache/`). The installed apps and apt-installed runtime dependencies
  stay in the rootfs; the compat provider remains in dpkg status and the app
  groups remain in `/etc/group`.
- `28-devcfg` runs after `27-launcher` and before `30-clean`; it changes only
  the extracted upstream `flash/` directory (adds `devcfg_SPI.mbn` and
  rewrites the two devcfg `filename` attributes in `rawprogram*.xml`) plus
  `work/devcfg.env`. It does not touch the rootfs, ESP, home partition,
  `flash/devcfg.mbn`, `boot.img`, `qupfw` or the QDL XML beyond those two
  attributes. `40-repack` includes `flash/` unchanged from `EXTRACT_DIR`.
- `e2fsck -f -y` runs before repacking; `zerofree` is optional.
- The rootfs keeps at least 10% free space; otherwise the stage warns. Growing
  it requires matching changes to the QDL partition definitions.

## Testing

`tests/verify-image.sh` checks:

- artifact checksum against the sidecar,
- `disk-sdcard.img1` (ESP), `disk-sdcard.img2` (rootfs) and
  `disk-sdcard.img3` (home) are still present in the tar,
- when `CPQ_ENABLE=yes`, `flash/devcfg.mbn`, `flash/devcfg_SPI.mbn` and
  `flash/rawprogram0.xml` are present in the archive,
- `info.json` references the artifact and has a sha256,
- `e2fsck -fn` on the extracted rootfs (when `work/upstream` exists).

`tests/verify-driver.sh` mounts the built rootfs read-only (needs root;
accepts an optional image path, default `work/upstream/*/disk-sdcard.img2`)
and checks the CardputerZeroQ installation:

- target kernels: the boot kernel from `work/upstream.env` (or
  `cache/info.json` matching `BOARD` + `UPSTREAM_VERSION`), any installed
  kernel with driver directories, and `CPQ_KVERS` from config or
  `/etc/buildinfo`; each must have the modules under `extra/m5io/`
  (including `panel-elida-jd9852a.ko`, `m5_bq27xxx_battery*.ko` and the IMU
  drivers), the audio overrides, matching `vermagic` and `modules.dep`
  entries; the boot kernel must be covered,
- `/lib/firmware/bmi270-init-data.fw`, DTBOs (`cardputerq-overlay.dtbo`,
  `jd9852a.dtbo`) and the absence of the Raspberry Pi-only
  `tca8418_m5stack.dtbo`, the retired overlay/rule names and the old
  `extra/panel-elida-jd9852a.ko` path, udev rules
  (`99-cardputerq-keyboard.rules`, `99-cardputerq-lcd.rules`,
  `99-cardputer-keyboard.rules`), keymap, UAPI header, audio
  UCM/WirePlumber files, the GPIO service and its `multi-user.target.wants`
  symlink, executable `cpq-audio-gpio.sh`, `m5hub_main_probe.py`,
  `m5io_hubdev.py`, `m5io_hub_ota.py` and `cardputerzeroq-boot-mode`,
- `PRODUCT`, `UPSTREAM_VERSION`, `CPQ_REPO`, `CPQ_COMMIT`, `CPQ_KVERS`,
  `CPQ_PATCHES`, `CPQ_EFI_DTB`, `CPQ_EFI_ENTRY`, `CPQ_EFI_VIDEO`,
  `CPQ_BOOT_TIMEOUT` and `CPQ_STOCK_ENTRY` in `/etc/buildinfo`, with no
  duplicate keys,
- unless `CPQ_KEEP_BUILD_DEPS=yes`, that no `gcc`/`linux-headers-*` packages
  remain in dpkg status; leftover apt caches/lists are informational warnings.

`verify-driver.sh`, `verify-launcher.sh`, `verify-efi.sh` and
`verify-devcfg.sh` fail by default
when their stage is disabled (`CPQ_ENABLE`/`LAUNCHER_ENABLE` not `yes`), so a
skipped product stage cannot look verified; `--allow-disabled` or
`VERIFY_ALLOW_DISABLED=1` is required for an intentional skip.
`tests/size-report.sh` adds a `## CardputerZeroQ` section listing
the driver modules under `extra/` and `updates/`, `/lib/firmware` firmware,
DT overlays, udev rules, key userspace files and `/etc/buildinfo` lines, plus
an `## APPLaunch launcher` section (launcher buildinfo/files, platform
marker, Q groups, update lock, LightDM/default-target links, top-level `/`,
`/etc`, `/usr` ownership, LaunchWizard unit ordering/enable link/markers,
Keyboard-Guide version/files, CardputerZero app manifest SHA, resolved
`LAUNCHER_APPS` versions, per-app version/status/binary/desktop presence, the
compat provider, `arduino` shadow
aging plus `passwd -R -S`/
`chage -R -l`, buildinfo `LAUNCHER_FIRSTBOOT`/`LAUNCHER_KEYBOARD_GUIDE_VERSION`,
Raspberry Pi OOBE artifact absence, `/tmp` mode and the home partition link),
and an
`## EFI boot` section with `loader.conf`, entries,
`qrb2210-arduino-imola*` DTBs, merged-DTB `fdtget` properties, the boot-mode
script and the `CPQ_EFI_*` buildinfo lines. It also records the flash
`devcfg.mbn`/`devcfg_SPI.mbn` SHA256 values and the `devcfg_a`/`devcfg_b`
rawprogram mappings.

`tests/verify-launcher.sh` mounts the rootfs and home images read-only (needs
root) and checks:

- the `applaunch` package is installed at `LAUNCHER_VERSION` with
  `Architecture: arm64`, held (`Status: hold ok installed`), and
  `xdg-user-dirs` is present;
- `/usr/share/APPLaunch/bin/M5CardputerZero-APPLaunch` and `LaunchWizard` are
  executable, the `APPLaunch.service` user unit exists with the expected
  `ExecStart`, and no global `/etc/systemd/user` symlink for APPLaunch.service
  exists (a stale system-level APPLaunch service/link under `/etc/systemd/system`
  is also removed by the stage and rejected by verification);
- `/etc/applaunch/platform` is a root:root 0644 regular file in a root:root
  0755 `/etc/applaunch`, with exactly `cardputerq` or `cardputerq\n` (NUL/CRLF
  and extra lines rejected);
- `/`, `/etc` and `/usr` are real root:root directories that are not
  group/other writable (top-level ownership normalization; fixes
  systemd-tmpfiles/`urm.service`);
- Q permissions: `cpq-network`/`cpq-rfkill` exist and contain only the
  launcher user; `gpio`/`factory-test` exist and contain only the launcher
  user; `arduino` is in `audio`/`video`/`input`/`gpiod`/`gpio`/`factory-test`;
  the polkit
  rule has the four NetworkManager actions for `cpq-network`, the rfkill rule
  sets `/dev/rfkill` to `cpq-rfkill` 0660, and `/etc`, `/run` and vendor
  `/usr/lib/udev/rules.d` are scanned: earlier rfkill rules are reported as
  overridden while a later GROUP/MODE rule fails verification;
- `cpq-audio-gpio.service` has the `TimeoutStartSec=30s` drop-in and its
  `multi-user.target.wants` link (required in kiosk mode);
- the rootfs `/home/<user>` mountpoint directory remains in place and its
  `/etc/fstab` UUID matches the home image's filesystem UUID;
- the per-user enable link exists on the home image at
  `.config/systemd/user/default.target.wants/APPLaunch.service`, points at
  `/usr/lib/systemd/user/APPLaunch.service` and is owned by UID/GID 1000;
  `user-service-link.sh verify` also checks the home mount root's owner and
  every parent directory's owner/traversal and rejects escaping parent
  symlinks;
- kiosk mode: linger is root:root 0644, `default.target` points at
  `multi-user.target` (absolute, bare unit name, or equivalent relative
  target), `user@1000.service.d/10-cardputerzeroq.conf` has both
  `After` lines and `Wants=cpq-audio-gpio.service`; `lightdm-state.sh verify`
  accepts only the exact top-level `lightdm.service -> /dev/null` mask for
  `masked`/`yes`, rejects every other `lightdm.service` entry and enable link,
  enforces `disabled`/`absent`/`unchanged` per config/buildinfo, and rejects
  runtime masks, other display managers, unknown/custom SysV paths, TTY/serial
  autologin and unsafe external dependencies; Debian's managed SysV layout is
  accepted and reported, LightDM autologin is reported as neutralized, and
  `LAUNCHER_KIOSK=no` requires `LIGHTDM_STATE=unchanged` and exits nonzero
  on mismatch;
- kiosk mode first boot: `/usr/lib/systemd/system/LaunchWizard.service` is a
  root:root 0644 regular unit with the exact Q `After`/`Wants`/`ExecStart`/
  `WorkingDirectory`/`Restart`/`WantedBy` lines and no Plymouth/LightDM
  reference, is not masked/overridden in `/etc/systemd/system` and has no
  duplicate under `/lib`/`/run`/`/usr/local/lib`, and its absolute
  `multi-user.target.wants` enable link is present;
  `/var/lib/LaunchWizard` is root:root 0700 with root:root 0600 `run-oobe` and
  `run-keyboard-guide` regular markers and no stale
  `rootfs-expansion-attempted`/`account-migration.state`; Keyboard-Guide is
  installed at `KEYBOARD_GUIDE_VERSION` (`Status: install ok installed`) with
  executable `M5CardputerZero-Keyboard-Guide`, `/usr/share/Keyboard-Guide/audio`
  and `keyboard-guide.desktop` whose `Exec` carries
  `KEYBOARD_GUIDE_KEYBOARD_DEVICE=$KEYBOARD_GUIDE_DEVICE` for Q; kiosk=no
  requires the enable link/markers to be
  absent and notes the skipped flow;
- kiosk mode account: `arduino` exists at UID 1000; `/etc/shadow` holds a real
  crypt hash whose SHA-512 crypt value matches `LAUNCHER_DEFAULT_PASSWORD`
  (recomputed with host `openssl -6` or `perl crypt`; other hash schemes are
  noted and left to the shadow-state checks), last-change > 0, max-days > 0
  and no inactive/expiry; `passwd -R "$MNT" -S arduino` reports `P`;
  `chage -R "$MNT" -l arduino` does not report "must be changed" and shows a
  last-change date. kiosk=no skips these checks;
- both modes: the manifest is present and its SHA256 matches
  `LAUNCHER_APPS_MANIFEST_SHA256`; every manifest package is an arm64
  `install ok installed` stanza at the version recorded in `LAUNCHER_APPS`,
  its binary is
  executable, its desktop entry is a regular file whose `Exec=` references the
  binary; `LAUNCHER_APPS` lists one resolved `pkg=version` per manifest entry
  in manifest order; the
  compat provider is installed at `0~unoq1` with both `Provides`; the three
  app sudoers files are root:root 0440 with `%gpio` rules;
- Raspberry Pi OOBE artifacts (`piwiz` autostart, `99-cardputerzero-firstboot.conf`/
  `50-launchwizard-autologin.conf`, `userconfig`, `userconf-pi`, runtime
  `var/lib/applaunch/run-oobe`) are absent;
- `applaunch-updater.service` is masked to `/dev/null` when shipped, the
  `applaunch` APT hold is active, and any vendor mask on normal system update
  units is reported as a warning without being attributed to stage 27;
- optional `--require-q-capabilities` / `VERIFY_REQUIRE_Q_CAPABILITIES=1`
  requires the post-pin package's concrete updater guards
  (`ConditionPathExists=!/etc/applaunch/platform` in the unit and the
  platform-marker fail-closed branch in `/usr/libexec/applaunch-updater`);
  it stays off by default for the current pre-Q-capability `LAUNCHER_REF`;
- the backlight udev rule and `applaunch-power.conf` override exist,
  `installed.deb` is root:root 0600 inside root:root 0700 `updates/`,
  `/var/cache/APPLaunch` is owned by 1000:1000, and
  CardputerZero's `cardputer-adb-hotplug` unit/links and any CardputerZero
  `adbd.service.d` drop-in are absent; recorded `adbd`/`/adb_keys` before/after
  states match, `adbd.service` enable/mask state is consistent, and the live
  `/adb_keys` type, owner, mode, symlink target or content hash matches;
- `/etc/buildinfo` has no duplicate keys and carries the `LAUNCHER_*` keys
  (including `LAUNCHER_MASK_LIGHTDM`, `LAUNCHER_PLATFORM`,
  `LAUNCHER_LIGHTDM_STATE`/`PREMASKED`, `LAUNCHER_FIRSTBOOT` and
  `LAUNCHER_KEYBOARD_GUIDE_VERSION`), the version matches the package,
  `LAUNCHER_USER`/`LAUNCHER_KIOSK`/`LAUNCHER_MASK_LIGHTDM` match config, the
  first-boot/keyboard-guide values match `launchwizard`/`none` and
  `KEYBOARD_GUIDE_VERSION`/`none` per kiosk mode, the
  cached `installed.deb` matches `LAUNCHER_SHA256`, and a source build's
  `LAUNCHER_COMMIT` equals `LAUNCHER_REF`;
- `/tmp` is root:root 1777 with no stage 27 temporary files left.

It fails when `LAUNCHER_ENABLE` is not `yes` unless `--allow-disabled` or
`VERIFY_ALLOW_DISABLED=1` is passed.

`tests/lint.sh` also runs `tests/fixtures.sh`, a root-free suite over
injectable `--root` fixtures covering the LightDM state machine
(`mask=yes/no`, pre-masked, absent, `kiosk=no` + nonzero verify failures,
real Debian package SysV layout with rc links, custom SysV conflicts,
top-level/wants/runtime/DM/alias conflicts, neutralized LightDM autologin vs
fatal TTY/serial/vendor-getty autologin, external dependencies, systemctl
failures), per-user link repair (home-owner/traversal checks, mode/content
preservation, conflict refusal, escaping parent symlinks, in-home links,
mount-root layout), `/tmp` 1777 preservation/private staging (including `..`
traversal cleanup refusal), `/etc/buildinfo` replacement/deduplication,
platform-marker valid/idempotent/no-newline/NUL/CRLF/symlink handling, and
verifier `--allow-disabled`/`VERIFY_ALLOW_DISABLED` contracts. It also checks
the `files/LaunchWizard.service` content/permissions (Q ordering, no
Plymouth/LightDM) and the config invariants (kiosk `arduino` account,
`LAUNCHER_DEFAULT_PASSWORD=arduino`, Keyboard-Guide URL/version/SHA256
consistency, and the `apps.tsv` definitions: 13 rows, five tab-separated
columns, GitHub `owner/repo` entries, asset prefixes ending in `_`, and
package-relative binary/desktop paths; resolver fixtures cover latest-stable
selection, prerelease filtering, digest extraction and missing/ambiguous
assets).
`.github/workflows/full-build.yml` runs a `LAUNCHER_MASK_LIGHTDM`
`yes`/`no` matrix, asserts stages 25/26/27/28 actually executed (no SKIP or
disabled stage), that `LAUNCHER_LIGHTDM_STATE` is `masked`/`disabled` as
requested, that stage 27 logged ownership normalization, LaunchWizard
first-boot credentials/flow, `Keyboard-Guide <version> installed` and
`CardputerZero apps installed: <N> packages`, that the flash mapping points
`devcfg_a`/`devcfg_b` at the pinned SPI payload, and that `size-report.txt`
carries the buildinfo first-boot/app keys, LaunchWizard
ordering/enable link/markers, Keyboard-Guide version/files, every manifest
app row and the compat provider, `arduino` shadow aging/`passwd -S`,
root-owned top-level dirs and absent Pi OOBE artifacts; it runs
`tests/verify-devcfg.sh` and uploads
`unoq-image-mask-<yes|no>`, `size-report-mask-<yes|no>` and
`build-log-mask-<yes|no>` artifacts.

`tests/verify-efi.sh` mounts the ESP read-only (needs root; accepts an
optional image path, default `work/upstream/*/disk-sdcard.img1`) and checks:

- ESP layout: `systemd-bootaa64.efi` and the stock DTB are present,
- `loader.conf` has active `default <CPQ_EFI_ENTRY>` and
  `timeout <CPQ_EFI_TIMEOUT>` lines (comments are ignored),
- `/loader/entries/<CPQ_EFI_ENTRY>` exists, its title mentions
  CardputerZeroQ, its active `devicetree` line points at
  `/dtb/qcom/qrb2210-arduino-imola-cardputerzeroq.dtb`, and its `linux` and
  `initrd` targets exist on the ESP; when `CPQ_EFI_VIDEO` is set its active
  `options` contain that token exactly once,
- the stock boot-kernel entry exists and has no active `devicetree` line,
- the merged DTB passes `fdtget` checks (SE0 SPI `okay`, SE0 I2C and
  `encoder@58` `disabled`, `spidev@0` compatible `m5stack,m5io-hub`) and
  contains `elida,jd9852` and `m5stack,bq27220-m5`,
- optional `fsck.vfat -n` consistency check.

Real acceptance still needs a board: flash with QDL or
`arduino-flasher-cli`, then check serial console, network, App Lab and the
`unoq-product-info` command. The flash must include `devcfg_a`/`devcfg_b`
(the full image does); check that `dmesg` has no `geni_spi ... Invalid
proto 3`, `m5io-hub-core`/`m5io-hub-backlight` are loaded,
`/sys/class/backlight/4a80000.spi:spidev@0:backlight` exists and the panel
lights. Default boot should load the merged DTB and probe the
CardputerZeroQ hub, keyboard, panel, battery and audio; also verify
that the stock scheme is selectable (hold a key at boot or
`cardputerzeroq-boot-mode stock`) and that
`cardputerzeroq-boot-mode driver` restores the default. With the launcher
stage enabled, also check first boot: Keyboard-Guide runs once, then
LaunchWizard detects factory `arduino/arduino`, lets the user change the
password (account stays `arduino`), and hands off to APPLaunch; verify
`run-keyboard-guide`/`run-oobe` are consumed, `LaunchWizard.service` is
disabled afterwards, no expansion/migration/Pi artifacts exist, and
`systemctl is-active APPLaunch` (user manager UID 1000) runs with LightDM
disabled/masked (no desktop/login). Then check the 320x170 APPLaunch UI,
`/sys/class/graphics/fb0` (`bits_per_pixel=16`, `stride=640`, 320x170), that
cpzcat and LVGL apps render correctly without color separation,
keyboard/backlight, audio and battery on the CardputerQ panel, that the Q
groups and polkit/rfkill/audio rules work without an interactive login, that
`applaunch` is held and the self-updater masked, that `/`, `/etc`, `/usr` are
root:root and `/tmp` is 1777, that the 13 installed CardputerZero apps appear
in APPLaunch and launch (Camera/FactoryTest with the libcamera0.8 stack, the
sudo-backed Cap-CC1101-NFC/SubG-Chat/Cap-LoRa-1262-GPS via the gpio group, and
the audio apps with pulseaudio-utils), and that Arduino's ADB path and `/adb_keys`
still work (the image does not change `adbd`). Before that, confirm on the
built image that `LAUNCHER_LIGHTDM_STATE` is `masked` or `disabled` as
requested, `LAUNCHER_FIRSTBOOT=launchwizard`,
`LAUNCHER_KEYBOARD_GUIDE_VERSION` is the pinned version,
`LAUNCHER_APPS` lists the 13 packages, and
`/etc/applaunch/platform` is present with the expected ownership/mode.

## Future work

- Generate an SBOM (`syft`) and scan it (`grype`).
- Sign artifacts (`minisign`/`cosign`) and publish a signed `info.json`.
- Add a `tests/hardware/` checklist and a LAVA/labgrid job.
- A `--diff` mode that reports packages/files that differ from upstream.
- Validate the CardputerQ LaunchWizard first-boot flow and Keyboard-Guide
  end-to-end on hardware (factory detection, password change, handoff, marker
  consumption, LightDM-disabled boot, and manual Keyboard-Guide re-launch via
  the patched desktop `Exec`). Also port any CardputerZero audio
  tuning (rtkit/rlimit/WirePlumber default volume) that hardware testing
  shows is needed, and consider `fbcon=map:off` in the CPQ boot entry if the
  kernel console paints over the launcher.
- Revisit the Q update path (compatibility/rollback marker, trusted package
  verification and a tested OTA flow) before lifting the first-release APT
  hold / updater mask.
- If kernel updates are needed, add a stage that regenerates the U-Boot
  `boot.img` and DTB together with the rootfs.
- MCU firmware (App/IAP/OTA) flashing and the spidev boot mode remain
  separate upstream/manual steps.
- Make the DTB/overlay names and stock-entry lookup in the upstream installer
  and stage 26 verification generic so bumping `UPSTREAM_VERSION` does not
  need manual path updates.
- Consider automatic rollback to the stock entry if the driver DTB fails to
  boot (the stock fallback is currently manual).
