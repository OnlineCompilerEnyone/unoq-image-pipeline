# AGENTS.md

Guidance for coding agents working in this repository. Read `README.md` for
user-facing docs and `docs/design.md` for invariants and the stage contract.

## What this repo does

It derives a product image from Arduino's official UNO Q Debian image. It
does not build a distro. The pipeline downloads the pinned upstream
`tar.zst`, mounts the ext4 rootfs (`disk-sdcard.img2`), customizes it in an
arm64 chroot, cleans it, and repacks it in the upstream tar layout.

The boot chain (ABL, U-Boot, firehose, QDL XML), partition layout, kernel and
DTB are vendor-owned and must stay untouched.

## Layout

- `build.sh`: orchestrator. Sources `config/build.conf` with `set -a`, then
  runs every `stages/<NN-name>/run.sh` in sorted order as a subprocess.
- `config/build.conf`: bash-sourced config (upstream pin, product name, zstd
  level). Must stay valid shell.
- `lib/common.sh`: `log`, `warn`, `die`, `require_cmd`, `source_state`,
  `as_root`. Sourced, not executed.
- `lib/parse_release.py`: selects one release from upstream `info.json` and
  prints `KEY=value` lines for `eval`.
- `stages/00-fetch` → `10-extract` → `20-customize` → `30-clean` →
  `40-repack` → `50-publish`.
- `stages/20-customize/{packages.list,files/,post-install.sh}`: the only
  places product customization should go.
- `tests/`: `lint.sh` (static), `verify-image.sh` (artifact checks),
  `size-report.sh` (needs root).
- `work/`, `cache/`, `dist/`: git-ignored build state, upstream cache and
  output.

## Commands

```bash
./tests/lint.sh          # bash -n, py_compile, shellcheck -S error, exec bits
./build.sh --list        # list stages
./build.sh --plan        # resolve the pinned release over the network, no download
./build.sh               # full build: ~30 GiB free, sudo, arm64 binfmt
./build.sh --only 30-clean
./build.sh --from 40-repack
./tests/verify-image.sh  # after a build
```

`make lint|plan|build|verify|clean|clean-all` wraps the same commands.

Run `./tests/lint.sh` after every change. Install `shellcheck` if it is
missing; CI runs it. A full build downloads 2.8 GB, unpacks about 10 GB and
needs sudo for loop mounts, so do not start one unless the user asks.
`--plan` needs network access only.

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
   set is vendor-tested; install only what is listed.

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
  state files exist.
- Stages that mount must register a `trap cleanup EXIT` that unmounts in
  reverse order and restores anything they replaced (see `20-customize`:
  `resolv.conf`, `policy-rc.d`). A failed build must not leave mounts behind.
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
  Ubuntu 26.04 runner (manual dispatch or push to `test/full-build`). It uses
  `ZSTD_LEVEL=12`, caches `cache/` keyed by `hashFiles('config/build.conf')`,
  and uploads `dist/` as the `unoq-image` artifact (`compression-level: 0`)
  plus `size-report`.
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
- Real acceptance needs hardware: flash, then check the serial console,
  network, SSH (host keys regenerated on first boot), App Lab and
  `unoq-product-info`.

## Safety

- Ask before deleting `cache/` (2.8 GB re-download) or running
  `--clean-all`.
- Do not commit anything from `work/`, `cache/` or `dist/`.
- Redistributing Arduino firmware, kernel binaries or the Arduino name may be
  subject to licenses and trademarks. Do not add publishing to public
  releases without the user's decision.
