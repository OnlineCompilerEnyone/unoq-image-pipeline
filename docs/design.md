# Design notes

## Goal

Produce a product-specific UNO Q image while keeping the vendor boot chain,
partition layout and Arduino user space. The only thing that changes is the
ext4 root filesystem (and a small amount of metadata).

On top of that, the image carries the CardputerZeroQ driver stack (stage
`25-cardputerzeroq`): kernel modules built against the image's own kernel,
DT overlays, udev/keymap/UAPI files and the audio userspace glue, with
provenance recorded in `/etc/buildinfo`.

## Non-goals

- Rebuilding the kernel, U-Boot, ABL, firehose binaries or QDL XML.
- Supporting arbitrary boards. `BOARD` is an exact match in `info.json`.
- Producing a rootfs smaller than the upstream partition. Shrinking or growing
  the partition requires updating the QDL partition definition too.
- Full OTA/A-B update design. That is a separate layer (RAUC, SWUpdate,
  Mender, or Arduino's own updater).
- Activating the CardputerZeroQ device-tree overlays. The pipeline installs
  `.dtbo` files under `/boot/firmware/overlays/` but keeps the vendor DTB
  and boot entries untouched; merging a DTB and adding a boot entry that
  references it is a separate step.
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
   upstream version, upstream sha256 and build timestamp; when stage 25
   runs, it also contains `CPQ_REPO`, `CPQ_COMMIT` and `CPQ_KVERS`.
5. **Pinned inputs.** `UPSTREAM_VERSION` + `UPSTREAM_SHA256` are checked
   against `info.json`; a mismatch fails the build. `CPQ_REF` pins the
   CardputerZeroQ driver source; bump it together with a verified build.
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
8. **Vendor kernel, DTB and boot chain stay untouched.** Stage 25 only adds
   files to the ext4 rootfs. It never replaces the kernel or DTB, never
   regenerates U-Boot `boot.img`, never adds or edits boot entries, and never
   changes the partition layout.

## Stage contract

`build.sh` exports the config and directories, then runs each
`stages/<name>/run.sh` as a subprocess. Stages communicate through:

- `work/upstream.env`: `VERSION`, `URL`, `SHA256`, `KERNEL`, `OS`, `BOARD`,
  `TARBALL`
- `work/image.env`: `EXTRACT_DIR`, `EXTRACT_TOP`, `ROOTFS_IMG`, `ROOTFS_UUID`
- `work/artifact.env`: `ARTIFACT`, `ARTIFACT_SHA256`, `VERSION`

Stages run in sorted order: `00-fetch` → `10-extract` → `20-customize` →
`25-cardputerzeroq` → `30-clean` → `40-repack` → `50-publish`.

`25-cardputerzeroq` uses `lib/chroot.sh` for the mount/chroot lifecycle. It
sources the helpers, loop-mounts the rootfs, binds `/dev`, `/dev/pts`,
`/proc` and `/sys`, replaces `/etc/resolv.conf` and blocks service starts
with `policy-rc.d`, then calls `chroot_run` to execute
`stages/25-cardputerzeroq/build-in-chroot.sh` inside the chroot. An EXIT
trap calls `chroot_teardown`, which restores the replaced files and unmounts
in reverse order. The stage needs network on the host (sparse git fetch of
the pinned driver source into `work/cardputerzeroq-src`) and inside the
chroot (`apt-get`). It writes no new state file; its output is the modified
rootfs and the appended `/etc/buildinfo` lines. `CPQ_ENABLE=no` makes it
exit 0 without touching the image.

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

**DT overlay activation caveat.** The QRB2210 boot flow does not dynamically
load `.dtbo` files. Installing the overlays under `/boot/firmware/overlays/`
does not make `m5io-hub`, the TCA8418 keyboard or the JD9852A panel probe:
the overlays must be merged into a complete DTB and a boot entry must point
at that DTB. The stock boot entry has no `devicetree` line (the kernel uses
the factory DTB passed by U-Boot), and the upstream deployment procedure
installs a merged DTB under `/boot/efi/dtb/qcom/` plus a separate boot entry.
The pipeline deliberately keeps the vendor kernel, DTB and boot chain
untouched by invariant, so it builds and installs the modules and records
provenance, and leaves DT activation as a separate step. The upstream
`install-dtb` target can install a pre-merged DTB once one is produced.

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
  `cpq-audio-gpio.sh`, `m5io_hubdev.py` and `m5io_hub_ota.py`,
- `PRODUCT`, `UPSTREAM_VERSION`, `CPQ_REPO`, `CPQ_COMMIT`, `CPQ_KVERS` and
  `CPQ_PATCHES` in `/etc/buildinfo`,
- unless `CPQ_KEEP_BUILD_DEPS=yes`, that no `gcc`/`linux-headers-*` packages
  remain in dpkg status; leftover apt caches/lists are informational warnings.

It skips cleanly when `CPQ_ENABLE` is not `yes`. `tests/size-report.sh` adds a
`## CardputerZeroQ` section listing the driver modules under `extra/` and
`updates/`, DT overlays, key userspace files and `/etc/buildinfo` lines.

Real acceptance still needs a board: flash with QDL or
`arduino-flasher-cli`, then check serial console, network, App Lab and the
`unoq-product-info` command. For the CardputerZeroQ hardware, also check the
hub, keyboard, panel and audio; note that the DT overlay still has to be
activated (merged DTB and boot entry) before those devices probe.

## Future work

- Generate an SBOM (`syft`) and scan it (`grype`).
- Sign artifacts (`minisign`/`cosign`) and publish a signed `info.json`.
- Add a `tests/hardware/` checklist and a LAVA/labgrid job.
- A `--diff` mode that reports packages/files that differ from upstream.
- If kernel updates are needed, add a stage that regenerates the U-Boot
  `boot.img` and DTB together with the rootfs.
- Activate the CardputerZeroQ overlays: merge a DTB with the vendor DTB and
  the installed `.dtbo` files and add a boot entry that references it, while
  still preserving the vendor factory DTB and boot chain.
