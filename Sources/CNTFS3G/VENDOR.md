# Vendored NTFS-3G

- Upstream: https://github.com/tuxera/ntfs-3g, release tag `2026.11.30`
  (commit `76c5f3de5103c50889c7ad1709bb423139489eba`, verified with `git get-tar-commit-id` on the release
  tarball; tarball SHA-256 `3a86ffaac5a10aa7f432de43b30be25777c233ec3108d1b2787ca004f7a467d3`).
- Licenses: libntfs-3g LGPLv2+ (`COPYING.LIB`), ntfsprogs GPLv2+ (`COPYING`).

## What is here

| Path | Origin |
|---|---|
| `libntfs-3g/*.c` | upstream `libntfs-3g/`, without `unix_io.c` and `win32_io.c` |
| `internal/ntfs-3g/*.h` | upstream `include/ntfs-3g/` |
| `ntfsprogs/` | upstream `mkntfs.c`, `utils.[ch]`, `sd.[ch]`, `attrdef.[ch]`, `boot.[ch]` |
| `config.h` | hand-written (Darwin values of upstream's configure) |
| `glue/rawdev_io.c` | MacRufus: replaces `unix_io.c` (sector-aligned I/O on `/dev/rdisk*`) |
| `glue/macrufus_ntfs.c`, `include/macrufus_ntfs.h` | MacRufus: C API used by the helper |

## Local changes (all under `#ifdef MACRUFUS`)

- `ntfsprogs/mkntfs.c`: `main()` becomes `mkntfs_main()`; it does not replace the caller's log handler and it
  resets getopt and its global state so it can run more than once per process.
- `ntfsprogs/mkntfs.c`: `add_attr_vol_info()` also sets `$Volume` flag 0x0080 (8.3 name creation disabled), like
  Windows' format. With it, Windows itself creates names in the POSIX namespace, as ntfs-3g does.
- `libntfs-3g/attrib.c`, `volume.c`, `internal/ntfs-3g/attrib.h`, `volume.h`: a read-write mount keeps the cluster
  bitmap (`$Bitmap`'s data, `vol->lcnbmp_na`) in memory and writes what changed back at `ntfs_umount()`. Every
  `ntfs_cluster_alloc()` read and wrote back a block of it, two device I/Os per 64 KiB append of a file; the
  allocations stay the same. The new `ntfs_volume` fields are last, as wimlib includes the headers without `MACRUFUS`.
- `libntfs-3g/compress.c`: `read_clusters()` honours its offset in the first run (as `write_clusters()` does);
  without it, closing a compressed file whose last block lies inside a longer run compressed the wrong clusters.
- ntfs.sys' way of writing files, for the volumes the glue mounts read-write (`vol->ntfssys`, a new last field of
  `ntfs_volume`; wimlib's own mounts keep upstream's behaviour). Each was measured by replaying the same calls through
  ntfs.sys in WinPE and comparing the volumes:
  - `security.c`: `ntfs_macrufus_securid()` looks a descriptor up in `$Secure` (adding it as upstream adds any), so new
    files get `$STANDARD_INFORMATION` v3 with a security_id instead of a `$SECURITY_DESCRIPTOR` of their own; the
    descriptors (an elevated administrator's, with the machine SID `mr_ntfs_set_machine_sid()` sets, one per Mac)
    are in the glue (`mr_sd_init`).
  - `dir.c` (`ntfs_delete()`): a directory's name going (rename, delete) also drops the inode cache entries at or
    below its path in any case, compared with the volume's `$UpCase`: entries cached under another case of the path
    survived the byte-wise invalidation and led a later create to the moved file.
  - `dir.c` (`__ntfs_create()`): FILE_ATTRIBUTE_NOT_CONTENT_INDEXED is inherited from the parent, the archive bit is
    set on files only, a new directory's standard information carries the I30 bit, and the file name in the record
    has the attributes the file is created with. `inode.c`: the sizes of that file name stay 0; a change to a
    directory drops the I30 bit and sets the access time with the modification time; times are taken at the last
    15.625 ms clock tick (`ntfs_macrufus_now()`, as ntfs.sys reads the system time), so a file written within one
    tick keeps four equal times.
  - `attrib.c`: an attribute made non-resident gets a new instance; an index root grows while it fits in the record
    (no 120-byte margin, `ntfs_macrufus_ir_value_resize()`); a shrunk attribute leaves zeros after the record's end;
    a resident value that would leave less than 8 free bytes in the record goes non-resident.
  - `index.c`: a full index root is pushed down by deleting it, adding the allocation and bitmap and adding it again
    (never an attribute list); a full index block is split at the entry that spans half its allocated size; an index
    allocation grows by zeroed blocks, one at a time up to 8, then by a third (a power of two).
  - `mft.c`: new files get the lowest free record from 24 on (freed ones are reused); a new record's end marker has
    ntfs.sys' second half (0x11477982); a grown `$MFT` takes all of its allocation into its data (zeroed records);
    a record or index block written again in the same mount keeps its update sequence number
    (`ntfs_macrufus_rewrite()`, also called from `index.c`). `volume.c`: `$MFT`'s times and security id are loaded at
    mount, so that growing it does not write them back as zeros (this one for every mount).
  - `lcnalloc.c`: next-fit cluster allocation from where the last one ended, skipping ntfs.sys' MFT zone; a run that
    does not fit at that point goes whole to the next free run that holds it, and the next allocation starts at the
    old point again.
