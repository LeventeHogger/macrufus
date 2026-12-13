# CExt2fs

`ext2fs/` is Rufus 4.16's `src/ext2fs` (tag `v4.16`, commit `bed2c33669048a432c7135441d8cbcae72fd315f` of
github.com/pbatard/rufus), itself a subset of e2fsprogs' lib/ext2fs. Licence: GNU LGPL v2 (`ext2fs/LICENSE.txt`).

Local changes:

| File | Change |
|---|---|
| `ext2fs/nt_io.c`, `ext2fs/config.h` | Not copied (Windows NT I/O manager, MSVC config). |
| `config.h` | New, for Darwin. |
| `glue/posix_io.c` | New I/O manager for raw disk nodes (`/dev/rdiskNsM`) with sector-aligned bounce I/O; `uprintf`, `ext2fs_get_device_size2`, `ext2fs_check_if_mounted` (from nt_io.c's role). |
| `glue/format_ext.c` | Port of Rufus' `src/format_ext.c` (GPLv3): `FormatExtFs()` → `mr_ext_format()`, `GetExtFsLabel()` → `mr_ext_label()`, `error_message()`. |
| `glue/ext_writer.c` | New: small file writer (mkdir, create/write, read, times, unlink, rename). |
| `ext2fs/rbtree.h` | `#define rb_node ext2fs_rb_node` on Apple (clashes with Darwin's `<sys/rbtree.h>`). |
