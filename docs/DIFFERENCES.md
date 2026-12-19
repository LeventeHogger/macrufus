# Differences from Rufus on Windows

MacRufus is a port of Rufus 4.16, with the fixes Rufus made after that release (see the
[changelog](../CHANGELOG.md)). It makes the same decisions, shows the same messages and writes the same drives as
Rufus does on Windows. This page lists every place where it does not. Anything not listed here works as in Rufus.

Rufus leaves several jobs to Windows: formatting (`FormatEx`), DISM, `bcdboot`, `bcdedit` and the registry.
MacRufus does these jobs itself. The results were compared with what Windows produces, and they match except where
this page says otherwise.

Shortcuts are written with the Mac keys. Rufus' Alt is Option on a Mac, and Ctrl is Control: Rufus' Alt-C is
Option+C here. See [Keyboard shortcuts](USAGE.md#keyboard-shortcuts).

## At a glance

| Area | Difference | What it means for you |
|---|---|---|
| [Not available](#not-available-on-macos) | Option+C cannot reset a USB port | Replug the drive by hand |
| | A differencing VHD or VHDX finds its parent by relative path only | Keep the parent next to the child image |
| | `-z` and `-g` are accepted and do nothing | Nothing |
| | `IgnoreDisk01` to `IgnoreDisk08` are not read | Hide a drive with `IgnoreUsb01` to `IgnoreUsb08` |
| | Option+Plus and Option+Minus do not change the priority of the work | Nothing |
| | No log lines about Windows language packs | Nothing |
| [Windows checks](#windows-checks-that-do-not-apply) | ReFS needs no Windows edition | ReFS is offered on every Mac |
| | Windows To Go is set up from the image, not by the host's `bcdboot` | Nothing |
| | The edition list does not preselect the host's Windows edition | Choose the edition yourself |
| [Added by MacRufus](#added-by-macrufus) | The finished drive is mounted read-only | Replug the drive to add files |
| | The Mac stays awake during an operation | Long operations are not interrupted |
| | DD writes are read back and compared | DD writes take longer; Control+Option+V turns it off |
| | Two failures that Rufus passes over are errors | An error instead of an incomplete drive |
| | Access errors name the macOS privacy switch | The message says how to fix it |
| [macOS equivalents](#macos-equivalents) | Settings are in the user defaults; one instance per user | Nothing |
| | Updates replace the app in place and keep your build | Nothing |
| | The Windows ISO download preselects the architecture MacRufus runs as | Check it before you download |
| | Attached disk images take the place of mounted VHDs | Nothing |
| | Control+Option+F lists external Thunderbolt, USB4 and PCIe drives | Nothing |
| | After Option+P, macOS mounts the ESP by itself | The partition may appear in Finder |
| | Option+O names the image after the disc name macOS reports | The suggested file name can differ |
| | The log says less about a drive | Nothing |
| [File systems](#file-systems) | MacRufus writes the volumes itself | Nothing: the volumes match Windows' |
| | Serial numbers, GUIDs and timestamps are new on every format | Nothing |
| | Short FAT names use the code page of the Mac's region | Nothing |
| | UDF is always revision 2.01 | Only matters if you set `UseUdfVersion` |
| | Other formatters on sectors that are not 512 or 4096 bytes | A working volume with another layout |
| [Windows images](#windows-images) | Registry hives are edited without Windows | Nothing |
| [Interface](#interface) | Windows keyboard rules, with one exception | See the entry |
| | macOS fonts in the Windows layout | Text looks slightly different |
| | The ISO download dialog follows dark mode | Nothing |
| | Panels and the menu bar follow the macOS language | They can be in another language |

Each entry below has the same four parts: what **Rufus** does on Windows, what **MacRufus** does, **why** they
differ, and what it means **for you**. Byte-level details that never show in use are collected in
[Technical details](#technical-details).

## Not available on macOS

### Resetting a USB port (Option+C)

- **Rufus:** resets the USB port of the selected drive.
- **MacRufus:** cannot reset the port. The log asks you to unplug the drive and plug it in again.
- **Why:** macOS has no way to cycle a port that leaves the drive's driver attached.
- **For you:** replug the drive by hand.

### Parents of differencing VHD and VHDX images

- **Rufus:** Windows finds the parent image through its relative path first, then through the absolute Windows
  path stored in the image.
- **MacRufus:** finds the parent through its relative path, or through an absolute path that exists on the Mac.
  It cannot follow a Windows path with a drive letter, a network share or a volume GUID.
- **Why:** those Windows paths have no meaning on a Mac.
- **For you:** keep the parent image next to the child image, or where its relative path points.

### Command-line options `-z` and `-g`

- **Rufus:** `-z` forces a Windows version. `-g` releases the console.
- **MacRufus:** accepts both options. Neither has an effect.
- **Why:** there is no host Windows version to force, and macOS apps have no console.
- **For you:** nothing. Scripts that pass these options still work.

### Ignoring a disk by its GUID (`IgnoreDisk01` to `IgnoreDisk08`)

- **Rufus:** leaves out a GPT disk whose GUID one of these settings names.
- **MacRufus:** does not read these settings. `IgnoreUsb01` to `IgnoreUsb08`, which name a VID:PID, work.
- **Why:** the GUID is stored on the drive, and MacRufus does not read a drive while it lists drives.
- **For you:** hide a drive by its VID:PID instead.

### Thread priority (Option+Plus, Option+Minus)

- **Rufus:** raises or lowers the priority of the threads that do the work, and stores the value.
- **MacRufus:** stores and shows the value. The helper always runs at the normal priority.
- **Why:** the work is done by a separate process, which macOS schedules.
- **For you:** nothing.

### Language packs

- **Rufus:** logs lines about the Windows language packs.
- **MacRufus:** does not log these lines.
- **Why:** macOS has no language packs.
- **For you:** nothing.

## Windows checks that do not apply

### ReFS without a Windows edition check

- **Rufus:** offers ReFS for fixed drives of 512 MB and larger once VDS is turned on with Option+V. It also requires
  Windows 8.1 or later. From Windows build 16226, it requires the Enterprise or Pro for Workstations edition.
- **MacRufus:** offers ReFS under the same drive and VDS conditions, on every Mac.
- **Why:** MacRufus writes the ReFS volume itself, so no Windows edition is involved.
- **For you:** ReFS is available on any Mac. Like Windows, MacRufus refuses a ReFS volume smaller than 1088 MiB, so
  the format fails on drives between 512 MB and 1 GB.

VDS changes only the log and the progress steps. The volumes are the same as those of Rufus' other format path.

### Windows To Go on a non-Windows host

- **Rufus:** runs the `bcdboot` of the Windows it runs on, which names the boot entry. Rufus also checks the
  version of that Windows.
- **MacRufus:** sets up Windows To Go from the image. The name of the boot entry comes from the image. The checks
  of the host Windows version do not apply.
- **Why:** the host is macOS.
- **For you:** nothing.

### Preselected edition in the Windows User Experience dialog

- **Rufus:** preselects the edition of the Windows it runs on, when the image has it.
- **MacRufus:** preselects the entry that Rufus preselects when no edition matches.
- **Why:** a Mac has no Windows edition.
- **For you:** choose the edition you want from the list.

## Added by MacRufus

### The finished drive is mounted read-only

- **Rufus:** Windows mounts the finished drive normally.
- **MacRufus:** mounts the finished drive read-only.
- **Why:** macOS writes a `.fseventsd` folder to every writable volume within about a minute. A read-only mount
  keeps the drive exactly as MacRufus wrote it.
- **For you:** to copy more files to the drive, eject it and plug it in again.

### The Mac does not sleep during an operation

- **Rufus:** takes no power request.
- **MacRufus:** keeps the Mac from going to sleep on its own while it writes a drive, saves a drive to an image,
  checks a drive for bad blocks or computes a checksum. App Nap is also off during these operations. The display
  can still sleep.
- **Why:** macOS idle sleep does not count disk activity, so the Mac could sleep in the middle of a long write.
- **For you:** long operations finish without interruption. A sleep that still happens, such as when you close
  the lid, is recorded in the log.

### Read-back verification of DD writes

- **Rufus:** does not have this feature.
- **MacRufus:** reads back what a DD image write put on the drive and compares it with the image. It is on by
  default. Control+Option+V turns it on or off.
- **Why:** it confirms that the drive holds the image.
- **For you:** DD writes take longer while verification is on.

### Errors that Rufus passes over

- **Rufus:** in two places a failure does not end the operation:
  - "Fast zeroing" cannot read a block of the drive: the drive still ends as done.
  - A file of an ISO cannot be created or read right after a subfolder was copied: the rest of that folder is
    skipped, and the drive still ends as done.
- **MacRufus:** reports an error in both cases.
- **Why:** a drive that is not complete should not look finished.
- **For you:** an error instead of a drive with missing data.

### Error messages for macOS privacy protection

- **Rufus:** shows a generic access error.
- **MacRufus:** when macOS refuses access to an image, a folder or a drive, the error names the switch to turn on
  in **Privacy & Security**: **Files & Folders** or **Full Disk Access**.
- **Why:** macOS privacy protection has no Windows counterpart.
- **For you:** the message tells you how to fix the problem. See [Using MacRufus](USAGE.md#permissions).

## macOS equivalents

### Settings and running instances

- **Rufus:** stores its settings in the Windows registry. Only one Rufus runs per computer. Option+R deletes the
  registry key.
- **MacRufus:** stores its settings in the macOS user defaults. Only one MacRufus runs per user. Option+R deletes
  the user defaults.
- **Why:** these are the macOS equivalents.
- **For you:** a portable `rufus.ini` works as in Rufus. See [Portable mode](USAGE.md#portable-mode).

### Updates

- **Rufus:** downloads new Rufus releases and runs the downloaded file.
- **MacRufus:** downloads new MacRufus releases and keeps the build you installed: universal, Apple silicon or
  Intel. **Launch** replaces the app in place. If it cannot, it opens the downloaded disk image in Finder.
- **Why:** a Mac app is installed by replacing its bundle, not by running an installer.
- **For you:** see [Updates](USAGE.md#updates).

### Architecture of the Windows ISO download

- **Rufus:** the ISO download (Fido) preselects the architecture of the platform it runs on.
- **MacRufus:** preselects the architecture MacRufus runs as. Under Rosetta, this is x64.
- **Why:** the Mac's own architecture is the closest equivalent.
- **For you:** check the architecture before you download.

### Disk images as targets

- **Rufus:** lists mounted VHDs as target drives. It leaves out the Windows Sandbox VHD.
- **MacRufus:** lists the disk images you attach. It leaves out the disk images that macOS attaches itself. It
  refuses to write to a drive that holds the file of an attached disk image.
- **Why:** attached disk images are the macOS equivalent of mounted VHDs. On Windows, writing to a drive that
  holds a mounted VHD fails because the drive cannot be locked.
- **For you:** see [Disk images](USAGE.md#disk-images).

### Listing non-USB drives (Control+Option+F)

- **Rufus:** also lists the drives that Windows reports with a removable policy.
- **MacRufus:** also lists external Thunderbolt, USB4 and PCIe drives.
- **Why:** macOS reports these drives as ejectable external disks, as Windows reports them with a removable
  policy.
- **For you:** these drives appear in the list after you press Control+Option+F.

### Switching the ESP (Option+P)

- **Rufus:** switches the EFI system partition (ESP) to another partition type and back, and mounts it.
- **MacRufus:** switches the partition the same way. macOS then reads the new partition table and mounts the
  partition by itself.
- **Why:** macOS mounts partitions automatically.
- **For you:** the partition may appear in Finder after the switch.

### Saving a disc as an image (Option+O)

- **Rufus:** names the image file after the disc's volume name, as Windows reports it.
- **MacRufus:** names the file after the volume name as macOS reports it.
- **Why:** macOS and Windows can read a different name from the same disc.
- **For you:** on a disc with a Joliet name, the suggested file name can differ from Rufus'.

### What the log says about a drive

- **Rufus:** logs each drive it finds with its USB speed and the way it found the VID:PID. When you select a
  drive, the log describes it in full: geometry, disk ID, boot record and every partition.
- **MacRufus:** logs the same lines without the USB speed. For a selected drive it logs the disk type, the size,
  the sector size, the partition scheme and the number of partitions.
- **Why:** the other details need to read the drive. Only the helper reads drives, and it runs with your password
  when an operation starts.
- **For you:** nothing. The log is shorter.

## File systems

### Who writes the volumes

- **Rufus:** formats FAT, exFAT, NTFS and UDF with Windows `FormatEx`, and copies files through the Windows file
  system drivers. It writes ext volumes with its own copy of e2fsprogs.
- **MacRufus:**
  - writes FAT, exFAT and UDF volumes itself. It lays out names, timestamps and clusters the way the Windows
    drivers do.
  - writes NTFS through NTFS-3G. NTFS-3G is patched to place records, clusters, indexes and security descriptors
    as the Windows driver `ntfs.sys` does.
  - writes ext volumes through e2fsprogs, as Rufus does.
- **Why:** macOS cannot write NTFS, and its own FAT, exFAT and UDF drivers do not produce the same volumes as
  Windows.
- **For you:** the drive matches one made by Rufus, except for the details on this page.

### Serial numbers, GUIDs and timestamps

- **Rufus:** Windows generates new values for each format.
- **MacRufus:** derives them the way Windows does. They also differ from one format to the next.
- **Why:** these values depend on the time and the computer.
- **For you:** nothing.

### The NTFS 3.1 upgrade

- **Rufus:** `FormatEx` writes an NTFS 1.2 volume. Windows then mounts it, which upgrades it to NTFS 3.1.
- **MacRufus:** writes the same upgrade itself.
- **Why:** macOS cannot mount the volume as Windows does.
- **For you:** nothing. The details are under [NTFS upgrade](#ntfs-upgrade).

### Owner of new NTFS files

- **Rufus:** runs elevated, so new files belong to `BUILTIN\Administrators`. Their group is the domain users group
  of the PC's machine SID.
- **MacRufus:** also makes `BUILTIN\Administrators` the owner. The group is the domain users group of a machine SID
  that MacRufus derives from the Mac: a hash of its hardware UUID. Like a PC's, it is the same on every volume,
  NTFS or ReFS.
- **Why:** a Mac has no Windows machine SID.
- **For you:** nothing.

### Short FAT file names

- **Rufus:** Windows creates short (8.3) names with the code pages of the Windows system locale.
- **MacRufus:** uses the code pages of the Windows system locale for the Mac's region, with Windows' conversion
  tables. The language of the Mac does not matter. For example:

  | Region | OEM code page | ANSI code page |
  |---|---|---|
  | Hungary | 852 | 1250 |
  | United States | 437 | 1252 |

- **Why:** the region is the closest macOS equivalent of the Windows system locale.
- **For you:** short names match those a Windows PC in your region creates. For Chinese, Japanese and Korean, see
  [Chinese, Japanese and Korean code pages](#chinese-japanese-and-korean-code-pages).

### UDF revision with VDS

- **Rufus:** with VDS turned on (Option+V), formats UDF in the revision that the `UseUdfVersion` setting names, such
  as 2.50. Without the setting, Windows chooses the revision: 2.01.
- **MacRufus:** always formats UDF 2.01. When the setting names another revision, the log says that it is not
  used.
- **Why:** MacRufus writes UDF volumes itself, and reproduces the revision that Windows creates by default.
- **For you:** nothing, unless you set `UseUdfVersion` by hand.

### Drives with unusual sector sizes

- **Rufus:** formats NTFS and UDF with `FormatEx` on any sector size.
- **MacRufus:** on drives with sectors other than 512 or 4096 bytes, formats NTFS with NTFS-3G's `mkntfs` and UDF
  with the macOS tool `newfs_udf`.
- **Why:** MacRufus' own NTFS and UDF formatters reproduce Windows on 512-byte and 4096-byte sectors only.
- **For you:** such drives are rare. The volume works, but its layout differs from one Windows makes.

## Windows images

### Offline registry hives

- **Rufus:** loads the registry hives of a Windows image with Windows. It extracts the `SYSTEM` hive of `boot.wim`
  without its transaction logs.
- **MacRufus:**
  - edits the hives itself.
  - also extracts the transaction logs (`SYSTEM.LOG1`, `SYSTEM.LOG2`). If changes are still pending in them,
    MacRufus replays them first, as the Windows `RegLoadKey` function does.
  - does not edit a dirty hive (one with unsaved changes) that no log can recover. The keys then go into
    `unattend.xml`, as when Rufus cannot load the hive.
- **Why:** macOS has no registry.
- **For you:** nothing.

## Interface

### Keyboard

- **Rufus:** follows the Windows dialog keyboard rules.
- **MacRufus:** Tab, Shift+Tab, the arrow keys, Return, Esc and Space work as in Rufus 4.16 on Windows 11. The
  macOS **Keyboard navigation** setting does not change this. As in Rufus:
  - Return presses the default button, such as START in the main window. The exception is when a push button has
    the focus. Return also presses the default button when a toolbar icon has the focus; Space presses the icon.
  - Esc in the main window closes it.
- **Why:** MacRufus reproduces the Windows behavior on purpose.
- **For you:** one difference remains. If a drop-down list is open and the pointer is over an item, Tab selects
  that item and updates the window. Windows selects the item without telling Rufus, so Rufus does not update the
  window.

### Fonts

- **Rufus:** uses the Windows fonts.
- **MacRufus:** lays out the dialogs with Windows font metrics, so the layout matches Rufus. It draws the text with
  macOS fonts, or with Segoe UI if it is installed.
- **Why:** Windows fonts are not part of macOS, and MacRufus does not include them.
- **For you:** the text looks slightly different. Positions and sizes match.

### The Windows ISO download dialog

- **Rufus:** the download dialog (Fido) is always light.
- **MacRufus:** the dialog follows the macOS dark mode.
- **Why:** it is a native dialog in MacRufus.
- **For you:** nothing.

### Language of open panels, save panels and the menu bar

- **Rufus:** Windows' own dialogs follow the Windows language.
- **MacRufus:** the open and save panels and the menu bar follow the macOS language, if Rufus has a translation
  for it. Otherwise they are in English.
- **Why:** these parts are drawn by macOS.
- **For you:** they can be in another language than the rest of MacRufus.

## Technical details

These details affect only the bytes on the drive or lines of the log. They make no difference when you use the
drive.

### NTFS upgrade

When Windows mounts a new NTFS volume, it upgrades it from NTFS 1.2 to 3.1 and writes a journal (`$LogFile`) of
that mount. MacRufus writes the same upgrade, with these differences:

- The files that Windows creates during that mount get the Mac's clock readings.
- Version-1 GUIDs use the hardware address of the Mac's primary network interface.
- The journal is left as Windows leaves it after a clean dismount, but without the records of the upgrade itself.
  A clean journal never replays those records.
- The transaction log (TxF) names the volume `HarddiskVolume5`. This is the number a USB drive's partition gets on
  a standard Windows 11 PC after a restart. Windows uses the volume's number on that computer, which depends on
  what was attached since the PC started.

### ReFS layout

The ReFS 3.14 volume is the one that Windows' format writes. This was measured from 1088 MiB to 4 TiB, with 4 KB
and 64 KB clusters. The exceptions:

- The log holds no records of the format itself, or of the `autorun.inf` and `autorun.ico` files written to the
  volume.
- A few metadata pages sit at other places in their containers.
- On 4 KB-cluster volumes from about 2.8 TiB, Windows writes the medium allocator's rows on two threads at once. It
  therefore splits the pages differently from one format to the next. MacRufus splits them as a single thread
  does. Windows did the same at 3 and 3.5 TiB, but not at 3.75 and 4 TiB.

### Chinese, Japanese and Korean code pages

For the code pages 932, 936, 949 and 950, MacRufus uses the macOS conversion tables instead of Windows' tables.
They differ in a few hundred rarely used characters.

### VHDX images with a pending log

A VHDX log that was not replayed is replayed in memory. MacRufus never writes to the image file.

### Read-only `.conf` files in an EFI boot image

When an ISO keeps its EFI files only in an EFI boot image, Rufus copies them out with their attributes and then
cannot rewrite a read-only `.conf` file with the drive's label. MacRufus rewrites the file first and sets the
attributes afterwards.

### Clusters of `md5sum.txt`

With runtime UEFI media validation, Rufus appends to `md5sum.txt` while it copies the files, so the clusters of
`md5sum.txt` lie between those of the other files. MacRufus creates the file first, as Rufus does, and writes
its content after the last file. The directory entry is in the same place; the clusters are not.

### The bad blocks log file

The file has macOS line ends (LF). Rufus writes Windows line ends (CRLF).

### Secure Boot data after the `.sbat` section

Rufus reads the SBAT entries of a bootloader up to the next zero byte of the file, which can lie after the `.sbat`
section. MacRufus stops at the end of the section.
