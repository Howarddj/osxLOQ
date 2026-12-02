# Partition Manager (PartMgr.efi)

A GParted-style partition editor that runs from the OpenCore picker; it also resizes FAT32 and ext2/3/4 partitions with
their file systems. Source, tests and releases:
**[Howarddj/opencore-partmgr](https://github.com/Howarddj/opencore-partmgr)**.

This folder pins the release the kit uses (`fetch-partmgr.sh`: version + SHA-256). `install-into-efi.sh` downloads it,
copies it to `EFI/OC/Tools/`, and `update_config.py` adds the Misc → Tools entry (`RealPath` + `TextMode`).
`--no-partmgr`, or unticking it in osxLOQ Setup, leaves it out. `apps/build-apps.sh` bundles it into osxLOQ Setup,
so installing from the app needs no download.

To move to a new release: change `VERSION` and `SHA256` in `fetch-partmgr.sh` (the release's `SHA256SUMS` has it).
