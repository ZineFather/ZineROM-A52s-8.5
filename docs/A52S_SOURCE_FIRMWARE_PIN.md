# ZineROM 8.5 — Galaxy A52s Source Firmware Pin

## Target and donor

- Target: Galaxy A52s 5G, `a52sxq` / `SM-A528B`.
- Donor: Galaxy S26 Ultra, `SM-S948B`, CSC `EUX`.
- Firmware build: Android 16, One UI 8.5, binary 4.
- Pinned Samsung FUS version, in AP/CSC/CP/BL order:

  ```text
  S948BXXS4AZHL/S948BOXM4AZHL/S948BXXS4AZHL/S948BXXS4AZHL
  ```

The AP, CSC, Android/One UI version, binary, build date, security patch level and child-package filenames are listed on the [SamFw firmware record](https://samfw.com/firmware/SM-S948B/EUX/S948BXXS4AZHL). Its CP package is named `CP_S948BXXS4AZHL_CP36080667_...tar.md5.zip`; Samsung's Smart FUS endpoint nevertheless expects the PDA value `S948BXXS4AZHL` for the CP component. Pinning `CP36080667` is rejected with status `S01`. The tuple validator still accepts a legacy `CP`-prefixed identifier for older pins, but the S26U pin must use the four identical PDA values.

The build downloads firmware with `scripts/utils/fuslib.py`, a minimal Smart FUS client. Smart FUS authenticates the server nonce instead of a device identity, so the repository needs no IMEI or serial number. The client reads the encrypted ZIP directory over HTTP Range requests and extracts only the members the build consumes: AP for the donor, AP and BL for the target. CP, CSC, HOME_CSC and USERDATA are not downloaded.

## Target firmware pin

- Target firmware is pinned in AP/CSC/CP/BL order:
  `A528BXXSBGYI3/A528BOXMBGYI3/A528BXXSBGYI3/A528BXXSBGYI3`.
- CSC is `BTU`; the download uses model `SM-A528B` and CSC `BTU` with the pinned tuple, and stores no device IMEI or serial number.
- This is an Android 14 target firmware for the A52s, matching `TARGET_PLATFORM_SDK_VERSION=34` in `target/a52sxq/config.sh`.

## Configuration invariants

- `SOURCE_PLATFORM_SDK_VERSION=36` denotes Android 16's SDK/API level.
- `SOURCE_PRODUCT_SHIPPING_API_LEVEL=36` reflects the donor's initial shipping release.
- `SOURCE_BOARD_API_LEVEL=202504` is date-formatted and is not the SDK level. Android documents `ro.board.api_level` separately from the platform SDK in its [API flags documentation](https://source.android.com/docs/core/architecture/api-flags). Confirm the exact donor property against the extracted image before publishing a flashable release.
- The A52s config generator rejects a different donor tuple or changed Android major SDK so a later FUS update cannot silently switch the port to another base.
- The shared tuple validator accepts a model-prefixed CP version or a legacy `CP`-prefixed modem build identifier. It rejects wrong-model AP/CSC/BL components and malformed tuples.

Run the no-download regression checks with:

```bash
bash scripts/tests/firmware_version_test.sh
```

## Build and release caveats

The donor firmware archive is 24.18 GB and the target A52s package is additional. The workflow does not create a loop-mounted build volume; the standard hosted runner exposes a 72 GB root disk and no separate `/mnt` disk. The workflow requires at least 40 GiB free before downloading, deletes each AP/BL tar as soon as its partitions are unpacked, and deletes the extracted firmware tree before writing the target-files image. This keeps the peak within the available disk on the tested runner, but the first complete build remains the verification gate for that estimate.

The build workflow uploads exactly one flashable ZIP as an Actions artifact. This repository is public, so Actions artifact storage is free; if visibility is changed to private, the plan's artifact quota must fit a multi-GB ZIP. GitHub release assets are capped at 2 GiB per file; when the ZIP is larger, the release workflow attaches the SHA256 and links the single Actions artifact instead of splitting the ZIP.

GitHub requires a `workflow_dispatch` file to exist on the repository's default branch before the manual action appears; `zinerom-8.5-a52s` is the default branch for this reason.

A source record and static validation do not prove a ROM compiles or boots. A successful fresh `Build ZineROM 8.5 (Galaxy A52s)` Actions run and an on-device boot to the animation remain required verification gates.
