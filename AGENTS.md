# AGENTS.md

Guidance for coding agents working in this repository. Read `README.md` for
user-facing docs and `docs/design.md` for invariants and the stage contract.

## What this repo does

It derives a product image from Arduino's official UNO Q Debian image. It
does not build a distro. The pipeline downloads the pinned upstream
`tar.zst`, mounts the ext4 rootfs (`disk-sdcard.img2`), customizes it in an
arm64 chroot, builds and installs the CardputerZeroQ drivers in a second
chroot pass, cleans it, and repacks it in the upstream tar layout.

The boot chain (ABL, U-Boot, firehose, QDL XML), partition layout, kernel,
DTB and boot entries are vendor-owned and must stay untouched.

## Layout

- `build.sh`: orchestrator. Sources `config/build.conf` with `set -a`, then
  runs every `stages/<NN-name>/run.sh` in sorted order as a subprocess.
- `config/build.conf`: bash-sourced config (upstream + CardputerZeroQ pins,
  product name, zstd level). Must stay valid shell.
- `lib/common.sh`: `log`, `warn`, `die`, `require_cmd`, `source_state`,
  `as_root`. Sourced, not executed.
- `lib/chroot.sh`: loop-mount/chroot helpers (`chroot_setup`,
  `chroot_teardown`, `chroot_run`), sourced after `lib/common.sh`. Callers
  set `SUDO=()` or `SUDO=(sudo)` and must call `chroot_teardown` from an EXIT
  trap.
- `lib/parse_release.py`: selects one release from upstream `info.json` and
  prints `KEY=value` lines for `eval`.
- `stages/00-fetch` → `10-extract` → `20-customize` → `25-cardputerzeroq` →
  `30-clean` → `40-repack` → `50-publish`.
- `stages/20-customize/{packages.list,files/,post-install.sh}`: the main
  places for product customization (the CardputerZeroQ driver stack is
  installed by stage 25).
- `stages/25-cardputerzeroq/{run.sh,build-in-chroot.sh,patches/}`: fetches
  the pinned `m5stack-linux-dtoverlays` `cpQ` source on the host, applies
  the local backports in `patches/`, mounts the rootfs, and
  builds/installs the CardputerZeroQ driver stack inside the arm64 chroot.
  `build-in-chroot.sh` only runs inside the image chroot.
- `tests/`: `lint.sh` (static), `verify-image.sh` (artifact checks),
  `verify-driver.sh` (rootfs driver checks, needs root), `size-report.sh`
  (rootfs size + driver inventory, needs root).
- `work/`, `cache/`, `dist/`: git-ignored build state, upstream cache and
  output. The driver source is fetched into `work/cardputerzeroq-src`.

## Commands

```bash
./tests/lint.sh          # bash -n, py_compile, shellcheck -S error, exec bits
./build.sh --list        # list stages
./build.sh --plan        # resolve the pinned release over the network, no download
./build.sh               # full build: ~30 GiB free, sudo, arm64 binfmt
./build.sh --only 30-clean
./build.sh --from 40-repack
./tests/verify-image.sh  # after a build
./tests/verify-driver.sh # driver checks on the built rootfs (root; runs in CI)
```

`make lint|plan|build|verify|clean|clean-all` wraps the same commands.

Run `./tests/lint.sh` after every change. Install `shellcheck` if it is
missing; CI runs it. `--plan` needs network access only.

Builds run only on GitHub-hosted runners, never on the developer machine.
Do not run `./build.sh` (any stage, including `00-fetch`), kernel module
builds or `sudo` mounts locally. To test a pipeline change, push it and run
`.github/workflows/full-build.yml` (manual dispatch or push to
`test/full-build`), then read the run logs and the `unoq-image` /
`size-report` artifacts. Local work is limited to editing, `tests/lint.sh`,
`./build.sh --list` and `./build.sh --plan`.

Stage 25 needs network on the host (pinned driver fetch) and inside the
chroot (`apt-get`); both are available on the hosted runner.

## Invariants (do not break)

1. Never change the rootfs filesystem UUID. Never run `mkfs` or `tune2fs -U`
   on the image. `30-clean` asserts the UUID is unchanged.
2. Keep the tar layout: same top-level directory name and the
   `disk-sdcard.img2` file name, so `arduino-flasher-cli` still accepts it.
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
9. Never touch the vendor kernel, DTB, boot chain, boot entries or partition
   layout. Stage 25 only adds files to the rootfs; do not merge the DTB or add
   boot entries.
10. Keep the driver source pinned. Bump `CPQ_REF` together with a verified
    build. Local backports live in `stages/25-cardputerzeroq/patches/` and
    must be recorded; `CPQ_REPO`, `CPQ_COMMIT`, `CPQ_KVERS` and
    `CPQ_PATCHES` are appended to `/etc/buildinfo`.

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
  `20-customize`).
- Stages that mount must register a `trap cleanup EXIT` that unmounts in
  reverse order and restores anything they replaced (see `20-customize`:
  `resolv.conf`, `policy-rc.d`; `25-cardputerzeroq` uses `lib/chroot.sh` and
  calls `chroot_teardown` from its EXIT trap). A failed build must not leave
  mounts behind.
- Stages that enter the arm64 chroot should use `lib/chroot.sh`: source
  `lib/common.sh` first, set `SUDO`, call `chroot_setup`, trap
  `chroot_teardown`, and run commands with `chroot_run`. `25-cardputerzeroq`
  fetches the pinned driver source on the host and needs network inside the
  chroot for `apt-get`.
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
  including the CardputerZeroQ driver build in stage 25. It uses
  `ZSTD_LEVEL=12`, caches `cache/` keyed by
  `hashFiles('config/build.conf')`, runs `tests/verify-image.sh`,
  `tests/verify-driver.sh` and `tests/size-report.sh`, and uploads `dist/` as
  the `unoq-image` artifact (`compression-level: 0`) plus `size-report`
  (which includes the driver inventory).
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
- CardputerZeroQ DT overlays are installed under `/boot/firmware/overlays/`,
  but the QRB2210 boot flow does not dynamically load `.dtbo` files: a merged
  DTB and a boot entry that references it are still needed to activate
  `m5io-hub`, the keyboard and the panel. The pipeline keeps the vendor DTB
  and boot chain untouched, so the modules are built and installed and
  provenance is recorded, while DT activation is a separate step.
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
  audio override (`pm4125_codec_free` hw_free guard). Re-check patches when
  bumping `CPQ_REF`; remove them once the upstream `cpQ` branch contains the
  fix. The Raspberry Pi-only `tca8418_m5stack.dtbo` built by
  `install-tca8418` is removed from `/boot/firmware/overlays/`; do not merge
  it into the QRB2210 DTB.
- Real acceptance needs hardware: flash, then check the serial console,
  network, SSH (host keys regenerated on first boot), App Lab and
  `unoq-product-info`; for CardputerZeroQ also check the hub, keyboard,
  panel and audio after activating the DT overlay.

## Safety

- Ask before deleting `cache/` (2.8 GB re-download) or running
  `--clean-all`.
- Do not commit anything from `work/`, `cache/` or `dist/`.
- Do not run `stages/25-cardputerzeroq/build-in-chroot.sh` directly on the
  host or outside the image chroot; `run.sh` copies and runs it inside the
  mounted rootfs.
- Redistributing Arduino firmware, kernel binaries or the Arduino name may be
  subject to licenses and trademarks. Do not add publishing to public
  releases without the user's decision.
