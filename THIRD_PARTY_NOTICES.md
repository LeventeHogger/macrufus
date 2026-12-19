# Third-party notices

This page lists the third-party components that MacRufus includes, vendors or bundles, with their licenses.

MacRufus is a port of [Rufus](https://rufus.ie). It is distributed under the GNU General Public License, version 3
(see [LICENSE](LICENSE)). Each component below keeps its own license. The full texts of the GPL v2, LGPL v2 and
wimlib licenses are in two places:

- in the source tree, at the paths given below,
- in the app bundle, under `Contents/Resources/licenses/`.

Rufus 4.16 is tag `v4.16`, commit `bed2c33669048a432c7135441d8cbcae72fd315f` of
<https://github.com/pbatard/rufus>. Below, "Rufus' copy" means the file or directory of that name in the Rufus
source tree. MacRufus vendors it with minimal, marked changes.

## Rufus

| | |
|---|---|
| Upstream | <https://github.com/pbatard/rufus>, Rufus 4.16 |
| Copyright | © 2011-2026 Pete Batard and the Rufus contributors |
| License | GPL v3 or later |

MacRufus' Swift code is a port of the Rufus 4.16 sources (`src/*.c`) and of the fixes made to them after that
release, up to commit `067e3d382aac96a122e6d7890faea751a982d010`. These files are taken from Rufus unchanged:

| Path | Rufus source |
|---|---|
| `Resources/loc/rufus.loc`, `gplv3.txt`, `copyrights.txt` | `res/loc/`: translations, licence and credits shown in the About dialog |
| `Resources/setup_x64.exe`, `setup_arm64.exe` | `res/setup/`: the Windows 11 setup wrapper |
| `Resources/uefi-ntfs.img` | `res/uefi/uefi-ntfs.img` (see UEFI:NTFS below) |
| `Resources/dbx/` | `res/dbx/` (see UEFI revocation lists below) |
| `Resources/md5/` | `res/md5/` (see uefi-md5sum below) |
| `Resources/mbr/` | `res/mbr/`: the protective-MBR message (`msg.txt`) |
| `Resources/icon/`, `Resources/icons/rufus-*.png` | `res/icons/`: the Rufus logo, public domain, courtesy of PC Unleashed (`Resources/icons/LICENSE-icons.txt`) |
| `Resources/autorun.ico` | The Rufus icon, which Rufus writes next to `autorun.inf` on the target drive |

## Fido

| | |
|---|---|
| Upstream | <https://github.com/pbatard/Fido>, Fido 1.72 (`Fido.ps1`) |
| Copyright | © 2019-2026 Pete Batard |
| License | GPL v3 or later |

The ISO download (`Sources/RufusCore/Fido.swift`, `Sources/MacRufus/FidoDownload.swift`) is a Swift port of Fido,
the PowerShell script that Rufus runs for the download. The port covers Fido's Windows and UEFI Shell lists, its
requests to Microsoft's download API, and its dialog.

No file of Fido is included. Like Rufus, MacRufus downloads the `Fido.ps1.lzma` that `Fido.ver` names, once per
session, and checks its signature. It then takes the Windows list, IDs and request URLs from the script
(`Sources/RufusCore/FidoScript.swift`). If that fails, it uses the data of Fido 1.72.

## Toolbar icons (Axialis)

`Resources/icons/{hash,info,lang,log,save,settings}-*.png`, from Rufus' `res/icons/`: Axialis Fluent Pro 2018
Icon Set, <https://www.axialis.com>. Licensed under
[CC BY-ND 4.0](https://creativecommons.org/licenses/by-nd/4.0/) when used as native resolution bitmaps
(`Resources/icons/LICENSE-icons.txt`).

MacRufus uses the icons as Rufus does:

- the unmodified 16-pixel and 32-pixel bitmaps, the latter for Retina displays,
- recolored at run time in the dark theme, like Rufus' `ChangeIconColor()`.

## Vendored C libraries

| Component | Path | Upstream and version | License |
|---|---|---|---|
| Bled (decompression, derived from BusyBox) | `Sources/CBled` | Rufus' copy of `src/bled`, with local fixes marked `MacRufus fix` in the source; <https://github.com/pbatard/bled>, <https://www.busybox.net> | GPL v2 or later (`LICENSE`) |
| ↳ zstd decoder | `Sources/CBled/zstd_*`, `fse*`, `huf*`, `xxhash*` | Zstandard, © Meta Platforms, Inc., <https://github.com/facebook/zstd> | BSD or GPL v2 (used under GPL v2) |
| ↳ XZ Embedded | `Sources/CBled/xz*` | Lasse Collin, Igor Pavlov, <https://tukaani.org/xz/embedded.html> | Public domain |
| libcdio (ISO 9660, Joliet, Rock Ridge, UDF) | `Sources/CCdio` | Rufus' copy of `src/libcdio` (libcdio 2.4.1 with Rufus' changes); <https://www.gnu.org/software/libcdio> | GPL v3 or later |
| ↳ libfat (private copy for the ISO scanner) | `Sources/CCdio/libfat` | Rufus' copy of `src/syslinux/libfat`; Syslinux, <https://www.syslinux.org> | GPL v2 or later |
| wimlib (WIM read, apply, split and update) | `Sources/CWimlib` | <https://wimlib.net>, release 1.14.5, source <https://wimlib.net/downloads/wimlib-1.14.5.tar.gz>, modified to apply extended attributes with NTFS-3G, to keep a replaced file's security descriptor and to read a WIM inside an ISO image (`Sources/CWimlib/VENDOR.md`); © Eric Biggers and the wimlib contributors | GPL v3 or later (`COPYING.GPLv3`; libwim alternatively LGPL v2.1 or later, `COPYING.LGPL`; terms in `COPYING`), used under the GPL v3 as it is linked with NTFS-3G |
| NTFS-3G (libntfs-3g, mkntfs) | `Sources/CNTFS3G` | <https://github.com/tuxera/ntfs-3g>, release `2026.11.30`, commit `76c5f3de5103c50889c7ad1709bb423139489eba`, modified to create, allocate and index files as ntfs.sys does (`Sources/CNTFS3G/VENDOR.md`) | libntfs-3g LGPL v2 or later (`COPYING.LIB`), mkntfs GPL v2 or later (`COPYING`) |
| ext2fs (e2fsprogs subset) | `Sources/CExt2fs` | Rufus' copy of `src/ext2fs`, from e2fsprogs' `lib/ext2fs`, <https://e2fsprogs.sourceforge.net> (`Sources/CExt2fs/VENDOR.md`) | LGPL v2 (`ext2fs/LICENSE.txt`); the `format_ext.c` port is GPL v3 |
| ms-sys (MBR and boot sector writers) | `Sources/CMsSys` | Rufus' copy of `src/ms-sys`; Henrik Carlqvist, <https://ms-sys.sourceforge.io> | GPL v2 or later (`COPYING`) |
| Syslinux installer (libfat, libinstaller) | `Sources/CSyslinux` | Rufus' copy of `src/syslinux`; H. Peter Anvin et al., <https://www.syslinux.org> | GPL v2 or later (`COPYING`) |

## Boot files

These files are taken unchanged from Rufus 4.16 `res/`. Each directory has a `readme.txt` that describes how
Rufus produced the files.

| Component | Path | Upstream and version | License |
|---|---|---|---|
| Syslinux | `Resources/syslinux` | `ldlinux.sys`/`.bss` 4.07 and 6.04-pre1, `mboot.c32` 4.07; <https://www.syslinux.org> | GPL v2 or later |
| GRUB 2 | `Resources/grub2` | `boot.img`, `core.img` built from GRUB 2.16; <https://www.gnu.org/software/grub> | GPL v3 or later |
| Grub4DOS | `Resources/grub` | `grldr.mbr` from release 0.4.6a (2024-02-26); <https://github.com/chenall/grub4dos> | GPL v2 or later |
| FreeDOS | `Resources/freedos` | Kernel, FreeCOM, DISPLAY, KEYB, MODE and keyboard/codepage files from FreeDOS 1.4; <https://www.freedos.org> | GPL v2 or later |
| UEFI:NTFS | `Resources/uefi-ntfs.img` | UEFI:NTFS bootloader 2.8 (<https://github.com/pbatard/uefi-ntfs>), NTFS drivers from <https://github.com/pbatard/ntfs-3g> 1.9, exFAT and ARM/RISC NTFS drivers from EfiFs 1.12 (<https://github.com/pbatard/efifs>) | GPL v2; EfiFs drivers GPL v3 |
| uefi-md5sum | `Resources/md5` | <https://github.com/pbatard/uefi-md5sum> | GPL v2 |
| UEFI revocation lists (DBX) | `Resources/dbx` | Microsoft, <https://github.com/microsoft/secureboot_objects> (`PostSignedObjects`) | BSD-2-Clause-Patent (below) |

Two source files hold data that Windows' formatter writes (Microsoft):

- `Sources/RufusCore/FormatExBootCode.swift`: the boot code for FAT, FAT32 and exFAT boot sectors, and the exFAT
  up-case table from Microsoft's exFAT specification.
- `Sources/RufusCore/FormatExNTFSData.swift`: the NTFS boot code, `$AttrDef` and `$UpCase` (as runs).

They are included so that the volumes MacRufus formats match Windows' byte for byte. ms-sys carries the same kind
of boot code.

When an image needs them, the app downloads other GRUB 2, Syslinux and Grub4DOS versions from
<https://rufus.ie/files/> at run time. These files carry the same licenses as the corresponding entries above.

## Windows font metrics

`Sources/RufusCore/UIRulesFontMetricsData.swift` is generated by `scripts/gen-win-font-metrics.py`. It holds
**only text metrics** of the Windows UI fonts that Rufus' dialogs use: Segoe UI, Segoe UI Bold, Semibold and
Symbol, Tahoma, Courier New and MS Sans Serif.

- The metrics are per-character advance widths in pixels, and ascent and descent values, at the sizes Rufus uses.
- They make the layout match Rufus on Windows.
- No font files, glyph outlines or other font data are included in the repository or the app. The fonts themselves
  are not redistributed.
- The app draws text with macOS fonts.

## Windows locale code pages (Wine)

`Sources/RufusCore/LocaleCodePageData.swift` is generated by `scripts/gen-locale-codepages.py` from Wine's
`share/wine/nls/locale.nls` (Wine 11.0, <https://www.winehq.org/>, LGPL-2.1-or-later). It holds **only** the OEM
and ANSI code page numbers of each Windows locale name, which are the values Windows reports for them. No Wine code
is included.

## BSD-2-Clause-Patent (UEFI revocation lists)

```
Secure Boot Objects

Copyright (C) Microsoft Corporation. All rights reserved.

SPDX-License-Identifier: BSD-2-Clause-Patent

Redistribution and use in source and binary forms, with or without modification, are permitted provided that the
following conditions are met:

1. Redistributions of source code must retain the above copyright notice, this list of conditions and the following
   disclaimer.

2. Redistributions in binary form must reproduce the above copyright notice, this list of conditions and the following
   disclaimer in the documentation and/or other materials provided with the distribution.

Subject to the terms and conditions of this license, each copyright holder and contributor hereby grants to those
receiving rights under this license a perpetual, worldwide, non-exclusive, no-charge, royalty-free, irrevocable
(except for failure to satisfy the conditions of this license) patent license to make, have made, use, offer to sell,
sell, import, and otherwise transfer this software, where such license applies only to those patent claims, already
acquired or hereafter acquired, licensable by such copyright holder or contributor that are necessarily infringed by:

(a) their Contribution(s) (the licensed copyrights of copyright holders and non-copyrightable additions of
    contributors, in source or binary form) alone; or

(b) combination of their Contribution(s) with the work of authorship to which such Contribution(s) was added by such
    copyright holder or contributor, if, at the time the Contribution is added, such addition causes such combination
    to be necessarily infringed. The patent license shall not apply to any other combinations which include the
    Contribution.

Except as expressly stated above, no rights or licenses from any copyright holder or contributor is granted under this
license, whether expressly, by implication, estoppel or otherwise.

DISCLAIMER

THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS" AND ANY EXPRESS OR IMPLIED WARRANTIES,
INCLUDING, BUT NOT LIMITED TO, THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE ARE
DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT HOLDERS OR CONTRIBUTORS BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL,
SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR
SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON ANY THEORY OF LIABILITY,
WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE OF
THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
```
