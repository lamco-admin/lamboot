# ext4 superblock-claim fixtures

Two 4096-byte images, each a superblock and nothing else, that made
`ext4-view` 1.0.0 request tens of gigabytes inside `Ext4::load`. They are the
minimized shapes of the 3,621 inputs the `ext4_load` fuzz campaign saved as
out-of-memory artifacts (3,514 of the group-count shape, 107 of the block-size
shape). `tests/ext4_claims_pure.rs` loads both through the gate and an
allocator that aborts on any request over 128 MiB.

Both set magic `0xef53`, the required `FILE_TYPE_IN_DIR_ENTRY` incompat
feature (`0x2`), 8192 inodes and inodes per group, and a 256-byte inode size.
Only these fields differ:

| File                    | `s_log_block_size` | `s_blocks_count` | `s_first_data_block` | `s_blocks_per_group` | Allocation it triggers                                  |
|-------------------------|--------------------|------------------|----------------------|----------------------|---------------------------------------------------------|
| `huge-group-count.bin`  | 0 (1 KiB)          | 0xffffffff       | 1                    | 1                    | group descriptor `Vec`, 4,294,967,294 groups x 16 bytes |
| `huge-block-size.bin`   | 18 (256 MiB)       | 1024             | 0                    | 8192                 | block cache, nine blocks of 256 MiB                     |

The same files live in `fuzz/regression/ext4_load/`, which `seed-corpus.sh`
copies into the target's corpus.
