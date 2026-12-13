# Using MacRufus

This page explains what is specific to running MacRufus on a Mac: the administrator prompt, permissions, which
drives are listed, downloads, updates, shortcuts and the command line. The options in the main window work as in
Rufus. For the places where MacRufus behaves differently from Rufus, see
[Differences from Rufus on Windows](DIFFERENCES.md).

- [The administrator prompt](#the-administrator-prompt)
- [Permissions](#permissions)
- [Which drives are listed](#which-drives-are-listed)
- [Downloads](#downloads)
- [Updates](#updates)
- [Keyboard shortcuts](#keyboard-shortcuts)
- [Command line](#command-line)
- [Portable mode](#portable-mode)
- [Intel Macs](#intel-macs)

## The administrator prompt

macOS asks for an administrator password when you press START or save a drive as an image. MacRufus then runs its
helper as root for that one operation. The helper is `MacRufus.app/Contents/MacOS/macrufus-helper`.

The helper:

1. receives a description of the job,
2. unmounts and writes only the drive you selected,
3. reports its progress back to the app,
4. exits.

Nothing is installed in the system, and no privileged process keeps running.

## Permissions

macOS protects raw access to USB drives with a privacy permission called **Removable Volumes**.

- If macOS asks whether MacRufus may access files on a removable volume, click **Allow**.
- If the log says that macOS denied access to the removable drive, open **System Settings › Privacy & Security ›
  Files & Folders**. Turn on **Removable Volumes** for MacRufus, or turn on MacRufus under **Full Disk Access**.
  Then try again.

## Which drives are listed

### Protected disks

As in Rufus, two disks are never listed:

- the disk that holds the running system,
- the disk that MacRufus runs from.

### Disk images

Disk images that you attach are listed as drives, as Rufus lists mounted VHDs. You can attach a disk image in any
of these ways:

- double-click it in Finder,
- run `diskutil image attach`,
- run `hdiutil attach`.

Press Option+G to hide the disk images from the list. Press it again to show them.

MacRufus never lists the disk images that macOS attaches itself, such as simulator runtimes. It never writes a disk
image onto itself, or onto the image you selected.

## Downloads

Like Rufus, MacRufus asks before it downloads files that an image needs:

- other versions of the GRUB 2, Syslinux and Grub4DOS boot files, from <https://rufus.ie/files/>,
- newer UEFI revocation lists (DBX).

MacRufus keeps these files in `~/Library/Application Support/MacRufus`.

When update checks are on, MacRufus also reads Rufus' current Secure Boot revocation lists from
<https://rufus.ie> at launch, as Rufus does. These are `sbat_level.txt`, `sb_active.txt` and `sb_revoked.txt`.
MacRufus keeps them in memory for the session only.

## Updates

On first launch, MacRufus asks whether to check for updates, as Rufus does. When update checks are on:

1. MacRufus looks for a newer release in this repository.
2. It offers the same build that you installed: universal, Apple silicon or Intel.
3. It verifies the version files and the download with the MacRufus signing key.
4. **Launch** in the new version dialog replaces the app in place and starts the new version.

If MacRufus cannot replace itself, it opens the downloaded disk image in Finder instead. This happens, for
example, when you have no write access to the app's folder. Drag the app to Applications, as you did on first
install.

[SECURITY.md](../SECURITY.md#how-updates-are-verified) describes how updates are verified.

## Keyboard shortcuts

Rufus' hidden shortcuts work with the Mac keys:

| Rufus on Windows | MacRufus |
|---|---|
| Alt + key | Option + key |
| Ctrl + Alt + key | Control + Option + key |

MacRufus adds one shortcut: **Control+Option+V** turns read-back verification of DD image writes on or off. It is
on by default.

## Command line

MacRufus takes Rufus' command-line options. Pass them in one of these ways:

```sh
open -a MacRufus --args -i ~/Downloads/image.iso
/Applications/MacRufus.app/Contents/MacOS/MacRufus -l de-DE
```

`open -a` reuses a running MacRufus. Add `-n` to start another one.

| Option | Effect |
|---|---|
| `-i PATH`, `--iso=PATH` | Select this image at startup. |
| `-l LOCALE`, `--locale=LOCALE` | Start in this language: a name such as `de-DE`, or a Windows LCID such as `0x0407`. A language saved in the settings takes precedence, as in Rufus. |
| `-f FILESYSTEM`, `--filesystem=FILESYSTEM` | Prefer this file system: a name such as `FAT32`, `NTFS` or `exFAT`, or its number. |
| `-x`, `--extra-devs` | List USB hard drives (the **List USB Hard Drives** option). |
| `-w TIMEOUT`, `--wait=TIMEOUT` | Wait up to TIMEOUT tenths of a second for a running MacRufus to quit. Without this option, a second MacRufus reports the first one and exits. |
| `-g`, `--gui` | Accepted. macOS has no console to release. |
| `-h`, `--help` | Print the usage and exit. |

Rufus' `-z` option is also accepted, and has no effect. See
[Differences from Rufus](DIFFERENCES.md#command-line-options--z-and--g).

## Portable mode

MacRufus runs in portable mode when a `rufus.ini` file is next to `MacRufus.app`. In portable mode:

- MacRufus keeps its settings in `rufus.ini`, with Rufus' key names, such as `Locale = hu-HU` or
  `ShowAdvancedDriveProperties = 1`.
- It keeps its log and downloads in a `MacRufus` folder next to the app.

To create the file, rename the app so that its name contains a "p", for example `MacRufus Portable.app`. MacRufus
then creates `rufus.ini` itself.

A downloaded app that was not moved with Finder runs from a hidden, read-only copy (App Translocation). That copy
does not see `rufus.ini`. Move the app with Finder, or remove its quarantine flag, before you use portable mode.

## Intel Macs

The x86_64 build passes the unit tests on Intel hardware in CI. The app itself is tested under Rosetta 2 on Apple
silicon.
