# Vendored wimlib

- Upstream: https://wimlib.net, release 1.14.5 (`https://wimlib.net/downloads/wimlib-1.14.5.tar.gz`,
  SHA-256 `84221a3abd5b91228f15f8e6065c335a336237b5738197b75bf419eea561a194`).
- Licence: GPL v3 or later (`COPYING.GPLv3`); libwim alone is also offered under LGPL v2.1 or later
  (`COPYING.LGPL`) when no third-party licence prohibits it (`COPYING`). MacRufus links it with NTFS-3G and
  distributes it as part of a GPL v3 program, so it is used under the GPL v3 or later.

## What is here

| Path | Origin |
|---|---|
| `src/*.c` | upstream `src/`, without `win32_*.c` (Windows-only) |
| `include/wimlib.h` | upstream `include/wimlib.h` |
| `internal/wimlib/*.h`, `internal/wimlib_tchar.h` | upstream `include/wimlib/`, `include/wimlib_tchar.h` |
| `COPYING*` | upstream |
| `config.h` | hand-written: the values upstream's `./configure` gives on macOS (arm64 and x86_64 alike), plus `WITH_NTFS_3G` |
| `glue/macrufus_registry.c`, `include/macrufus_wimlib.h` | MacRufus: a C entry to wimlib's read-only registry hive parser (`src/registry.c`), used by the tests to check hives written by `RufusCore/RegistryHive.swift` |
| `glue/macrufus_wim_source.c` | MacRufus: the resolver hook for WIM files inside an ISO (see below) |

The upstream files are unchanged except `src/ntfs-3g_apply.c` (marked `MacRufus`): the NTFS-3G backend also applies
extended attributes (`ntfs_set_ntfs_ea()`), which upstream only does on Windows. Windows images carry EAs on
system files, and Rufus applies them through the Windows backend. It also compresses each file as its
`FILE_ATTRIBUTE_COMPRESSED` says, as DISM and the Windows backend do; upstream leaves that to libntfs-3g, which
compresses the files created in compressed directories only. And it keeps the root directory hidden and system, as
ntfs.sys does when the Windows backend sets the root's attributes. `src/update_image.c` (marked `MacRufus`): a file
that `wimlib_update_image()` adds in place of an existing one takes the replaced file's security descriptor and
attributes when the UNIX capture gives it none, as Rufus' Windows build keeps them for the SYSTEM hive it extracts
with its ACLs and adds back to boot.wim. The NTFS-3G backend (`src/ntfs-3g_*.c`) is built against `Sources/CNTFS3G`,
so `WIMLIB_EXTRACT_FLAG_NTFS` applies an image directly to an unmounted NTFS partition (`/dev/rdisk*`) through
that copy's raw device I/O.

`src/file_io.c`, `internal/wimlib/file_io.h` and `src/wim.c` are also patched (marked `MacRufus`), in place of
Rufus' own wimlib patch (`src/wimlib/wim.c` `open_iso_wim_file()`, `file_io.c`): Rufus opens a WIM inside an ISO as
`"image|path"` and reads it through libcdio. Here `open_wim_file()` first asks a resolver registered with
`mr_wim_set_resolver()` (`RufusCore/WimLib.swift` reads the ISO with libcdio), and a `struct filedes` can carry such
a virtual source (`vsrc`) that `full_read()`, `full_pread()`, `filedes_seek()` and `filedes_close()` use. Such a WIM
is read-only, as in Rufus. FUSE mounting is not built (`wimlib_mount_image()` returns
`WIMLIB_ERR_UNSUPPORTED`).

## Build settings (Package.swift)

`-std=gnu99` as upstream's Makefile (its `STATIC_ASSERT` is not a constant expression in C17), and
`-fno-modules`: with Clang modules the Mach `thread_create()` becomes visible next to wimlib's own.
