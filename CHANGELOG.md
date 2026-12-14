# Changelog

All notable changes to MacRufus are listed here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

A version names the Rufus release it is based on, then the MacRufus release of that port: 4.16-1 is the first
MacRufus release based on Rufus 4.16. The first release used its own numbering, 1.0.0.

## [4.16-1] - 2026-12-14

Based on Rufus 4.16 (build 2445) and Fido 1.72.

### Changed

- Versions now name the Rufus release they are based on (4.16-1). The release files are `MacRufus-4.16-1.dmg`
  (universal), `MacRufus-4.16-1_arm64.dmg` and `MacRufus-4.16-1_x64.dmg`.

### Fixed

- Updating `md5sum.txt` matches a file's whole path. Before, `/setup.exe` could match the line of
  `/setup.exe.mui` or `/sources/setup.exe`, so the wrong checksum was replaced and the media check reported a false
  failure. This is a fix from Rufus after 4.16 (`c070e5a`).

## [1.0.0] - 2026-12-13

The first release: a native macOS port of Rufus 4.16 (build 2445) and Fido 1.72.

### Added

#### Interface

- The Rufus main window and dialogs, laid out 1:1 from Rufus' dialog templates with Windows font metrics.
- All 38 Rufus translations, including right-to-left layouts.
- Dark and light appearance.
- Drop-down lists, popup menus, tooltips, scroll bars and focus indicators that look and behave like the Windows
  controls.

#### Images and drives

- Bootable drives from ISO, IMG, VHD/VHDX, FFU and compressed images (`.gz`, `.xz`, `.zst`, `.bz2`, `.zip`, ...).
- Support for Linux, Windows installers, Windows PE, ReactOS and FreeDOS.
- DD writing of hybrid images.
- MBR or GPT partitioning for BIOS targets, UEFI targets or both.
- Rufus' fixes for old BIOS versions.
- Persistent partitions for the live images that support them.

#### File systems

- FAT, FAT32, exFAT, NTFS, UDF, ReFS, ext2 and ext3.
- Rufus' large FAT32 formatter.
- Volumes formatted and written the way Windows' `FormatEx` and file system drivers do it.
- The NTFS 3.1 upgrade, and Rufus' NTFS compression option.

#### Boot

- Syslinux, GRUB 2, Grub4DOS and FreeDOS boot records.
- UEFI:NTFS for NTFS drives booted through UEFI.

#### Windows

- Windows 11 customization: the TPM, Secure Boot and RAM bypass, a local account, regional settings, the data
  collection questions and the other Rufus options.
- Windows To Go, applied from the image's `install.wim` with full NTFS metadata.

#### Tools

- Saving a drive as a VHD, VHDX or FFU image.
- Image checksums: MD5, SHA-1, SHA-256 and optionally SHA-512.
- UEFI revocation (DBX) checks and updates.
- Bad block testing.
- Windows ISO downloads through Fido.
- Boot files downloaded from rufus.ie when needed, as in Rufus.
- Read-back verification of DD image writes. It is on by default; Control+Option+V turns it on or off. Rufus does
  not have this feature.

#### Security and updates

- A privileged helper that runs as root for one operation only, after the administrator prompt. It installs
  nothing, and it checks the target drive again before it writes.
- Signed update checks and in-place self-update.
- Three builds: universal, Apple silicon (arm64) and Intel (x64). Each build updates to the same kind of build.

[4.16-1]: https://github.com/LeventeHogger/macrufus/releases/tag/v4.16-1
[1.0.0]: https://github.com/LeventeHogger/macrufus/releases/tag/v1.0.0
