# Reader fixtures

Images and expected trees for `src/reader_tests.rs`, which runs LamBoot's wrapper
around each filesystem reader against real volumes. Every image is zstd
compressed. Beside each is a `.tsv` listing the tree it must show: type (`d`
directory, `f` file, `l` symlink, `o` device, FIFO or socket), path, size (`-`
where a file's hash covers it), and SHA-256 (files) or target (symlinks).

The expectation never comes from the reader under test. Where it comes from
depends on the format.

| Fixture | Source of the expectation | Script |
|---|---|---|
| `erofs-lz4hc`, `squash-gzip`, `squash-zstd`, `iso9660-rr` | The source tree the image was built from. | `regenerate.sh` |
| `cramfs`, `udf102`, `udf201`, `udf-bridge` | `7z` extraction of the image, a separate implementation. | `oracle-manifests.sh` |
| `udf201-bs512` | Only routed, never mounted: no manifest, since the published lamfold-udf reads 2048-byte blocks only. The kernel wrote it. | `oracle-manifests.sh` |
| `romfs` | The input the lamfold test says `genromfs` was given (7z can't read romfs). | `oracle-manifests.sh` |
| `btrfs-*` | lambutter's build script, which hashes the tree it writes into each image. | `vendor-lambutter.sh` |
| `btrfs-large_multichunk`, `btrfs-large_cut` | The source tree the script writes, hashed before `mkfs.btrfs -r` sees it. The first image is a 32 MiB file over five data chunks; the second is the same image cut to the 128 MiB its partition had, so the file's tail lies outside it. | `build-btrfs-large.sh` |
| `xfs-v5_*` (clean) and `xfs-v4_legacy` | The recipe lamxfs stages its trees from, rebuilt in Python and checked against lamxfs's `MANIFEST`. | `vendor-lamxfs.sh` |
| `xfs-v5_dirty_*` | Linux's own listing after replaying a copy of the image's log. | `vendor-lamxfs.sh` |
| `exfat-fix`, `exfat-names` | What the Linux exFAT driver shows when each image is mounted read-only, checked against the sums lamexfat recorded. | `vendor-lamexfat.sh` |
| `zfs-*` | The file hashes OpenZFS reported when lamzfs mounted each pool, plus the link and empty directories from lamzfs's staging scripts. | `vendor-lamzfs.sh` |
| `fat-frag` | The tree `fat-frag.sh` writes into the image, hashed before it goes in, and read back with mtools for FRAG.BIN. | `fat-frag.sh` |
| `lvm-ext4`, `lvm-btrfs`, `lvm-fat` | The source tree the script writes into a logical volume, checked against what the Linux driver lists when it mounts it. | `vendor-lvm.sh` |

The `xfs-*_reject`, `xfs-v4_dirty_log` and `btrfs-f15_fscrypt_markers` images
are ones a reader must decline or partly decline. The `refuse-*` EROFS images
keep the names they had when the reader declined their features; it reads them.
`btrfs-large_cut` is one a reader must mount but fail to read past the cut, with an error and never zeros.
`oracle-manifests.sh` and the `vendor-*` scripts copy from sibling checkouts of
the reader crates (`~/lamfold`, `~/lambutter`, `~/lamxfs`, `~/lamexfat`, `~/lamzfs` by default), so
regenerating needs those repositories next to this one.
