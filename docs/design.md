# Design notes

## Goal

Produce a product-specific UNO Q image while keeping the vendor bootloader,
kernel, stock DTB, boot entries and partition layout. The pipeline modifies
the ext4 root filesystem (`disk-sdcard.img2`) and the FAT32 ESP
(`disk-sdcard.img1`).

On top of that, the image carries the CardputerZeroQ driver stack (stage
`25-cardputerzeroq`): kernel modules built against the image's own kernel,
DT overlays, udev/keymap/UAPI files and the audio userspace glue, with
provenance recorded in `/etc/buildinfo`. Stage `26-efi-boot` activates the
stack by installing a merged DTB and a second systemd-boot entry on the ESP
and making it the default boot scheme while leaving the stock entry as the
fallback.

## Non-goals

- Rebuilding the kernel, U-Boot, ABL, firehose binaries or QDL XML.
- Supporting arbitrary boards. `BOARD` is an exact match in `info.json`.
- Producing a rootfs smaller than the upstream partition. Shrinking or growing
  the partition requires updating the QDL partition definition too.
- Full OTA/A-B update design. That is a separate layer (RAUC, SWUpdate,
  Mender, or Arduino's own updater).
- Replacing the vendor bootloader, kernel, stock DTB or stock boot entries.
  Stage 26 only adds a new DTB file and a new systemd-boot entry and switches
  `loader.conf` default/timeout; the stock scheme remains as the fallback.
- MCU firmware (App/IAP/OTA images) and the spidev boot mode. Those are
  separate upstream/manual steps.
- Cross-compiling the CardputerZeroQ modules from the x86_64 build host. The
  headers package ships arm64 build tools, so the modules are built inside
  the arm64 chroot.

## Invariants

1. **Filesystem UUID is stable.** `30-clean` asserts it did not change.
   `/etc/fstab` and the boot chain may reference it. Never `mkfs` the image.
2. **The tar layout is stable.** `40-repack` tars the top-level entries of the
   extracted upstream tree, preserving the original directory name and the
   `disk-sdcard.img2` file name. `arduino-flasher-cli` accepts the result.
3. **No machine identity leaks.** `/etc/machine-id` is emptied, SSH host keys
   are removed and regenerated before `ssh.service`, logs and apt caches are
   removed.
4. **Provenance is recorded.** `/etc/buildinfo` contains the product name,
   upstream version, upstream sha256 and build timestamp; stage 25 appends
   `CPQ_REPO`, `CPQ_COMMIT`, `CPQ_KVERS` and `CPQ_PATCHES`, and stage 26
   appends `CPQ_EFI_DTB`, `CPQ_EFI_ENTRY`, `CPQ_BOOT_TIMEOUT` and
   `CPQ_STOCK_ENTRY`.
5. **Pinned inputs.** `UPSTREAM_VERSION` + `UPSTREAM_SHA256` are checked
   against `info.json`; a mismatch fails the build. `CPQ_REF` pins the
   CardputerZeroQ driver source; bump it together with a verified build.
   Local backports live in `stages/25-cardputerzeroq/patches/` and are
   recorded as `CPQ_PATCHES`.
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
8. **Vendor bootloader, kernel, stock DTB and stock entries stay untouched.**
   The pipeline never replaces `systemd-bootaa64.efi`, the boot kernel or the
   stock DTB (`/dtb/qcom/qrb2210-arduino-imola.dtb` and its overlays), and
   never edits the stock entries under `/loader/entries/`. Stage 26 only adds
   `/dtb/qcom/qrb2210-arduino-imola-cardputerzeroq.dtb` and
   `/loader/entries/cardputerzeroq.conf`, switches `loader.conf` to that
   entry with `CPQ_EFI_TIMEOUT`, and installs `cardputerzeroq-boot-mode`. It
   never regenerates U-Boot `boot.img` or changes the partition layout.
9. **Merged DTB comes from the image's own DTB.** Stage 25 merges the boot
   kernel's `/usr/lib/linux-image-<kver>/qcom/qrb2210-arduino-imola.dtb` with
   `qrb2210-arduino-imola-video_sound-usbc.dtbo`, `cardputerzeroq-overlay.dtbo`
   and `jd9852a.dtbo`, and fails unless the result enables SE0 SPI, disables
   SE0 I2C and the ANX7625 encoder, binds `spidev@0` to `m5stack,m5io-hub`
   and contains `elida,jd9852`. Stage 26 installs only this merged DTB.
10. **Stock scheme remains selectable.** The stock boot-kernel entry stays in
    place as the default-device-tree fallback. `loader.conf` selects the
    driver entry by default with `timeout 0` (menu forced by holding a key),
    and `cardputerzeroq-boot-mode {normal|driver|stock|status}` switches the
    default on the device without depending on `/etc/machine-id`.

## Stage contract

`build.sh` exports the config and directories, then runs each
`stages/<name>/run.sh` as a subprocess. Stages communicate through:

- `work/upstream.env`: `VERSION`, `URL`, `SHA256`, `KERNEL`, `OS`, `BOARD`,
  `TARBALL`
- `work/image.env`: `EXTRACT_DIR`, `EXTRACT_TOP`, `ROOTFS_IMG`, `ROOTFS_UUID`
- `work/artifact.env`: `ARTIFACT`, `ARTIFACT_SHA256`, `VERSION`

Stages run in sorted order: `00-fetch` → `10-extract` → `20-customize` →
`25-cardputerzeroq` → `26-efi-boot` → `30-clean` → `40-repack` →
`50-publish`.

`25-cardputerzeroq` uses `lib/chroot.sh` for the mount/chroot lifecycle. It
sources the helpers, loop-mounts the rootfs, binds `/dev`, `/dev/pts`,
`/proc` and `/sys`, replaces `/etc/resolv.conf` and blocks service starts
with `policy-rc.d`, then calls `chroot_run` to execute
`stages/25-cardputerzeroq/build-in-chroot.sh` inside the chroot. An EXIT
trap calls `chroot_teardown`, which restores the replaced files and unmounts
in reverse order. The stage needs network on the host (sparse git fetch of
the pinned driver source into `work/cardputerzeroq-src`) and inside the
chroot (`apt-get`). It writes no new state file; its output is the modified
rootfs, the appended `/etc/buildinfo` lines and the merged boot-kernel DTB
handed to stage 26 in `work/cardputerzeroq-efi/`. `CPQ_ENABLE=no` makes it
exit 0 without touching the image.

`26-efi-boot` mounts two images: the ESP (`$(dirname "$ROOTFS_IMG")/$ESP_PARTITION`,
usually `disk-sdcard.img1`) at `work/esp` and the rootfs (`ROOTFS_IMG`) at
`work/rootfs`. Its EXIT trap unmounts both. It needs the merged DTB from
stage 25 and also skips when `CPQ_ENABLE=no`. It derives the driver entry
from the stock entry for the boot kernel (found via
`/etc/kernel/entry-token` or by scanning entries), leaves the stock DTB and
stock entries untouched, appends the `CPQ_EFI_*`/`CPQ_BOOT_TIMEOUT`/
`CPQ_STOCK_ENTRY` lines to `/etc/buildinfo`, and is rerunnable with
`--only 26-efi-boot`.

Stages are individually rerunnable as long as the state files exist. The
directories `work/`, `cache/` and `dist/` are git-ignored.

## CardputerZeroQ driver stage

Stage `25-cardputerzeroq` adds M5Stack CardputerZeroQ hardware support to the
rootfs between customization and cleanup.

**Source and pinning.** `run.sh` sparse-fetches `m5stack-linux-dtoverlays`
branch `cpQ` at `CPQ_REF` on the host (only `modules/CardputerZeroQ`,
`modules/tca8418-1.0` and `modules/jd9852a`; currently
`50271c60eb4bc5222e6f5b09a6b872c711d5403c`) into
`work/cardputerzeroq-src`. It resolves the commit, warns if `CPQ_REF` is not
a full commit, applies local backports from
`stages/25-cardputerzeroq/patches/`, and copies the modules tree into the
chroot. Bump `CPQ_REF` only together with a verified build. The only current
backport is the 7.2.11 `pm4125_codec_free` guard against removing a stale
SoundWire stream on a repeated `hw_free`; applied patches are recorded as
`CPQ_PATCHES` in `/etc/buildinfo`.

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
- Builds with the image's own compiler and headers, so vermagic matches the
  booting kernel. The upstream Makefiles default to `uname -r`, which inside
  the chroot is the build host's kernel, so `ARCH=arm64`, `KERNELDIR`,
  `KVER`, `OVERLAYDIR`, `ROOTFSPATH`, `EXTRADIR`, `TCA8418_DIR` and
  `UPDATESDIR` are passed explicitly.
- Cleans stale objects between kernels, installs the modules, runs
  `depmod -a <kver>`, and verifies `modinfo -F vermagic` for every installed
  `.ko`.
- Purges the packages added by the stage (detected with `dpkg-query`
  before/after), except `kmod` which stays as a runtime tool, then runs
  `apt-get clean`; build files under `/tmp/cardputerzeroq-build` are removed
  from the rootfs. With `CPQ_KEEP_BUILD_DEPS=yes` nothing is purged; the
  compiler and kernel headers are kept for on-device rebuilds.
- Merges and validates the boot kernel's DTB from the image's own DTB and
  overlays (see [EFI boot stage](#efi-boot-stage-26-efi-boot)), then exports
  it to `work/cardputerzeroq-efi/` for stage 26.

**Installed files.** For every `<kver>`:

| Path | Contents |
|---|---|
| `/lib/modules/<kver>/extra/m5io/` | `m5io-hub-{core,gpio,i2c,spi,backlight,uart,ir}.ko` (7 modules) and `tca8418_keypad_m5stack.ko` |
| `/lib/modules/<kver>/extra/` | `panel-elida-jd9852a.ko` |
| `/lib/modules/<kver>/updates/cardputerzeroq-audio/` | `snd-soc-pm4125.ko`, `snd-soc-wcd-mbhc.ko` (same names as the in-tree codecs; `updates/` wins in depmod order) |
| `/boot/firmware/overlays/` | `cardputerzeroq-overlay.dtbo`, `jd9852a.dtbo` (the Raspberry Pi-only `tca8418_m5stack.dtbo` built by `install-tca8418` is removed: the QRB2210 keypad node is in `cardputerzeroq-overlay.dts`) |
| `/etc/udev/rules.d/` | `99-cardputerzeroq-keyboard.rules`, `99-cardputer-zero-keyboard.rules` |
| `/usr/share/keymaps/` | `tca8418_keypad_m5stack_keymap.map` |
| `/usr/include/linux/` | `m5io-hub-uapi.h` |
| `/usr/share/alsa/ucm2/` | `conf.d/qcm2290/Arduino-Imola-1.0.conf`, `Qualcomm/qcm2290/Arduino-Imola-HiFi.conf` |
| `/etc/wireplumber/wireplumber.conf.d/` | `50-cpq-s16.conf` |
| `/usr/local/bin/` | `cpq-audio-gpio.sh`, `m5hub_main_probe.py`, `m5io_hubdev.py`, `m5io_hub_ota.py` |
| `/etc/systemd/system/` | `cpq-audio-gpio.service` plus the `multi-user.target.wants/` symlink |

`run.sh` appends `CPQ_REPO`, `CPQ_COMMIT`, `CPQ_KVERS` and `CPQ_PATCHES` to
`/etc/buildinfo`.

**Boot activation.** The QRB2210 boot flow does not dynamically load `.dtbo`
files, so stage 25 merges them into a complete DTB and stage 26 installs that
DTB plus a systemd-boot entry that references it. See
[EFI boot stage](#efi-boot-stage-26-efi-boot).

## EFI boot stage (26-efi-boot)

Stage `26-efi-boot` turns the merged DTB into the default boot scheme on the
ESP and keeps the stock scheme as the fallback.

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

**Merged DTB chain and validation.** Stage 25 builds the merged DTB inside
the arm64 chroot for `BOOT_KVER` only (extra `CPQ_KVERS` kernels are not
merged):

```
qrb2210-arduino-imola.dtb                              (rootfs, image)
  + qrb2210-arduino-imola-video_sound-usbc.dtbo        (rootfs, image)
  + cardputerzeroq-overlay.dtbo                        (built by stage 25)
  + jd9852a.dtbo                                       (built by stage 25)
  = qrb2210-arduino-imola-cardputerzeroq.dtb
```

The base DTB and video/sound overlay come from
`/usr/lib/linux-image-<kver>/qcom/` in the rootfs; `fdtoverlay` chains the
four files. The stage fails unless the result passes:

- `spi@4a80000` (SE0 SPI) `status` = `okay`,
- `i2c@4a80000` (SE0 I2C) `status` = `disabled`,
- `i2c@4a84000/encoder@58` (ANX7625 bridge) `status` = `disabled`,
- `spi@4a80000/spidev@0` `compatible` = `m5stack,m5io-hub`,
- strings `m5stack,m5io-hub` and `elida,jd9852` present.

`run.sh` copies the merged file to
`work/cardputerzeroq-efi/qrb2210-arduino-imola-cardputerzeroq.dtb` before
removing the chroot build directory.

**ESP changes.** Stage 26 mounts the ESP and rootfs read-write and:

- verifies that the ESP's stock `qrb2210-arduino-imola.dtb` and
  `qrb2210-arduino-imola-video_sound-usbc.dtbo` are byte-identical to the
  rootfs copies stage 25 merged (fails otherwise, so the merged DTB cannot
  be based on a different DTB than the ESP boots with);
- installs the merged DTB at
  `/dtb/qcom/qrb2210-arduino-imola-cardputerzeroq.dtb`;
- derives `/loader/entries/cardputerzeroq.conf` from the stock boot-kernel
  entry: it removes any active `devicetree` line, sets the title to
  `Debian GNU/Linux 13 (trixie) - CardputerZeroQ`, keeps the stock
  `linux`/`initrd`/`options` lines, and appends
  `devicetree /dtb/qcom/qrb2210-arduino-imola-cardputerzeroq.dtb`;
- rewrites `/loader/loader.conf` by dropping the active `default` and
  `timeout` lines (other lines and comments stay) and appending
  `default cardputerzeroq.conf` and `timeout 0`;
- installs `/usr/local/bin/cardputerzeroq-boot-mode` in the rootfs and
  appends `CPQ_EFI_DTB`, `CPQ_EFI_ENTRY`, `CPQ_BOOT_TIMEOUT` and
  `CPQ_STOCK_ENTRY` to `/etc/buildinfo`.

The entry name comes from `CPQ_EFI_ENTRY` (validated as a plain `.conf`
filename, and rejected if it would overwrite the stock entry); the stock
entry for the boot kernel is looked up through `/etc/kernel/entry-token` (or
by scanning for a `version <kver>` match in `/loader/entries/`, skipping any
entry with an active `devicetree` line). `CPQ_EFI_TIMEOUT` is validated as a
non-negative number or `menu-force`/`menu-hidden`/`menu-disabled`. Stock
entries, the stock DTB, the kernel/initrd files and `systemd-bootaa64.efi`
are never modified.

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
from `CPQ_EFI_TIMEOUT`). Stage 26 cannot clear EFI variables already present in a used
device's NVRAM; run `cardputerzeroq-boot-mode driver` once after flashing if
an old `LoaderEntryDefault` (or `LoaderConfigTimeout`) exists.

**Kernel changes.** Only the boot kernel selected from `info.json` is merged,
and the driver entry is derived from that kernel's stock entry. Bumping
`UPSTREAM_VERSION` (or adding kernels only in `CPQ_KVERS`) may require
re-checking the DTB/overlay paths and rebuilding the merged DTB and entry;
stage 26 fails fast if the stock boot-kernel entry is missing.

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
  `apt-get clean`.
- `26-efi-boot` runs before `30-clean` and modifies the ESP
  (`disk-sdcard.img1`) plus `/usr/local/bin/cardputerzeroq-boot-mode` and
  `/etc/buildinfo` in the rootfs. `30-clean` still cleans only the rootfs and
  checks its UUID; the ESP boot files are left in place.
- `e2fsck -f -y` runs before repacking; `zerofree` is optional.
- The rootfs keeps at least 10% free space; otherwise the stage warns. Growing
  it requires matching changes to the QDL partition definitions.

## Testing

`tests/verify-image.sh` checks:

- artifact checksum against the sidecar,
- `disk-sdcard.img2` is still present in the tar,
- `info.json` references the artifact and has a sha256,
- `e2fsck -fn` on the extracted rootfs (when `work/upstream` exists).

`tests/verify-driver.sh` mounts the built rootfs read-only (needs root;
accepts an optional image path, default `work/upstream/*/disk-sdcard.img2`)
and checks the CardputerZeroQ installation:

- target kernels: the boot kernel from `work/upstream.env` (or
  `cache/info.json` matching `BOARD` + `UPSTREAM_VERSION`), any installed
  kernel with driver directories, and `CPQ_KVERS` from config or
  `/etc/buildinfo`; each must have the modules under `extra/m5io/`,
  `extra/panel-elida-jd9852a.ko`, the audio overrides, matching `vermagic`
  and `modules.dep` entries; the boot kernel must be covered,
- DTBOs (and that the Raspberry Pi-only `tca8418_m5stack.dtbo` is absent),
  udev rules, keymap, UAPI header, audio UCM/WirePlumber files, the GPIO
  service and its `multi-user.target.wants` symlink, executable
  `cpq-audio-gpio.sh`, `m5io_hubdev.py`, `m5io_hub_ota.py` and
  `cardputerzeroq-boot-mode`,
- `PRODUCT`, `UPSTREAM_VERSION`, `CPQ_REPO`, `CPQ_COMMIT`, `CPQ_KVERS`,
  `CPQ_PATCHES`, `CPQ_EFI_DTB`, `CPQ_EFI_ENTRY`, `CPQ_BOOT_TIMEOUT` and
  `CPQ_STOCK_ENTRY` in `/etc/buildinfo`,
- unless `CPQ_KEEP_BUILD_DEPS=yes`, that no `gcc`/`linux-headers-*` packages
  remain in dpkg status; leftover apt caches/lists are informational warnings.

Both `verify-driver.sh` and `verify-efi.sh` skip cleanly when `CPQ_ENABLE` is
not `yes`. `tests/size-report.sh` adds a `## CardputerZeroQ` section listing
the driver modules under `extra/` and `updates/`, DT overlays, key userspace
files and `/etc/buildinfo` lines, plus an `## EFI boot` section with
`loader.conf`, entries, `qrb2210-arduino-imola*` DTBs, merged-DTB `fdtget`
properties, the boot-mode script and the `CPQ_EFI_*` buildinfo lines.

`tests/verify-efi.sh` mounts the ESP read-only (needs root; accepts an
optional image path, default `work/upstream/*/disk-sdcard.img1`) and checks:

- ESP layout: `systemd-bootaa64.efi` and the stock DTB are present,
- `loader.conf` has active `default <CPQ_EFI_ENTRY>` and
  `timeout <CPQ_EFI_TIMEOUT>` lines (comments are ignored),
- `/loader/entries/<CPQ_EFI_ENTRY>` exists, its title mentions
  CardputerZeroQ, its active `devicetree` line points at
  `/dtb/qcom/qrb2210-arduino-imola-cardputerzeroq.dtb`, and its `linux` and
  `initrd` targets exist on the ESP,
- the stock boot-kernel entry exists and has no active `devicetree` line,
- the merged DTB passes `fdtget` checks (SE0 SPI `okay`, SE0 I2C and
  `encoder@58` `disabled`, `spidev@0` compatible `m5stack,m5io-hub`) and
  contains `elida,jd9852`,
- optional `fsck.vfat -n` consistency check.

Real acceptance still needs a board: flash with QDL or
`arduino-flasher-cli`, then check serial console, network, App Lab and the
`unoq-product-info` command. Default boot should load the merged DTB and
probe the CardputerZeroQ hub, keyboard, panel and audio; also verify that the
stock scheme is selectable (hold a key at boot or
`cardputerzeroq-boot-mode stock`) and that
`cardputerzeroq-boot-mode driver` restores the default.

## Future work

- Generate an SBOM (`syft`) and scan it (`grype`).
- Sign artifacts (`minisign`/`cosign`) and publish a signed `info.json`.
- Add a `tests/hardware/` checklist and a LAVA/labgrid job.
- A `--diff` mode that reports packages/files that differ from upstream.
- If kernel updates are needed, add a stage that regenerates the U-Boot
  `boot.img` and DTB together with the rootfs.
- MCU firmware (App/IAP/OTA) flashing and the spidev boot mode remain
  separate upstream/manual steps.
- Make the DTB/overlay names and stock-entry lookup in stage 25/26 generic so
  bumping `UPSTREAM_VERSION` does not need manual path updates.
- Consider automatic rollback to the stock entry if the driver DTB fails to
  boot (the stock fallback is currently manual).
