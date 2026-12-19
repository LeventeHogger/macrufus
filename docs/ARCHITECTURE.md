# Architecture

This page is for contributors. It shows how the parts of MacRufus fit together and where to find each one.

MacRufus is a port of Rufus 4.16, not a rewrite. The Swift code follows Rufus' C sources function by function and
cites them in comments, for example `format.c FormatThread()` or `iso.c:1234`. It also follows the fixes Rufus
made after that release, up to the commit that `rufus_ported` names in [`UPSTREAM`](../UPSTREAM). The porting
rules are in [AGENTS.md](../AGENTS.md). The testing tools are described in [TESTING.md](TESTING.md).

The page starts with the build targets and the split between the GUI and the root helper. It then follows a job
through the helper (`FormatThread`), and ends with the parts of the GUI: image scanning, updates, keyboard
handling and localization.

- [Targets](#targets)
- [The GUI and the privileged helper](#the-gui-and-the-privileged-helper)
  - [Launching the helper](#launching-the-helper)
  - [The `--pipe` protocol](#the---pipe-protocol)
  - [What the helper refuses to trust](#what-the-helper-refuses-to-trust)
- [FormatThread](#formatthread)
  - [File systems](#file-systems)
  - [Writing files](#writing-files)
  - [Boot records and images](#boot-records-and-images)
- [Image scanning](#image-scanning)
- [Updates](#updates)
- [Keyboard handling](#keyboard-handling)
- [Localization](#localization)
- [Debug commands and hooks](#debug-commands-and-hooks)
- [Following upstream Rufus](#following-upstream-rufus)

## Targets

`Package.swift` declares two executables, a shared library and the vendored C libraries.

```mermaid
flowchart TB
    subgraph proc["Two processes"]
        direction LR
        GUI["MacRufus app<br/>runs as the user"]
        Helper["macrufus-helper<br/>runs as root"]
        GUI -- "job" --> Helper
        Helper -- "progress" --> GUI
    end
    proc --> Core["RufusCore<br/>shared Swift code"]
    Core --> C["Vendored C libraries"]
```

The app sends the job to the helper as JSON on stdin. The helper answers with one JSON message per line on stdout.

| Target | Runs as | Does |
|---|---|---|
| `MacRufus` | user | Main window and dialogs, image scan, downloads, update check. Never writes to a disk. |
| `macrufus-helper` | root | One job, then exits: `FormatThread` (format.c) or "Save drive image". |
| `RufusCore` | both | The job contract, Rufus' UI rules, image scanning, partitioning, FormatEx layouts, settings, updates. |
| `CBled`, `CCdio`, `CMsSys`, `CSyslinux`, `CExt2fs` | helper | Rufus' own copies of Bled, libcdio, ms-sys, Syslinux and e2fsprogs. The image scan in `RufusCore` uses `CBled`, `CCdio` and the boot record tests of `CMsSys` too. |
| `CNTFS3G` | both | NTFS-3G (libntfs-3g and mkntfs) without FUSE, with a raw-device I/O layer. |
| `CWimlib` | both | wimlib 1.14.5, linked against `CNTFS3G`. Runs in process, as in Rufus. |

Where to look:

- **Window layout:** `RufusCore/UIRules*.swift` and `MacRufus/WinControls.swift` build the main window and the
  dialogs from Rufus' `.rc` templates with Windows font metrics.
- **Starting the helper:** `MacRufus/HelperRunner.swift` builds the `FormatJob` and runs the helper.
- **The helper:** `macrufus-helper/main.swift`. Saving a drive image is `Drive/DriveImageSaver.swift`.
- **The contract:** `RufusCore/Contract.swift` defines `FormatJob`, `ImgReport`, `HelperMessage` and the Rufus
  enums.
- **Other shared code:** partition planning (`CreatePartition.swift`), FormatEx layouts (`FormatEx*.swift`),
  updates (`Update.swift`), version (`Version.swift`), and the Fido, registry hive, BCD, FFU and VHD/VHDX code.
- **NTFS-3G glue:** `CNTFS3G/glue/` and `include/macrufus_ntfs.h`, described in its `VENDOR.md`.
- **wimlib:** `RufusCore/WimLib.swift`. A hook serves Rufus' `"image|path"` WIM names.

The local changes to each vendored directory are listed in its `VENDOR.md`, where there is one, and in
[THIRD_PARTY_NOTICES.md](../THIRD_PARTY_NOTICES.md).

`Resources/` holds the files that come from Rufus' `res/` directory: translations, boot files, DBX lists and icons.
`scripts/build-app.sh` copies them into the app bundle.

## The GUI and the privileged helper

The GUI runs as the user. Everything that writes to a drive, or reads it raw, runs in `macrufus-helper`. The helper
runs as root for one operation and then exits. Nothing is installed, and no daemon keeps running.

### Launching the helper

`PrivilegedLauncher` (`MacRufus/HelperRunner.swift`) starts the helper:

1. It asks for administrator rights with `AuthorizationCopyRights`.
2. It starts `Contents/MacOS/macrufus-helper --pipe` with `AuthorizationExecuteWithPrivileges` (AEWP).

**Why AEWP and not `osascript`.** With AEWP, the helper stays in the user's session, and macOS attributes it to
MacRufus. Only then can macOS ask for, and remember, the per-user Removable Volumes permission that raw USB access
needs. If the helper's first open is refused, it opens the device through `/usr/libexec/authopen`, which shows the
consent prompt (`Drive/AuthOpen.swift`).

**Where the helper comes from.** The helper is taken from where the app is now, not from where it was launched
(`RufusCore/AppLocation.swift`):

- At launch, the app opens a descriptor of `Contents/MacOS`. The descriptor follows the app when it is moved.
- The helper must be the file of this launch. A newer version that the self-update put in the app's place must
  never receive this version's job.
- If the app was replaced or deleted, START ends with a message that says so.

**Debug builds.** With `MACRUFUS_ALLOW_VIRTUAL=1`, a job whose target is a disk image runs in a plain child
process, without the administrator prompt.

### The `--pipe` protocol

One socket carries everything. No job files or log files are used.

1. The helper calls `setuid(0)`, because AEWP sets only the effective uid. It prints its pid on the first line.
2. The GUI sends the `FormatJob` as one JSON line.
3. The helper writes `HelperMessage` JSON lines: `log`, `status`, `info`, `progress`, `progressInfo`, `ask`,
   `label`, `setting`, `privacy` and `done`.
   - It writes them with `write(2)` on a private copy of the socket (`RufusCore/HelperChannel.swift`).
   - Output that the C libraries print on stdout or stderr goes through a pipe and becomes `log` messages, line by
     line. It therefore never splits a message. The GUI still logs any line that is not a message, as it is.
   - `privacy` names a file or drive that macOS privacy protection refused (EPERM,
     `RufusCore/PrivacyAccess.swift`). The GUI's error dialog then says which switch in Privacy & Security to turn
     on.
4. The GUI can send `cancel` and `answer <word>` lines at any time. The answers are Abort/Retry/Ignore and Yes/No.
5. The final message, `{"t":"done","code":N}`, carries Rufus' error status. 0 is success. The exit status is 0
   or 1.

**When the GUI goes away.** EOF on the socket, or a message write that fails with EPIPE, counts as `cancel`:

- The job ends through Rufus' cancel path: unmount, release the claim, remove the private directory.
- Nothing more is written.
- A pending question is answered Abort.

A file or a pipe on stdin, as used by scripts, has no such meaning.

**Tests and scripts.** `macrufus-helper <job.json>` runs the same code with the job in a file.

**Localization.** The helper has no translations. It sends Rufus `MSG_` IDs and their arguments. The GUI
renders them in the selected language, in the places Rufus would use: the status bar, the progress bar text and
the log. The one localized text the helper writes itself is the summary in the bad blocks log file: the GUI puts
the text of `MSG_011` in the job.

### What the helper refuses to trust

The checks are in `Flow/HelperIO.swift` and `Drive/TargetCheck.swift`.

**The target drive.** Before any I/O, the helper checks the target again against `RufusCore/TargetPolicy.swift`:

- It must be a whole external `diskN`.
- Its size, media name and IORegistry entry ID must match what the GUI's device list saw (`DeviceIdentity`). The
  entry ID is new for every plug-in, so a different drive under the same `diskN` is refused.
- It must not be the system disk or the disk the app runs from.
- `allowVirtual` means that the GUI listed a disk image, the macOS equivalent of Rufus' VHDs. It admits disk images
  as targets, and for them the helper may run without root. It lifts no other check.
- A disk image whose file is the selected image or the saved image is refused.
- A drive that holds the file of an attached disk image is refused (`RufusCore/DiskImageBacking.swift`).

**Every later open.** Each open of a node of the target by name is checked against that entry (`TargetIdentity` in
`Drive/TargetCheck.swift`):

- before the open, and on the descriptor after it (`RawDevice`),
- for a partition node, also its offset and size, which must match the plan.

When the target disappears, `MountGuard`'s DiskArbitration callback notices it. The job then ends with
`ERROR_DEVICE_NOT_CONNECTED`, the status Rufus' writes report for an unplugged drive.

**Paths the user can swap.** Root never looks up such a path:

- The image and the archive are opened with the user's credentials (`UserInput`). Only regular files are
  accepted, because a FIFO would block. They are handed to the libraries as `/dev/fd/N`. Each later open must find
  the file the job started with.
- Rufus' `"image|path"` WIM names go through a resolver in wimlib. It reads the WIM inside the ISO through
  libcdio, so the ISO is never mounted.
- The boot files that the GUI downloaded are read as the user, without following a symbolic link (`RegularFile` in
  `RufusCore`, `UserFiles.read`). `menu.c32` or `vesamenu.c32` replace the ISO's copies only when their signature
  checks out.
- Files the helper creates for the user, such as saved images and the bad blocks log, are created with the user's
  credentials and `O_EXCL | O_NOFOLLOW`.

**Temporary files.** Mount points and temporary files go in a private 0700 directory under the sticky
`/private/tmp` (`HelperTemp`). `TMPDIR` points there too.

- Before staging anything there, the helper checks the free space and keeps 512 MB free
  (`HelperTemp.requireFreeSpace`, `ERROR_DISK_FULL`).
- The split of `install.wim` for FAT32 stages one part at a time.
- The extra-files zip is staged one file at a time. The largest file that its central directory declares must
  fit.
- Save as ISO needs room for the volume's content. The file is then moved into place if it is on the same volume.

**Mounting and locking.** `MountGuard` keeps macOS from mounting the target while the helper works. This includes
disks that macOS synthesizes on it, such as the APFS container of a DD image. `MountGuard` also claims the disk, as
Rufus locks it:

- When another process holds the disk, the claim is retried for 15 seconds, as in drive.c
  `GetPhysicalHandle()`.
- After that, the job fails with "Could not lock access" and `ERROR_OPEN_FAILED`, before anything is written.

**Interrupted helpers.** On SIGTERM, SIGINT or SIGHUP, `FS/VolumeCleanup.swift` unmounts what the helper mounted.
The next helper on the same target recovers what a killed helper left behind. See
[Recovery after a killed helper](TESTING.md#recovery-after-a-killed-helper).

## FormatThread

`Flow/FormatThread.swift` is format.c's `FormatThread()`, with the same steps, order, messages and log lines. The
Windows drive handling maps to macOS:

- Locking the drive becomes unmounting it and `MountGuard`.
- Reopening the volume becomes waiting for DiskArbitration to publish the partition nodes again.

The flow drives three components, declared in `Contracts/Components.swift`:

| Component | Implementation | Rufus counterpart |
|---|---|---|
| `FileSystemComponent` | `FS/RufusFileSystems.swift` | `FormatPartition()`, volume access, `GetVolumeInformation()`, the NTFS fixup |
| `BootComponent` | `Boot/RufusBoot.swift` | `WriteMBR/SBR/PBR()`, `InstallSyslinux()`, `ExtractDOS()`, Grub4DOS, `SetAutorun()` |
| `ImageComponent` | `ISO/RufusImage.swift` | `ExtractISO()`, the Win7 EFI and WinPE fixups, `ApplyWindowsCustomization()`, `SetupWinToGo()`, `UpdateMD5Sum()`, the extra `.zip` |

The rest of the work is in `Drive/`:

| File | Purpose |
|---|---|
| `RawDevice.swift` | Raw device I/O |
| `DiskPrep.swift` | Clearing and creating partitions, with the plan from `RufusCore/CreatePartition.swift` |
| `DriveWriter.swift` | DD writes of raw, compressed and VHD/VHDX images |
| `FFUApply.swift`, `FFUCapture.swift` | FFU apply and capture |
| `BadBlocks.swift` | The bad blocks check |
| `DriveImageSaver.swift` | "Save drive image" |

### File systems

`FS/FileSystemFormatter.swift` is `FormatPartition()`. It chooses one of three formatters:

- Rufus' large FAT32 formatter (`LargeFAT32.swift`),
- the ext formatter (`ExtFormatter.swift`, Rufus' `FormatExtFs()` on e2fsprogs),
- the "native" formatter (`NativeFormatter.swift`).

On Windows, the native formatter is fmifs `FormatEx()`. MacRufus writes the same structures itself:

**FAT, FAT32 and exFAT.** `RufusCore/FormatEx.swift` computes Windows' layout. `FS/FormatExWriter.swift` writes it,
with the boot code from `FormatExBootCode.swift`.

**NTFS.**

- `RufusCore/FormatExNTFS.swift` builds the NTFS 1.2 volume that FormatEx writes.
- `FormatExNTFSUpgrade.swift` builds the 3.1 upgrade that ntfs.sys makes when it first mounts the volume. The
  upgrade was measured with 4 KB to 64 KB clusters. Smaller clusters get the same rules, unmeasured, because
  libntfs-3g writes no reparse point on NTFS 1.2.
- `FormatExNTFSTxfLog.swift` lays out the CLFS blocks of the TxF log for the volume number, the containers and
  4K-native drives.
- `FormatExNTFSLogFile.swift` lays out the clean `$LogFile` that Windows leaves.
- `MachineIdentity.swift` provides the version-1 GUIDs and the Mac's machine SID.
- `FS/NTFSFormatter.swift` writes the volume and the upgrade.
- Drives whose sectors are neither 512 nor 4096 bytes are formatted with NTFS-3G's `mkntfs` instead.

**UDF.** `RufusCore/FormatExUDF.swift` and `FS/UDF.swift` write the volume in blocks of the sector size. Drives
whose sectors are neither 512 nor 4096 bytes are formatted with the macOS tool `newfs_udf`.

**ReFS.**

- `RufusCore/FormatExReFS.swift` builds the ReFS 3.14 volume: containers, checkpoints, log control pages and every
  table. It uses size rules measured on Windows 11. It lays out the allocators' pages the way Windows' B+ tree code
  inserts, splits, coalesces and merges their rows.
- The constant rows are in `FormatExReFSData.swift`, generated from the test fixtures by
  `scripts/gen-refs-data.py`.
- `RufusCore/ReFSVolume.swift` reads a volume back and checks it: checksums, tables, allocators and the files'
  clusters.
- `RufusCore/ReFSFiles.swift` adds the files that `SetAutorun()` writes to the root of the volume. It stores them
  as refs.sys does: records, inline data or clusters, security descriptor, allocator rows, object table entries
  and checkpoints. It rewrites the pages in place.
- `FS/ReFSVolumeWriter.swift` commits each file when it is closed. It supports nothing else.

### Writing files

Files are written without mounting the volume, through the `VolumeWriter` protocol
(`Contracts/VolumeWriter.swift`):

| Writer | File systems | How it writes |
|---|---|---|
| `FATVolumeWriter`, `ExFATVolumeWriter`, `UDFVolumeWriter` | FAT, exFAT, UDF | MacRufus' own writers (details below). |
| `NTFSVolumeWriter` (in `NTFSFormatter.swift`) | NTFS | Through libntfs-3g (details below). |
| `ExtVolumeWriter` (in `ExtFormatter.swift`) | ext2, ext3 | Through e2fsprogs. ext volumes are used for persistence partitions. |
| `MountedVolumeWriter` | UDF (fallback) | Mounts the volume with macOS and writes through paths. Used only for the `newfs_udf` layout on drives with sectors of neither 512 nor 4096 bytes, which `UDFVolumeWriter` does not take. |

**MacRufus' own writers** lay out names, short names, timestamps, attributes and clusters the way Windows' drivers
do.

- Short names come from `RufusCore/FATNames.swift`, with Windows' code page tables in `FATCodePageData.swift`.
- `scripts/measure-codepages.ps1` measures those tables on Windows. `scripts/gen-fat-codepages.py` turns the result
  into `FATCodePageData.swift`.
- The FAT writer keeps an index of each directory it has read: names, short names in use and free slots. It keeps
  the index up to date as it adds and deletes entries. A directory of thousands of files is therefore not parsed
  again for each new file.

**The NTFS writer** uses the vendored NTFS-3G. It is patched so that, on the volumes the glue mounts, it places MFT
records, clusters, index entries and security descriptors as ntfs.sys does. New files are owned by
`BUILTIN\Administrators`, with the domain users group of the Mac's machine SID as their group, as for an elevated
Rufus. `Sources/CNTFS3G/VENDOR.md` lists each change.

When the job is done, the helper mounts the drive read-only for the user (`mountForUser()`), so that macOS adds
nothing to it.

### Boot records and images

**`Boot/`**

- MBR and PBR code through ms-sys (`MsSys.swift`).
- Syslinux (`BootSyslinux.swift`).
- MS-DOS and FreeDOS, with their keyboard and code page (`BootDOS.swift`, `RufusCore/DOSLocale.swift`).
- Grub4DOS, and GRUB 2 `core.img`.
- Boot files come from the bundled resources, or from the files the GUI downloaded before START
  (`FormatJob.downloadDir`, `RufusCore/BootDownloads.swift`). The helper checks the signatures of downloaded files
  again (`Boot/BootFiles.swift`).

**`ISO/`**

- ISO extraction through libcdio (`RufusCore/ISOExtract.swift`), and archives through Bled.
- A failed split of an `install.wim` of 4 GB or more fails the job. Rufus ignores the result of `WimSplitFile()`.
- Windows customization (`WindowsCustomization.swift`) edits `boot.wim` with wimlib, and the offline `SYSTEM` hive
  with `RufusCore/RegistryHive.swift`.
- Windows To Go (`WinToGo.swift`) applies `install.wim` with wimlib's NTFS-3G backend. It builds the BCD store
  (`RufusCore/BCDStore.swift`) in place of `bcdboot`, `dism` and `bcdedit`.

## Image scanning

`RufusCore/ImageScanEntry.swift` is rufus.c's `ImageScanThread()`. It covers:

- `ExtractISO(scan_only)` through libcdio (`ISOExtract.swift`, `ISOImage.swift`),
- `IsBootableImage()` for raw, compressed and VHD/VHDX images (`Bled.swift`, `VirtualDisk.swift`),
- FFU (`FFU.swift`),
- the Windows version lookup.

It returns an `ImgReport`. The GUI runs the scan in process, as the user (`AppController.scanImage`). The report
goes into the job, so the helper does not scan the image again. Debug builds print the same report with
`macrufus-helper --scan`.

## Updates

The update check is net.c's `CheckForUpdatesThread()` (`MacRufus/Updates.swift`). Its pure logic is in
`RufusCore/Update.swift`. The update server is the `update/` directory of this repository, read from
`raw.githubusercontent.com` (`RufusUpdateCheck.serverURL`). [SECURITY.md](../SECURITY.md#how-updates-are-verified)
describes the checks from a security point of view. The release steps are in [RELEASE.md](RELEASE.md).

**Flavors.** MacRufus ships as universal, arm64 and x64 builds (`MacRufusFlavour`). The flavor takes the place of
Rufus' architecture in the version file name:

1. `macrufus_mac_<flavour>_<macOS major>.<minor>.ver` is tried first.
2. After each 404, a shorter name is tried, down to `macrufus_mac_<flavour>.ver`.

Each build therefore updates to its own flavor.

**Signatures.**

- Each version file has a 256-byte `.sig`: RSA-2048, PKCS#1 v1.5, SHA-256. This is the format of Rufus'
  `ValidateOpensslSignature()`.
- The app checks the signature against the public key in `RufusUpdateCheck.modulus` before it parses the file.
- A downloaded DMG is checked against `update/<DMG name>.sig` before it is written to disk, and again before it is
  installed.
- `scripts/sign-update.sh` makes these signatures.
- `update/Fido.ver` is read without a signature, as Rufus reads its own `Fido.ver`.

**Self-update.** **Launch** in the new version dialog (`MacRufus/UpdateDialogs.swift`) runs
`MacRufusSelfUpdate.install` (`RufusCore/Update.swift`):

1. It attaches the DMG read-only.
2. It checks the app inside: same bundle identifier, newer version, `codesign --verify --deep --strict`, same
   flavor.
3. It copies the app next to the running bundle.
4. It swaps the copy in with one atomic rename.

Where the bundle cannot be replaced, it opens the DMG in Finder instead. This happens without write access, under
App Translocation, or on a read-only volume.

**DBX, Secure Boot lists and Fido.** The DBX (UEFI revocation list) check, the remote SBAT and Secure Boot
certificate lists (`SecureBootInfo`) and the Fido ISO download are in `MacRufus/Updates.swift` and
`MacRufus/FidoDownload.swift`. Their logic is in `RufusCore/Update.swift` (`RufusDBX`) and `RufusCore/Fido.swift`.

As Rufus does, the first ISO download of a session fetches the Fido script that `Fido.ver` names: `Fido.ps1.lzma`
and its `.sig`. The script is checked with Rufus' key and decompressed with Bled. MacRufus does not run it:

- `RufusCore/FidoScript.swift` reads the script's `$WindowsVersions` table, its IDs and its request URLs into
  `FidoScriptData`, which the native port uses.
- If the script's requests no longer have the shape the port expects, or anything fails, the built-in Fido 1.72
  data (`FidoScriptData.builtIn`) stays in use.
- To offer a newer Fido, point `update/Fido.ver` at its release.

## Keyboard handling

`MacRufus/WinDialogKeys.swift` (`DialogKeys`) implements the Windows `IsDialogMessage` for every window. It handles
the Tab order, arrow key groups, Return, Esc, the initial focus, and the focus a window gets back when it is
activated again.

- It works over each dialog's `.rc` z-order (`RufusCore/DialogKeyboard.swift`). This is tested against `rufus.rc`
  and was checked against Rufus 4.16 on Windows 11.
- It runs from a local key monitor, because AppKit's key view loop depends on the macOS Keyboard navigation
  setting.
- The arrow keys follow Wine's `GetNextDlgGroupItem`, so they also reach static controls, as on Windows. Every view
  of a `.other` entry gets an invisible `StaticFocus` subview to hold that focus.

When you change the code:

- A new focusable control needs a `DialogTemplates` entry and `canBecomeKeyView`.
- Rufus' `SetFocus` and `WM_NEXTDLGCTL` calls become `DialogKeys.focus`. It selects an edit control's text, as
  `DEFDLG_SetFocus` does.
- Static controls need a view in the window's ID map. In the main window, this includes the labels, the progress
  bar and the status bar.
- A `SetWindowPos` call that changes the z-order at run time becomes `DialogKeys.setWindowPos`.

## Localization

MacRufus uses Rufus' own translations. `Resources/loc/rufus.loc` is included unchanged.
`RufusCore/Localization.swift` parses it, as parser.c and localization.c do.

- User-visible text comes from `loc.msg(id)` (`MSG_nnn`) and `loc.control(dialog, id)` (the dialog controls).
- The few strings that Rufus has no equivalent for are in `MacRufusStrings`, in English and Hungarian. English is
  the fallback.

The starting locale follows Rufus (`Localization.initialLocale`):

1. If a `Locale` setting is saved, it is used by name.
2. Otherwise, MacRufus maps the first preferred macOS language to the Windows UI language ID that Rufus would get
   from `GetUserDefaultUILanguage()` (`Localization.systemUILanguage`). It then picks the matching locale.
3. If nothing matches, it falls back to the first locale in the file, en-US.

The language menu changes the locale at run time, as in Rufus. Right-to-left locales mirror the layout. The log
stays in English, as in Rufus.

## Debug commands and hooks

These exist in debug builds only (`#if DEBUG`). The release build compiles them out.

- **Helper commands** are in `Sources/macrufus-helper/Debug/`. `DebugCommands.swift` dispatches them.
  `FlowDebug.swift`, `FSDebug.swift`, `ImageDebug.swift`, `WimDebug.swift` and `VolumeTrace.swift` implement them.
  - They scan images, write jobs, run the full FormatThread or parts of it on sparse disk images, and compare
    volumes.
  - They refuse to run as root.
  - `.build/debug/macrufus-helper --help` lists them.
- **GUI hooks** are in `Sources/MacRufus/Debug/DebugState.swift`. `MACRUFUS_DEBUG_*` environment variables open the
  app in a given state or dialog, answer prompts, and point the update check at a local server.
  `MACRUFUS_ALLOW_VIRTUAL=1` runs the helper on a disk image target without root.

Both are documented in [TESTING.md](TESTING.md).

## Following upstream Rufus

`UPSTREAM` pins the Rufus release (tag and commit) and the Fido tag that MacRufus ports.
`scripts/rufus-upstream.sh` and the weekly `Upstream` workflow (`.github/workflows/upstream.yml`) report new
releases.
[UPSTREAM.md](UPSTREAM.md) describes the script and how a release is ported.
