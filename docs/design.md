# Design notes

## Goal

Produce a product-specific UNO Q image while keeping the vendor boot chain,
partition layout and Arduino user space. The only thing that changes is the
ext4 root filesystem (and a small amount of metadata).

## Non-goals

- Rebuilding the kernel, U-Boot, ABL, firehose binaries or QDL XML.
- Supporting arbitrary boards. `BOARD` is an exact match in `info.json`.
- Producing a rootfs smaller than the upstream partition. Shrinking or growing
  the partition requires updating the QDL partition definition too.
- Full OTA/A-B update design. That is a separate layer (RAUC, SWUpdate,
  Mender, or Arduino's own updater).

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
   upstream version, upstream sha256 and build timestamp.
5. **Pinned inputs.** `UPSTREAM_VERSION` + `UPSTREAM_SHA256` are checked
   against `info.json`; a mismatch fails the build.

## Stage contract

`build.sh` exports the config and directories, then runs each
`stages/<name>/run.sh` as a subprocess. Stages communicate through:

- `work/upstream.env`: `VERSION`, `URL`, `SHA256`, `KERNEL`, `OS`, `BOARD`,
  `TARBALL`
- `work/image.env`: `EXTRACT_DIR`, `EXTRACT_TOP`, `ROOTFS_IMG`, `ROOTFS_UUID`
- `work/artifact.env`: `ARTIFACT`, `ARTIFACT_SHA256`, `VERSION`

Stages are individually rerunnable as long as the state files exist. The
directories `work/`, `cache/` and `dist/` are git-ignored.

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
- `e2fsck -f -y` runs before repacking; `zerofree` is optional.
- The rootfs keeps at least 10% free space; otherwise the stage warns. Growing
  it requires matching changes to the QDL partition definitions.

## Testing

`tests/verify-image.sh` checks:

- artifact checksum against the sidecar,
- `disk-sdcard.img2` is still present in the tar,
- `info.json` references the artifact and has a sha256,
- `e2fsck -fn` on the extracted rootfs (when `work/upstream` exists).

Real acceptance still needs a board: flash with QDL or
`arduino-flasher-cli`, then check serial console, network, App Lab and the
`unoq-product-info` command.

## Future work

- Generate an SBOM (`syft`) and scan it (`grype`).
- Sign artifacts (`minisign`/`cosign`) and publish a signed `info.json`.
- Add a `tests/hardware/` checklist and a LAVA/labgrid job.
- A `--diff` mode that reports packages/files that differ from upstream.
- If kernel updates are needed, add a stage that regenerates the U-Boot
  `boot.img` and DTB together with the rootfs.
