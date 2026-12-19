# Changelog

All notable changes to MacRufus are listed here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

A version names the Rufus release it is based on, then the MacRufus release of that port: 4.16-1 is the first
MacRufus release based on Rufus 4.16. The first release used its own numbering, 1.0.0.

## [4.16-2] - 2026-12-19

Based on Rufus 4.16 (build 2445) with its fixes up to commit `067e3d3`, and Fido 1.72.

### Added

- The log names the boot record of a drive and of a disk image, such as "Drive has a Windows 7 Master Boot
  Record". Before, it only said whether a boot marker was present.
- The log lists the drives that were found and why a drive was left out, as Rufus does. It also describes the
  selected drive.
- The `IgnoreUsb01` to `IgnoreUsb08` settings hide a drive by its VID:PID.
- With several Windows install images in one ISO, the Windows User Experience dialog asks which one to use
  before it lists the editions.
- The log shows the English text of each step of an operation, as Rufus does.
- Option+R deletes the stored settings.

### Changed

- Volume labels can be up to 32 characters long for every file system, and a longer label of an image is cut
  the way Rufus cuts it. From Rufus after 4.16.
- The scan reports whether the bootloaders of an image are signed with the Secure Boot "CA 2023" certificates.
  From Rufus after 4.16.
- An El Torito boot image that an ISO lists twice no longer stops the extraction. From Rufus after 4.16.
- A FAT32 volume that cannot get its boot record now fails the operation. From Rufus after 4.16.
- The license text ends where Rufus' ends.
- The buttons of an Abort, Retry, Ignore dialog follow the language of macOS, not the language MacRufus is set to.

### Fixed

- "Add fixes for old BIOSes", "Enable runtime UEFI media validation" and "Create extended label and icon files"
  had no effect: the drive was always written without them.
- A drive that MacRufus had written with a UEFI:NTFS partition or an ESP no longer gets the "multiple
  partitions" warning.
- The "bad blocks found" dialog showed numbers instead of the report and the path of the log file. The progress
  text always named pattern 0x00. The summary in the bad blocks log file is in the language of the interface.
- With runtime UEFI media validation, the parts of a split `install.wim` (`install.swm`) were missing from
  `md5sum.txt`, so the media check of the drive failed.
- With runtime UEFI media validation, `md5sum.txt` is the first file that is created on the drive, as on a drive
  from Rufus.
- A file that is rewritten on the drive, such as `md5sum.txt` or a boot configuration file, keeps its place in
  its folder. Before, the old directory entry was left behind as deleted and a new one was added at the end.
- Windows To Go with no option selected now gets its answer file, which keeps Windows from taking internal disks
  online.
- Windows To Go: when the boot files cannot be set up, the remaining steps still run before the error is
  reported.
- A local account name is compared with the reserved names the way Rufus compares it.
- A Syslinux download that got no answer from the server now tries the file without its version suffix.
- A revocation list from the server with a number that does not fit 32 bits made MacRufus quit. An empty
  certificate list from the server no longer replaces the built-in one.
- SBAT entries with Windows line ends are read.
- Saving a drive as an image chooses the format from the file name as Rufus does, and falls back to VHD for an
  unknown extension.
- Saving a drive as an ISO uses the label that the device list shows. A write error while saving a disc is
  retried.
- A FAT volume without a label is shown as `NO_LABEL`, not as "NO NAME".
- Large FAT32: the cleared area at the start of the volume has the size that Rufus clears.
- A failed copy of `ldlinux.c32` is logged and no longer stops the Syslinux installation.
- Files copied out of an EFI boot image keep their hidden, system and read-only attributes.
- "Save as FFU" no longer quits on a damaged NTFS bitmap record. Option+P no longer quits on a damaged GPT header.
- Option+D no longer brings back the folder it deleted when MacRufus quits.
- Several log lines and status texts now match Rufus word for word.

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

[4.16-2]: https://github.com/LeventeHogger/macrufus/releases/tag/v4.16-2
[4.16-1]: https://github.com/LeventeHogger/macrufus/releases/tag/v4.16-1
[1.0.0]: https://github.com/LeventeHogger/macrufus/releases/tag/v1.0.0
