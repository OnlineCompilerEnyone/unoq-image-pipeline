# 28-devcfg — CardputerQ SE0 (QUP0) SPI devcfg

CardputerQ connects the M5IO-HUB to the QRB2210 **SE0 (QUP0)** serial engine
in SPI mode. The stock Arduino UNO Q `devcfg` configures SE0 as I2C before
Linux boots; the Linux `geni_spi` driver then aborts with:

```
geni_spi 4a80000.spi: Invalid proto 3
geni_spi 4a80000.spi: probe with driver geni_spi failed with error -22
```

Without the SPI devcfg, `m5io-hub-*` never probes and the product shows no
backlight, no TCA8418 keyboard and no M5IO GPIO (which also makes
`cpq-audio-gpio.service` fail with "MIC_EN line not found").

## Payload

- Asset: [`files/devcfg_SPI.mbn`](files/devcfg_SPI.mbn), 48,920 bytes
- SHA256: `1fc502a99c7478f74b53496f3efe6bd6a50f0951bde670c741e1df9bb5b85c5d`
- Origin: Arduino's `devcfg_SPI.mbn` from the attachment in
  [arduino/arduino-deb-images#16](https://github.com/arduino/arduino-deb-images/issues/16)
  (Arduino support confirmed the SE0 protocol is set by devcfg and supplied
  the SPI variant for `devcfg_a`/`devcfg_b`).
- Stock UNO Q `flash/devcfg.mbn` (I2C) is **not** overwritten. It remains in
  `flash/` for reference and for the stock boot path.

## What the stage does

1. Copies the pinned asset to `flash/devcfg_SPI.mbn`.
2. Rewrites only the `filename` attribute of the `devcfg_a` and `devcfg_b`
   entries in every `flash/rawprogram*.xml` that programs them (the current
   upstream image ships `rawprogram0.xml`; older images also ship
   `rawprogram0.nouser.xml`, which is patched when present).
3. Leaves every other flash file, XML attribute, partition offset and
   `devcfg.mbn` byte untouched.

`apply-devcfg.py` contains the XML edit and verifier logic; `verify` mode is
used by `tests/verify-devcfg.sh`. Re-running the stage is idempotent.

## Why not kernel/U-Boot patches?

The QUP firmware and devcfg are vendor-signed; the kernel cannot reprogram
SE0 at runtime. Replacing only the `devcfg_a`/`devcfg_b` programming payload
is the supported fix and keeps U-Boot `boot.img`, `qupfw`, the partition
layout, the stock DTB and the stock systemd-boot entries unchanged.

## Verification

After flashing an image built with this stage, the device should show:

```sh
dmesg | grep -E 'geni_spi|m5io|tca8418|backlight'
lsmod | grep -E 'm5io|tca8418|panel_elida'
ls /sys/class/backlight/4a80000.spi:spidev@0:backlight
systemctl status cpq-audio-gpio.service
```

`geni_spi 4a80000.spi` should probe successfully, `m5io-hub-core` and
`m5io-hub-backlight` should load, and the backlight/keyboard should work. A
device that still reports `Invalid proto 3` was booted with the stock devcfg
(for example an older image or a partial flash that did not update
`devcfg_a`/`devcfg_b`).

## License / provenance note

The payload is Arduino firmware redistributed for this product image. Review
the upstream licenses and trademarks before publishing artifacts publicly
(see the repository safety note).
