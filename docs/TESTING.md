# Testing MacRufus

This page is for contributors. It describes how to test MacRufus without touching a real drive.

MacRufus writes raw disks as root. Most of its testing therefore happens on **sparse disk images** that you attach
yourself. The results are booted in **QEMU**.

The page starts with the safety rules, which apply to everything after them. It then covers the unit tests,
running the helper on a disk image, the debug commands and hooks of the helper and of the GUI, the update check,
booting the result in QEMU, and the boot matrix. The last section records how the volumes that MacRufus writes
were compared with Windows.

- [Safety rules](#safety-rules)
- [Unit tests](#unit-tests)
  - [Tests that need extra inputs](#tests-that-need-extra-inputs)
- [Sparse disk images](#sparse-disk-images)
- [Running the helper on an image](#running-the-helper-on-an-image)
  - [Output and cancellation](#output-and-cancellation)
  - [Other kinds of jobs](#other-kinds-of-jobs)
  - [Checking the result](#checking-the-result)
  - [Release builds and Rosetta](#release-builds-and-rosetta)
  - [Windows To Go](#windows-to-go)
- [Helper debug commands](#helper-debug-commands)
  - [Helper debug variables](#helper-debug-variables)
- [Recovery after a killed helper](#recovery-after-a-killed-helper)
- [GUI debug hooks](#gui-debug-hooks)
  - [State and selection](#state-and-selection)
  - [Prompts and timing](#prompts-and-timing)
  - [Updates and downloads](#updates-and-downloads)
  - [Drop-downs, keys and appearance](#drop-downs-keys-and-appearance)
  - [Checking the keyboard](#checking-the-keyboard)
  - [An unattended run](#an-unattended-run)
  - [Settings in test runs](#settings-in-test-runs)
  - [Compared with Rufus in Windows 11](#compared-with-rufus-in-windows-11)
- [Update check](#update-check)
  - [Self-update end to end](#self-update-end-to-end)
  - [Fido](#fido)
- [Booting the result in QEMU](#booting-the-result-in-qemu)
- [Boot matrix](#boot-matrix)
  - [Settings for specific images](#settings-for-specific-images)
  - [Results of the last full run](#results-of-the-last-full-run)
- [Comparing volumes with Windows](#comparing-volumes-with-windows)
  - [Volume traces](#volume-traces)
  - [FAT, exFAT and UDF writers](#fat-exfat-and-udf-writers)
  - [NTFS writer](#ntfs-writer)
  - [FormatEx volumes](#formatex-volumes)
  - [The NTFS 3.1 upgrade](#the-ntfs-31-upgrade)
  - [The NTFS journal](#the-ntfs-journal)
  - [4K-native drives](#4k-native-drives)
  - [FFU images](#ffu-images)

## Safety rules

These rules apply to every tool on this page.

1. **Never write to a real disk.** Never point any of the tools on this page at one.
2. **Never run the helper, or any other tool on this page, as root.** Do not use `sudo`. Your own user cannot open
   a real internal or USB disk, and this is the safety net.
3. **Use only sparse disk images that you attach yourself.** See [Sparse disk images](#sparse-disk-images).
4. **Check that `diskN` is a disk image before every run.** It must be the `diskN` that `diskutil image attach`
   printed, and `diskutil info diskN` must show `Protocol: Disk Image` and `Virtual: Yes`.
5. **Pass `allowVirtual`.** `"allowVirtual": true` in the job admits a disk image as the target, and lets the
   helper write it without root. For the debug app, `MACRUFUS_ALLOW_VIRTUAL=1` runs the helper on a disk image
   target without the administrator prompt.
6. **Eject and delete the image afterwards.**

## Unit tests

```sh
swift test
scripts/test-x86_64.sh        # the x86_64 build of the tests, under Rosetta 2 on Apple silicon
```

The `RufusCoreTests` suite covers the UI rules, image scanning, partitioning, boot record selection, hashing,
localization and the Windows font metrics.

### Tests that need extra inputs

The tests below need extra inputs. Without them, they are skipped.

| Tests | Needs |
|---|---|
| Tests that build an ISO: synthetic ISO scans (`ISOScanTests`), WIMs inside an ISO (`WimInsideISOTests`, including a sparse ISO 9660 image with a multi-extent `install.wim` of 4 GB or more), and some parser, untrusted-image and volume writer tests | `mkisofs` at `/opt/homebrew/bin/mkisofs` (`brew install cdrtools`) |
| Tests that run the helper, such as `HelperEntryTests` and `VolumeWriterTests` | The `macrufus-helper` executable built next to the tests |
| Real image scans (`RealISOTests`) | `MACRUFUS_TEST_ISOS=<dir>`, a directory with any of `alpine.iso`, `debian.iso`, `tinycore.iso`, `ReactOS-0.4.16-i386.iso` and `win11.iso` |
| `writeSampleUnattend` | `MACRUFUS_XML_OUT=<file>`: writes a sample `unattend.xml` for end-to-end Windows jobs. `MACRUFUS_XML_FLAGS=<n>` selects other `UNATTEND_*` flags. |
| `RegistryHiveTests.realSystemHive` | `MACRUFUS_TEST_SYSTEM_HIVE=<Windows\System32\config\SYSTEM>`, for example extracted from a `boot.wim`. `MACRUFUS_TEST_HIVE_OUT=<file>` keeps the edited copy. |
| `BCDStoreTests.realTemplate` | `MACRUFUS_TEST_BCD_TEMPLATE=<Windows\System32\config\BCD-Template>` from an `install.wim`. `MACRUFUS_TEST_BCD_OUT=<file>` keeps the store. |

The real-image tests check values of specific releases: Alpine 3.25.0 standard x86_64, Debian 13, TinyCore,
ReactOS 0.4.16 and a Windows 11 24H2 x64 ISO. Other versions will differ, and that is expected.

```sh
MACRUFUS_TEST_ISOS=~/isos swift test --filter RealISOTests
```

## Sparse disk images

A sparse file attached without mounting behaves like a removable drive. It gets a `/dev/diskN` node that belongs to
you, so the helper can write it **without root**.

```sh
mkfile -n 8g test.img                                  # sparse: takes no space until written
diskutil image attach --noMount test.img               # prints /dev/diskN
# ... run a test against diskN ...
diskutil eject diskN
rm test.img
```

- Use `--noMount`, so that macOS leaves the image alone. The helper unmounts volumes itself, as on a real drive.
- 2 GB is enough for most Linux images. Windows images need 8 GB or more.

## Running the helper on an image

This runs the production entry point without the GUI. It is the same `FormatThread` that the GUI runs.

1. Build the debug executables:

   ```sh
   swift build
   ```

2. Scan the image and write a `FormatJob`. `--help` lists the options.

   ```sh
   H=.build/debug/macrufus-helper
   mkdir -p job
   $H --makejob alpine.iso job/j0.json
   ```

3. Fill in the target drive. The helper refuses any drive other than the one named in the job.
   `allowVirtual` lets the helper write a disk image without root.

   ```sh
   D=disk11                                          # what `diskutil image attach` printed
   SZ=$(diskutil info -plist $D | plutil -extract TotalSize raw -)
   MN=$(diskutil info -plist $D | plutil -extract IORegistryEntryName raw -)   # the DiskArbitration media name
   python3 - <<EOF
   import json
   j = json.load(open("job/j0.json"))
   j["device"] = {"bsdName": "$D", "size": $SZ, "mediaName": "$MN"}
   j["allowVirtual"] = True
   json.dump(j, open("job/job.json", "w"))
   EOF
   ```

4. Run the helper as the GUI runs it:

   ```sh
   $H --pipe < job/job.json > job/out.jsonl; echo "exit $?"
   ```

   Alternatively, pass the job file as an argument: `$H job/job.json`.

### Output and cancellation

- The helper prints one JSON message per line: `log`, `progress`, `info`, `done` and others. With `--pipe`, the
  first line is its pid.
- The exit status and the final `{"t":"done","code":…}` carry the Rufus error code. 0 is success.
- With `--pipe`, later lines on stdin are commands. This cancels a job after 2 seconds:

  ```sh
  ( cat job/job.json; sleep 2; echo cancel ) | $H --pipe
  ```

- When stdin is a socket, as from the GUI, its EOF or a failed message write also cancels: the GUI is gone.
  `HelperEntryTests.guiDeathCancels`, and a socket-pair script that closes its end in the middle of a write, cover
  this.

### Other kinds of jobs

**Non-bootable drive.** Edit the job JSON:

- `"bootType": 0`, `"imagePath": null`, `"imgReport": null`,
- the `fileSystem` raw value:

  | Value | File system |
  |---|---|
  | 0 | FAT16 |
  | 1 | FAT32 |
  | 2 | NTFS |
  | 3 | UDF |
  | 4 | exFAT |
  | 6 | ext2 |
  | 7 | ext3 |

**ESP toggle (Option+P, Rufus' Alt-P).** `"espToggle": ["", …]`, with the eight `ToggleEsp01`…`ToggleEsp08`
values, runs Option+P only.

- Test it on a 3 GB sparse image partitioned with `diskutil partitionDisk diskN GPT MS-DOS DATA 100%`. At this
  size, the image gets an EFI partition.
- The helper prints the settings it wants written as `setting` lines.

**Disc image copy (Option+O, Rufus' Alt-O).** `"saveImagePath": "<file>.iso", "saveImageType": "opticalISO"` runs
the raw copy of Option+O. Attach an ISO with `diskutil image attach --noMount` to stand in for a disc. Then
compare the result with the ISO using `cmp`.

### Checking the result

- Inspect the drive with `diskutil list diskN`, `fsck_msdos -n /dev/rdiskNs1`, `fsck_exfat -n …`, or by mounting
  it.
- Then boot it in QEMU. See [Booting the result in QEMU](#booting-the-result-in-qemu).

On a FAT32 volume without a label, `fsck_msdos` warns "Free space in FSInfo block is unset". This is expected:
Windows' FormatEx writes the FSInfo that way, and MacRufus copies it.

### Release builds and Rosetta

The release build behaves the same. The helper inside `build/MacRufus.app/Contents/MacOS/` can be run directly with
a job file.

In the universal app, run the x86_64 slices under Rosetta:

```sh
arch -x86_64 <app>/Contents/MacOS/macrufus-helper --pipe < job/job.json
arch -x86_64 <app>/Contents/MacOS/MacRufus      # logs "Notice: Running emulated on ARM64 platform"
```

Both slices must write the same bytes, apart from times, serial numbers and GUIDs.

### Windows To Go

Windows To Go needs NTFS and a Windows image with an `install.wim`, or the `.wim` itself.

- Use a sparse image of at least 32 GB (`mkfile -n 32g`).
- The applied system takes 8 GB or more of real disk space. An applied Windows 11 takes about 14.5 GB of the sparse
  image. The first boot adds about 1.5 GB.

```sh
MACRUFUS_XML_FLAGS=24 MACRUFUS_XML_OUT=job/unattend.xml swift test --filter writeSampleUnattend   # optional
$H --makejob windows.iso job/j0.json --fs ntfs --target uefi --gpt --wtg 1 \
   --unattend job/unattend.xml --flags 24                     # 24: OOBE privacy + internal drives offline
# fill in device and allowVirtual as above, run the helper, then before ejecting:
$H --wimcompare <install.wim> 1 /dev/rdiskNs3                   # every file present, same security descriptors
$H --fscat job /dev/rdiskNs1 1 EFI/Microsoft/Boot/BCD > BCD    # the store bcdboot would write
```

`--wtg INDEX` selects the WIM image (`winToGoIndex`) and the Windows To Go image option.

Boot the result in QEMU from `usb-storage`, with UEFI or BIOS and 3 GB of memory. Without hardware acceleration,
the first boot (specialize and OOBE) takes about 40 minutes. Windows sets up WinRE on its first boot, so
`recoveryenabled` is back on afterwards, as after Rufus' `bcdedit`.

## Helper debug commands

Debug builds of `macrufus-helper` accept extra commands. They are implemented in
`Sources/macrufus-helper/Debug/` and compiled out of release builds. They refuse to run as root. To list them:

```sh
.build/debug/macrufus-helper --help
```

| Command | Purpose |
|---|---|
| `--scan <image>` | Run ImageScanThread and print the report as JSON. |
| `--makejob <image> <job.json> [options]` | Scan the image and write an image-mode FormatJob: file system, target, GPT, persistence, unattend and more. |
| `--fullflow <jobdir> <diskN> <job.json>` | Run the production FormatThread, after the BootCheck downloads into `job.downloadDir`. |
| `--bootflow <jobdir> <diskN> <spec.json> [dir]` | Run FormatThread with a hand-written job. `dir` stands in for the ISO contents. |
| `--bootcheck <spec.json>` | Run the BootCheck downloads only (network). |
| `--fsformat …` | Partition and format one file system, and read the label back. Optionally copy a directory and set NTFS compression (Option+N, Rufus' Alt-N). |
| `--fsformatnode <jobdir> </dev/rdiskN> <fs> <clusterSize> <label> <hiddenSectors> [largeFAT32]` | Run FormatPartition() on a whole node with its sector size. For 4K-native drives, use `MACRUFUS_DEBUG_SECTOR_SIZE=4096`. |
| `--fswrite` / `--fsverify` | Write a deterministic file tree through a file system writer, then verify it. |
| `--fscopytree`, `--fscat`, `--ntfsreadlink`, `--ntfsfixup` | File system writer utilities. |
| `--ntfscompact <jobdir> </dev/rdiskNsM> <+\|path>...` | `+` enables volume compression (Option+N). A path runs `compact /u` on that file. |
| `--mkntfs <jobdir> </dev/rdiskNsM> <offset>` | Run the mkntfs fallback (NTFS 3.1) on any sector size. libntfs-3g compresses files on NTFS 3.x only. |
| `--wimcompare <wim> <index> </dev/rdiskNsM> [path...]` | Compare an applied Windows To Go volume with its WIM image (metadata only). |
| `--ntfsformatex`, `--udfformatex` | Write the NTFS or UDF volume that FormatEx writes, with the clock readings of a Windows-made volume. NTFS is upgraded to 3.1 unless `[upgrade 0]` is given. |
| `--refscheck <image or node> [offset]`, `--refsdump …` | Read a ReFS volume back (ReFSVolume). `--refscheck` verifies every checksum and table; `--refsdump` prints every table's rows. The offset defaults to the first ReFS partition. |
| `--refsformat <image file> <offset> <bytes> <clusterSize> <label> [sectorSize] [1]` | Write FormatExReFS' volume into an image file at a byte offset. `1`: the root is not content indexed. Check the result in Windows: mount it, run `fsutil fsinfo refsinfo` and `chkdsk /scan`, and write and read back files across a remount. |
| `--refsaddfile <image file> <offset> <name> <source file> [unix time]` | Add a file to the root of a FormatExReFS volume in an image file, as SetAutorun() does on a drive. |
| `--fsreplay <jobdir> </dev/rdiskNsM> <fs> <tracedir>` | Replay a recorded volume trace through the file system writer. See [Volume traces](#volume-traces). |
| `--partition`, `--dd`, `--badblocks`, `--saveimage` | Partitioning, DD writing or zeroing (or an FFU image), the bad blocks check, and saving to VHD, VHDX, FFU or ISO. |

A `--bootflow` spec names the boot type, file system and partition style by their raw values, plus the image report
fields that matter. For example, a FreeDOS drive:

```json
{"bootType": 2, "fs": 1, "style": "mbr", "label": "FREEDOS", "kb": "us", "cp": 437}
```

### Helper debug variables

These environment variables work in debug builds only.

| Variable | Effect |
|---|---|
| `MACRUFUS_DEBUG_VOLTRACE=<dir>` | Record a volume trace. See [Volume traces](#volume-traces). Not available as root. |
| `MACRUFUS_DEBUG_FAT_CODEPAGES=<OEM>,<ANSI>` | Set the code pages for short FAT names in the debug commands, for example `852,1250`. |
| `MACRUFUS_DEBUG_CLOCK=<unix time>[,<step>]` | Give the FAT and exFAT writers a clock that starts at that time and moves on by `step` seconds at every reading. With `TZ=UTC`, a replay then writes the same bytes every time. |
| `MACRUFUS_DEBUG_SECTOR_SIZE=4096` | Make a disk image stand in for a 4K-native drive. See [4K-native drives](#4k-native-drives). |
| `MACRUFUS_DEBUG_FIXED_MEDIA=1` | Format as for a fixed drive instead of a removable one. |
| `MACRUFUS_NTFS_TRACE=1` | Send every libntfs-3g message to the log. |
| `MACRUFUS_FFU_COMPRESS=none` | Make `--saveimage … ffu` write an uncompressed FFU (FullFlash 2.0, like `dism /Capture-Ffu /Compress:None`) instead of the compressed default. |

## Recovery after a killed helper

On SIGTERM, SIGINT and SIGHUP, the helper unmounts the target and restores the UDF descriptors it changed.

After a SIGKILL or a crash, the next helper started on the same target cleans up. This applies to the production
entry point and to `--fsformat`, `--fswrite`, `--fsverify`, `--fscopytree` and `--fscat`. The helper:

- unmounts what was left mounted on a `macrufus-*` mount point,
- restores UDF volumes that are still claimed for writing,
- removes the private directories (`/private/tmp/macrufus-helper.<pid>.XXXXXX`) of helpers that no longer run,
  with the temporary files in them, after unmounting what is still mounted inside.

It leaves a directory alone if it still holds a mount, is not 0700, or is owned by another user. All of this is
logged.

To test it:

1. Start a `--pipe` job with an archive (`--makejob … --zip`).
2. While the helper logs `Extracting:` lines of the archive, stop it with `kill -9`.
3. Run a job on the same target again.

## GUI debug hooks

Debug builds of the app read the environment variables below (`Sources/MacRufus/Debug/DebugState.swift`).

### State and selection

| Variable | Effect |
|---|---|
| `MACRUFUS_ALLOW_VIRTUAL=1` | Run the helper on a disk image target without the administrator prompt. Disk images are listed in every build, as Rufus lists VHDs. |
| `MACRUFUS_DEBUG_STATE=<state>` | Open in a given state or dialog. See the list below. |
| `MACRUFUS_DEBUG_IMAGE=<path>` | The image to scan first, for the states that need one. |
| `MACRUFUS_DEBUG_LANG=<code>` | With `image`: pick that language in the language menu once the image is scanned, to see what a language change keeps. |
| `MACRUFUS_DEBUG_DEVICE=diskN` | The device to select. |
| `MACRUFUS_DEBUG_ONLY_DEVICE=diskN` | List only that attached disk image: no real drive and no other image. For GUI tests that post keys. |
| `MACRUFUS_DEBUG_BOOT`, `MACRUFUS_DEBUG_FS`, `MACRUFUS_DEBUG_NONBOOTABLE=1` | For `start`: the boot selection or file system entry (by prefix), or non-bootable. The log's `[debug] start with:` line shows what was selected. A file system the image does not allow is not picked. |
| `MACRUFUS_DEBUG_PARTITION`, `MACRUFUS_DEBUG_IMAGEOPTION` | For `start`: the partition scheme (`MBR`, `GPT`) or image option (`Windows To Go`) entry, by prefix. |
| `MACRUFUS_DEBUG_PERSIST_UNITS`, `MACRUFUS_DEBUG_PERSIST` | The persistence units index and the slider position. |
| `MACRUFUS_DEBUG_DUAL=1` | For `start`: Option+E (Rufus' Alt-E): dual UEFI/BIOS Windows media, FAT32 with a split `install.wim`. |
| `MACRUFUS_DEBUG_FAILJOB=1` | Send the helper a target it cannot open, to test the error path. |

A state is applied by the first window only, not again after a relaunch.

The values of `MACRUFUS_DEBUG_STATE`:

- **Main window:** `image`, `advanced`, `running`, `done`, `error`, `cancelled`, `start`, `cancelprompt`, `list`,
  `notify`.
- **Dialogs:** `wue`, `about`, `license`, `policy`, `firstrun`, `log`, `lang`, `hash`, `isohybrid`, `badblocks`.
- **`checknow`:** Check Now of the update policy.
- **`fido`:** the ISO download dialog.
- **`select`:** the SELECT open panel. **`selectmenu`:** the SELECT split button menu.
- **`editmenu`:** the edit context menu of the log, with a word selected. With `MACRUFUS_DEBUG_EDITMENU=label`,
  the menu of the label edit instead.
- **`tooltip`:** a control's tooltip. See `MACRUFUS_DEBUG_TOOLTIP`.

### Prompts and timing

| Variable | Effect |
|---|---|
| `MACRUFUS_DEBUG_AUTOCONFIRM=1` | Answer every prompt with its positive button, and echo the log to stdout. |
| `MACRUFUS_DEBUG_KEEPCLOSE=1` | With AUTOCONFIRM: leave the completion notification open. |
| `MACRUFUS_DEBUG_CHOICE=<n\|last>` | With AUTOCONFIRM: the choice a selection prompt gets instead of the first (1-based). For example, `last` selects DD in the ISOHybrid prompt. |
| `MACRUFUS_DEBUG_WUE=<flags>` | With AUTOCONFIRM: answer the Windows User Experience dialog with these `UNATTEND_*` bits (decimal or `0x` hex) instead of its preselected options. |
| `MACRUFUS_DEBUG_USERNAME=<name>` | Replace the prefilled account name in the Windows User Experience dialog. Also works without AUTOCONFIRM, for screenshots. |
| `MACRUFUS_DEBUG_CANCELAFTER=<s>` | For `start`, `running` and `fido`: press CANCEL after that many seconds. The prompt stays up unless AUTOCONFIRM answers it. For `image`: that many seconds after the scan of `MACRUFUS_DEBUG_IMAGE` starts, log whether a quit request is refused, then press CLOSE, which cancels the scan. In the new version dialog, with AUTOCONFIRM: press Abort that many seconds into the download. |
| `MACRUFUS_DEBUG_DONEAFTER=<s>[,error\|cancelled]` | For `running`: the operation completes after that many seconds, also while a prompt is up. |
| `MACRUFUS_DEBUG_STDOUT=1` | Echo the log to stdout. AUTOCONFIRM does this too. |

### Updates and downloads

| Variable | Effect |
|---|---|
| `MACRUFUS_DEBUG_UPDATE_URL=<url>/` | The server of the version files and `Fido.ver`, instead of `RufusUpdateCheck.serverURL`. |
| `MACRUFUS_DEBUG_DBX_URL=<url>/` | Replaces `https://api.github.com/` in the DBX update check, for both the commits query and the download. |
| `MACRUFUS_DEBUG_SAVEDIR=<dir>` | Save the update and ISO downloads there, without the save panel. |
| `MACRUFUS_DEBUG_UPDATE_KEY=<hex>` | Replace the update signing key with the modulus of a test key, for version files and DMGs signed with a throwaway key. Get the modulus with `openssl rsa -pubin -noout -modulus`, with or without the `Modulus=` prefix. |
| `MACRUFUS_DEBUG_UPDATE_STEP=<s>` | With AUTOCONFIRM: the new version dialog presses Download, then Launch, that many seconds apart. The default is 1. |
| `MACRUFUS_DEBUG_FIDO=<n>[,<version>]` | With `fido`: pick the version (by index), then press Continue n times. Up to 4 presses reach the architectures and never press Download. 5 also presses Download, but only when `MACRUFUS_DEBUG_FIDO_DOWNLOAD=1` is set. |
| `MACRUFUS_DEBUG_FIDO_ARCH=<arch>` | The architecture Fido preselects, for example `x64`, instead of the one the app runs as (`ARM64`, or `x64` on Intel and under Rosetta). |
| `MACRUFUS_DEBUG_FIDO_URL=<url>` | With `fido`: the dialog returns this link at once, so the ISO download runs on a local test file. |

### Drop-downs, keys and appearance

| Variable | Effect |
|---|---|
| `MACRUFUS_DEBUG_DROPDOWN=<combo>[:<item>]` | Once the state is set up, open a main window drop-down (`device`, `boot`, `imageoption`, `units`, `partition`, `target`, `fs`, `cluster`, `passes`), optionally with another item highlighted. With `fido`, the value is a number n instead: after the `MACRUFUS_DEBUG_FIDO` presses, open the drop-down list of combo n (0 is Version). |
| `MACRUFUS_DEBUG_DROPDOWN_MAX=<n>` | Show at most n items in an open drop-down, to see its scroll bar. |
| `MACRUFUS_DEBUG_TOOLTIP=<control>` | With `tooltip`: `device`, `boot`, `select`, `target`, `start`, `lang`, `label`, `advanced`, `csm` or `status`. A disabled control shows no tooltip, as on Windows. |
| `MACRUFUS_DEBUG_THEMEFLIP=<s>` | Switch between light and dark that many seconds after launch, as a live change of the macOS appearance does. This also works while a dialog is up, for example with `about` or `policy`. |
| `MACRUFUS_DEBUG_KEYS=<key>,…` | Once the state is set up, send these keys to the main window one by one, and print the status text after each. Each key is sent when no operation runs. See the key syntax below. |
| `MACRUFUS_DEBUG_FOCUSLOG=1` | Print `[focus] <window title>: <control id>` whenever the keyboard focus moves in a window, and `[beep] <window title>: <key>` for a key that no control takes. See [Checking the keyboard](#checking-the-keyboard). |

`MACRUFUS_DEBUG_KEYS` accepts:

- `[ctrl-][alt-]<character>`: cheat keys. `ctrl-` is Control and `alt-` is Option. For example, `ctrl-alt-f` is
  Control+Option+F, and `alt-+` is Option with +,
- `hdd`: a click on **List USB Hard Drives**,
- `drop=<path>`: an image dropped on the window,
- `wheel=<combo>:<lines>`: the mouse wheel over a closed drop-down. Combo names are as in
  `MACRUFUS_DEBUG_DROPDOWN`. Positive values scroll away from the user.

### Checking the keyboard

With `MACRUFUS_DEBUG_FOCUSLOG=1`:

- `[focus]` lines name rufus.rc IDs, `IDC_MULTI_TOOLBAR[n]` for a toolbar button, or `(window)` when no control has
  the focus.
- Post Tab, Shift+Tab and arrow keys to the app (`CGEvent.postToPid`) to check the tab order and the initial focus
  of each dialog.
- The keyboard handling does not depend on the macOS Keyboard navigation setting, so test with that setting off.
- `[beep]` lines mark keys where macOS plays the alert sound: an Option key without a mnemonic, or a cheat key
  while an operation runs. Windows' dialog manager beeps for the same keys, pressed with Alt.

### An unattended run

An end-to-end run of the GUI on an attached image:

```sh
MACRUFUS_ALLOW_VIRTUAL=1 MACRUFUS_DEBUG_DEVICE=disk11 MACRUFUS_DEBUG_IMAGE=$PWD/alpine.iso \
MACRUFUS_DEBUG_STATE=start MACRUFUS_DEBUG_AUTOCONFIRM=1 .build/debug/MacRufus
```

### Settings in test runs

- The debug app stores its settings under the `MacRufus` defaults domain. The release app uses
  `io.github.leventehogger.macrufus`.
- Command-line defaults override the settings for one run, for example `-Locale en-US` or `-DarkMode 1`.
  `DarkMode` is 0 to follow the system, 1 for dark and 2 for light.
- A run with such an override is a test run. In a debug build, so is a run with any `MACRUFUS_DEBUG_*` variable.
- The settings of a test run are volatile, and nothing it changes is saved. Screenshot runs therefore never touch
  the user's choices.
- Do not use `defaults write` on either domain for tests.

### Compared with Rufus in Windows 11

Rufus 4.16 ARM64 and Fido 1.72 were driven key by key in a Windows 11 ARM64 VM: QEMU, with input through QMP and a
`usb-audio` device recording to a WAV file to hear `MessageBeep`. MacRufus was driven the same way, with
`MACRUFUS_DEBUG_FOCUSLOG=1` and keys posted to its process. Keys are named below as on the Mac: Rufus' Alt is
Option, and Ctrl is Control. These were compared, and they match:

- **Windows User Experience dialog**, with a Windows 11 ISO (build 26300):
  - the nine rows and their defaults, and the focus on OK,
  - Tab and Shift+Tab: OK, Cancel, the first choice, and the username edit after its checkbox,
  - the arrow keys: Down from the local account row goes into the username edit, whose text is selected. Down in
    the edit stays there. Space in the edit types a space,
  - Space on a choice,
  - the "SILENTLY erase disk" row with the edition list, which preselects the second edition. It appears after the
    privacy row once the username, regional and privacy rows are checked.
- **Fido without a network:**
  - the first state: Windows 11, Continue and Close, nothing focused,
  - Return and Esc do nothing until a button has the focus,
  - Tab cycles through Continue, Close/Back and the list,
  - Return on Continue walks through the stages, with the focus kept on Continue,
  - the error at the Microsoft request: "Error: The remote name could not be resolved: 'vlscppe.microsoft.com'" in
    the title, and a message box. After it, the edition list and Continue are usable again.

  To run MacRufus offline, use `sandbox-exec` with a profile that denies `network-outbound` and the
  `com.apple.dnssd.service` lookup.
- **Mouse wheel on drop-downs:** over a closed Win32 drop-down, one item per notch, with or without the focus. The
  focus and the tooltip stay where they are. Over Fido's lists, the wheel works only while the list has the
  keyboard focus.
- **F4 and Option+Down/Up** (Rufus' Alt+Down/Up) open and close a drop-down. The arrow keys on a closed drop-down
  change the selection.
- **Option keys** (Rufus' Alt keys): a cheat key acts silently. Any other Option key beeps (`[beep]` lines in the
  focus log). While an operation runs, every Option letter beeps, because the cheat keys are off. Option with +
  or - still works.
- **Tooltips** appear after about half a second. They hide after 5 seconds, or after 10 or 30 seconds for the
  controls that Rufus gives longer durations. The target system tooltip stays for 30 seconds.

## Update check

`Fido.ver` is read at launch. The DBX and update checks run 15 seconds later, unless the update policy disables
them.

To test against a local server:

1. Serve a test tree:

   ```sh
   python3 -m http.server 8765 --bind 127.0.0.1
   ```

2. Point `MACRUFUS_DEBUG_UPDATE_URL`, and `MACRUFUS_DEBUG_DBX_URL` if needed, at it.
3. Sign the version files and downloads with `scripts/sign-update.sh`. Otherwise the check stops at the signature,
   as it should.

Useful settings on the command line:

| Option | Effect |
|---|---|
| `-VerboseUpdateCheck 2` | Log every step. |
| `-UpdateCheckInterval 86400 -LastUpdateCheck 0` | Make the check due. Negative values need plist syntax: `-UpdateCheckInterval '<integer>-1</integer>'`. |
| `-CheckForBetas 1` | Add the beta channel. |

With `CFFIXED_USER_HOME=<dir>`, the downloaded DBX files go to `<dir>/Library/Application Support/MacRufus` instead
of the user's folder.

```sh
MACRUFUS_DEBUG_STDOUT=1 MACRUFUS_DEBUG_UPDATE_URL=http://127.0.0.1:8765/ \
MACRUFUS_DEBUG_DBX_URL=http://127.0.0.1:8765/ CFFIXED_USER_HOME=/tmp/mr-home \
.build/debug/MacRufus -UpdateCheckInterval 86400 -LastUpdateCheck 0 -VerboseUpdateCheck 2
```

HTTP errors from the server, such as 404 while the repository is private, and network errors end the check
quietly, as in Rufus. The app writes log lines and shows "Updates: Unable to access version data" for 3 seconds. It
shows a dialog only for Check Now.

### Self-update end to end

**Launch** in the new version dialog replaces the running app bundle with the one in the downloaded DMG
(`MacRufusSelfUpdate` in `RufusCore/Update.swift`). It therefore needs an installed app bundle. The bare
`.build/debug/MacRufus` falls back to opening the DMG in Finder.

1. **Build test bundles.** `$S` is a scratch folder. Never use `/Applications`.

   ```sh
   # debug build, Info.plist version 1.0.0, id io.github.leventehogger.macrufus.test
   scripts/build-app.sh --test 1.0.0
   ditto build/MacRufus.app $S/Apps/MacRufus.app
   scripts/build-app.sh --test 1.0.1 && scripts/make-dmg.sh --skip-build    # build/MacRufus-1.0-1.dmg
   ```

   - Test bundles are universal unless `--flavour arm64` or `--flavour x64` is given.
   - An app installs only an update of its own flavor, and reads `macrufus_mac_<flavour>.ver` (`universal`,
     `arm64`, `x64`).
   - A test bundle reports the version in its Info.plist (`MacRufusTestVersion`, read by debug builds only).
   - A test bundle has its own bundle identifier, so its settings never reach `io.github.leventehogger.macrufus`.

2. **Sign with a throwaway key.** Sign the DMG and a `.ver` that offers 1.0.1:

   ```sh
   openssl genrsa -out $S/key.pem 2048
   MACRUFUS_SIGNING_KEY=$S/key.pem scripts/sign-update.sh -o $S/srv/update …
   ```

   `-o` puts the DMG's signature in the update directory of the test server, where the app fetches
   `<DMG name>.sig`. It never goes into the repository's `update/`.

3. **Serve the files and start the old bundle.** Start it with `open`, so that it runs as its own application, as
   after a double-click:

   ```sh
   open -n -a $S/Apps/MacRufus.app -o $S/out.log \
     --env MACRUFUS_DEBUG_STATE=checknow --env MACRUFUS_DEBUG_AUTOCONFIRM=1 --env MACRUFUS_DEBUG_STDOUT=1 \
     --env MACRUFUS_DEBUG_UPDATE_URL=http://127.0.0.1:8765/update/ --env MACRUFUS_DEBUG_SAVEDIR=$S/dl \
     --env "MACRUFUS_DEBUG_UPDATE_KEY=$(openssl rsa -in $S/key.pem -pubout | openssl rsa -pubin -noout -modulus)" \
     --env MACRUFUS_DEBUG_UPDATE_STEP=3 --env CFFIXED_USER_HOME=$S/home
   ```

   To run the x86_64 slice of a universal bundle, start it with
   `arch -x86_64 $S/Apps/MacRufus.app/Contents/MacOS/MacRufus` and the same variables. `open --arch x86_64`
   instead of `open` also works.

4. **Check the log.** It shows the download, `Attached …`, `Found MacRufus.app 1.0.1 …`, `Replaced …`,
   `Detached …` and `Started … (pid N)`. The old process exits, and the new one opens as "MacRufus 1.0.1". In
   debug builds, the new instance gets the `MACRUFUS_*` variables and `CFFIXED_USER_HOME` of the old one.

5. **Test the other paths:**
   - a `.ver` or DMG whose `.sig` does not match,
   - a server that announces a longer file than it sends,
   - a `.ver` with the same or an older version,
   - a read-only folder (`chmod 555 $S/Apps`), or the app started from its attached DMG: both fall back to Finder,
   - `MACRUFUS_DEBUG_CANCELAFTER` (Abort) with a slow server,
   - a DMG whose signature is missing from the update directory,
   - a DMG of another flavor. **Launch** then logs `'MacRufus.app' is arm64 only, not universal as this one`.

**Unit tests.**

- `swift test --filter SelfUpdateTests` covers the install itself, on fake bundles.
- This checks a DMG made by `scripts/make-dmg.sh` and signed by `scripts/sign-update.sh`. The signature is taken
  from `update/`, or from `MACRUFUS_TEST_RELEASE_SIG=<file>`:

  ```sh
  MACRUFUS_TEST_RELEASE_DMG=<dmg> MACRUFUS_DEBUG_UPDATE_KEY=<modulus> swift test --filter releaseDMGIsInstallable
  ```

### Fido

`MACRUFUS_DEBUG_STATE=fido MACRUFUS_DEBUG_FIDO=4` walks through Fido's stages against Microsoft's servers. It sends
only the requests that list releases, languages and links.

- Do not press Download in tests, because it fetches a full ISO. Use `MACRUFUS_DEBUG_FIDO_URL` with a local file
  instead.
- To check a downloaded Fido script, with its `.sig` next to it, run the command below. It checks Rufus' signature,
  the Bled decompression and what the port reads from the script.

  ```sh
  MACRUFUS_TEST_FIDO_LZMA=<Fido.ps1.lzma> swift test --filter realScript
  ```

## Booting the result in QEMU

Install QEMU with `brew install qemu`. Boot the image as a USB stick on an emulated xHCI controller:

- Use `snapshot=on`, so that the image itself is not modified.
- Use `-cpu max`. Recent kernels need x86-64-v2 or newer.

BIOS:

```sh
qemu-system-x86_64 -cpu max -m 2048 \
  -device qemu-xhci -device usb-storage,drive=u,bootindex=0 \
  -drive file=test.img,format=raw,if=none,id=u,snapshot=on
```

UEFI, with the edk2 firmware that QEMU ships:

```sh
qemu-system-x86_64 -cpu max -m 2048 \
  -drive if=pflash,format=raw,readonly=on,file=$(brew --prefix qemu)/share/qemu/edk2-x86_64-code.fd \
  -device qemu-xhci -device usb-storage,drive=u,bootindex=0 \
  -drive file=test.img,format=raw,if=none,id=u,snapshot=on
```

Detach the image (`diskutil eject diskN`) before you boot it, so that macOS does not mount it in the meantime.

For scripted runs, add `-display none -monitor unix:q.sock,server,nowait`. Take screenshots with the monitor's
`screendump` command.

## Boot matrix

`scripts/bootmatrix/` writes an image the way the GUI does, and boots the result headless, one VM at a time.

| Script | What it does |
|---|---|
| `write.sh TARGET.img SIZE_GB ISO\|none [MACRUFUS_DEBUG_*=…]` | Creates a sparse image, attaches it, checks that the device is that image, and runs the debug app in the `start` state with AUTOCONFIRM. The app's log goes to `TARGET.log`. Its `[debug] start with:` line shows the selections actually used. |
| `boot.py TARGET.img MODE OUT --wait S --match REGEX` | Boots the image with `snapshot=on`. MODE is `bios`, `uefi`, `sb` or `arm64`. It takes a QMP screendump every `--every` seconds, reads it with macOS Vision OCR, and stops when the screen or the serial log matches. |
| `qmpctl.py OUT shot\|keys\|type\|typehu\|reset-esc\|hmp …` | Drives the running VM, for example Windows Setup pages or the edk2 shell. |

Because `write.sh` runs the app, the job comes from `AppController`: the boot check, the WUE dialog, downloads and
label rules. `--makejob` skips all of these.

```sh
B=scripts/bootmatrix
$B/write.sh /tmp/t/deb.img 8 debian.iso MACRUFUS_DEBUG_PARTITION=GPT MACRUFUS_DEBUG_FS=NTFS
$B/boot.py /tmp/t/deb.img uefi /tmp/t/deb_uefi --wait 600 --match "Graphical install"
rm /tmp/t/deb.img
```

### Settings for specific images

| Case | What to set |
|---|---|
| ISOHybrid prompt | `MACRUFUS_DEBUG_CHOICE=last` answers it with DD. |
| Windows media | `MACRUFUS_DEBUG_WUE` picks the WUE options. For example, `0x6D`: bypass, no online account, no data collection, local account, regional settings. |
| Windows To Go | Needs about 16 GB of real disk space. `--nosnap` keeps the first boot's writes in the image, so that you can check it afterwards. |
| FAT32 with an `install.wim` over 4 GB | Needs `MACRUFUS_DEBUG_DUAL=1` (Option+E). Rufus offers FAT32 for such an image only then (`IS_FAT32_COMPAT`, rufus.h). |
| ReactOS | Needs `--usb usb-ehci --smp 1 --mem 1024`. |
| `sb` mode | Needs a vars file with Microsoft's keys enrolled and Secure Boot on, passed in `SBVARS`. Make it once with virt-firmware (`pip install virt-firmware`), as shown below. |

```sh
virt-fw-vars --input $(brew --prefix qemu)/share/qemu/edk2-i386-vars.fd --output sbvars.fd \
  --enroll-microsoft --microsoft-db all --microsoft-kek all --secure-boot
```

### Results of the last full run

Rufus 4.16 port, December 2026. Every image was written through the GUI path.

| Image | Settings | Boot | Result |
|---|---|---|---|
| Alpine 3.25 | MBR FAT32 / GPT FAT32 / DD / FAT32 on 64 GB | BIOS, UEFI | login prompt |
| Alpine | NTFS (MBR, GPT) | BIOS, UEFI | Syslinux / UEFI:NTFS boot; Alpine's initramfs and GRUB cannot read NTFS (same with Rufus) |
| Alpine | GPT FAT32 | UEFI Secure Boot | refused (unsigned loader): Secure Boot is enforced |
| Debian 13 netinst | MBR, GPT, DD, NTFS MBR/GPT, persistence 2 GB | BIOS, UEFI | installer menu |
| Debian 13 netinst | GPT FAT32 | UEFI Secure Boot | GRUB menu (shim chain) |
| Debian 13 live | persistence, MBR/BIOS and GPT/UEFI | BIOS, UEFI | a file written before a reboot is still there |
| TinyCore | MBR FAT32, DD, FAT32 on 64 GB | BIOS | desktop; NTFS is refused (Syslinux 4) as in Rufus |
| ReactOS 0.4.16 | MBR FAT32 | BIOS | first setup page |
| FreeDOS | MBR FAT32 | BIOS | `C:\>` with the keyboard layout set |
| Non bootable | MBR FAT32 | BIOS | no boot code (as expected) |
| Windows 11 x64 | GPT NTFS + UEFI:NTFS, WUE | UEFI, UEFI Secure Boot | Setup to the disk page, no "can't run" page; LabConfig keys in boot.wim, `$OEM$` unattend |
| Windows 11 x64 | MBR NTFS, WUE | BIOS | Setup to the disk page |
| Windows 11 x64 | Option+E FAT32, split `install.swm`, WUE | BIOS, UEFI, UEFI Secure Boot | Setup to the disk page |
| Windows 11 ARM64 | GPT NTFS + UEFI:NTFS, WUE | arm64 UEFI (HVF) | Setup to the disk page |
| Windows To Go x64 (Windows 11 Home, 26300) | GPT NTFS, WUE defaults (bypass online account, internal drives offline) | UEFI, `usb-storage` | first boot (~40 min under TCG) to the OOBE region page; at Shift+F10: SanPolicy 4, `san` Offline Internal, a blank AHCI disk Offline, PortableOperatingSystem 1, BypassNRO 1 |
| Windows To Go x64 | MBR NTFS (+ UEFI:NTFS), WUE defaults | BIOS, `usb-storage` | same: OOBE region page, the blank disk Offline; "I don't have internet" offered |
| Windows To Go x64 | GPT NTFS, WUE `0x7C` (local account, no data collection, regional settings) | UEFI, `usb-storage` | region, keyboard, privacy and account pages skipped; network page ("I don't have internet"), then the desktop as the local account (administrator, Windows To Go notice); one transient "Why did my PC restart?" page on the first try, Next retried OOBE (a Windows/TCG timing issue: the answer file is Rufus' own) |

## Comparing volumes with Windows

MacRufus writes volumes itself instead of using Windows. Each layout was therefore compared with what Windows
writes. This section records how, so that the comparisons can be repeated.

### Volume traces

`MACRUFUS_DEBUG_VOLTRACE=<dir>` records every call that the flow makes on a FAT, exFAT, UDF or NTFS volume writer.
This includes directories, files with their sizes, contents, times and attributes, symlinks, renames and deletes.

- The calls go to `<dir>/trace.txt`, and file contents to `<dir>/payload.bin`.
- Contents of files over 64 MB are not recorded.

The `F` line of a file ends in a letter that says how the file was created and written:

| Letter | Meaning | How `--fsreplay` writes it |
|---|---|---|
| `p` | Created with its size (`CreatePreallocatedFile()`) | As recorded |
| `n` | Created without a size (`CreateFile()`, then `WriteFile()` per call) | In 64 KB calls |
| `s` | A CRT stream | In 4 KB calls |
| `w` | Written with one call per `W` line | One call per `W` line |

`w` reproduces syslinux.c's `WriteFile()` calls. To use it, edit the `F` line of `ldlinux.sys` to `w`, and split
its `W` line into the system file and the 1 KB ADV. This matches what the WinPE replayer does.

On NTFS, an `A` line (the `CreateFile()` attributes) is applied where it stands, after the file is closed, as the
flow does.

**Comparing with WinPE.**

1. `--fsreplay` replays the trace on a volume that the helper formatted.
2. A small Win32 program replays the same trace in WinPE on a copy of that volume. It uses the calls Rufus makes:
   `CreateFile`, `SetEndOfFile`, `WriteFile`, `SetFileTime`, `SetFileAttributes`, `MoveFileEx` and `DeleteFile`.
3. The two volumes are compared entry by entry.

### FAT, exFAT and UDF writers

The comparison covers short names, NT case flags, entry order, times, attributes, cluster allocation, FSInfo, the
exFAT bitmap, FAT and stream extensions, and the UDF descriptors.

**Short names** depend on the code pages (`FATNames.CodePages`), which come from the Mac's region.

- WinPE's system locale must be that region's for the comparison.
- `MACRUFUS_DEBUG_FAT_CODEPAGES` sets the code pages for the debug commands.
- Short names were measured on Windows 11 (build 26300), with hu-HU and en-US as the system locale
  (`Set-WinSystemLocale` and a restart).
- The test set was 117 names with accented, symbol, Greek, Cyrillic, CJK and full-width characters. They were
  created in the order that `--fscopytree` writes them. `FATNamesTests.measuredShortNames` keeps a selection.
- The conversion tables come from `scripts/measure-codepages.ps1`, run on Windows. It calls `WideCharToMultiByte()`
  for every character. `scripts/gen-fat-codepages.py` turns the result into `FATCodePageData.swift`.

**Unit tests.**

- `VolumeWriterTests` formats sparse images with `--fsformat`. It writes them with `--fsreplay` and with a
  production `--pipe` job. It checks the result with `--fscat`, `--ntfsfixup` and macOS' `fsck_msdos -n` and
  `fsck_exfat -n`.
- `FATWriterBytesTests` replays a seeded trace on FAT12, FAT16, FAT32 and Large FAT32. The trace has hundreds of
  files in one directory, generated short names, deletes, renames and short name lookups. A second case is a
  directory with another system's leftovers: orphaned long name entries and a used slot past the end.
- `FATWriterBytesTests` compares a SHA-256 of each volume with the one the writer produced before it had a
  directory index. A change to the FAT writer that is not meant to change its output must keep these hashes.

### NTFS writer

Volumes written through libntfs-3g are compared the same way, record by record:

- attributes and their instances,
- security IDs,
- file name attributes and sizes,
- index entries and B-tree layout,
- record numbers and cluster runs,
- the bytes after each record's end.

Times, LSNs, update sequence numbers and the serial number are masked. `NTFSWriteTests` keeps the measured results.

ntfs.sys' MFT zone (from `fsutil fsinfo ntfsinfo`) and its index block splits were measured with two sets: a
directory of names of random length created in random order, and preallocated files that reach the MFT.

### FormatEx volumes

FAT, exFAT, NTFS and UDF volumes are compared with Windows' FormatEx:

1. A small console program calls `fmifs.dll` FormatEx with Rufus' parameters, on hot-plugged USB disk images (QEMU
   monitor `device_add usb-storage`).
2. It reads the raw volume back at `FCC_DONE`, before Windows mounts it.
3. The `--ntfsformatex` or `--udfformatex` volume of the same size, label and times must match it sector by
   sector.

NTFS is written with `[upgrade 0]` for this comparison. It differs only in its serial number, and in the
`$LogFile` restart pages and `$TxfLog` blocks that ntfs.sys writes when FormatEx mounts the new volume.

The helper-written volumes are then checked in WinPE with `chkdsk`, `fsutil fsinfo ntfsinfo` and
`certutil -hashfile`.

### The NTFS 3.1 upgrade

ntfs.sys' upgrade from NTFS 1.2 to 3.1 (`FormatExNTFSUpgrade.swift`) is measured on the same volumes:

1. Write the 1.2 volume with `[upgrade 0]` onto a disk image.
2. Keep an APFS clone of it (`cp -c`).
3. Hot-plug the image into WinPE, which upgrades the volume when it mounts it.
4. Dismount it (`FSCTL_LOCK_VOLUME` and `FSCTL_DISMOUNT_VOLUME`) before Windows writes anything else.
5. Run `--ntfsformatex` with the clone's parameters. It writes the upgraded volume.

The result must match Windows' everywhere except in:

- the timestamps,
- `$LogFile` and the LSNs,
- the GUIDs, whose node is the virtual network card's,
- the `$TxfLog.blf` symbols that depend on the volume's number (`HarddiskVolumeN`). `--ntfsformatex` writes
  `FormatExNTFS.txfVolumeNumber`, which is 5. A freshly started Windows 11 gave a USB drive's new partition that
  number, whether the drive was blank or partitioned before.

Coverage:

- Volumes of 7 MB to 256 GB with 4 KB to 64 KB clusters were compared this way. `FormatExNTFSUpgradeTests` keeps
  their cluster allocation.
- Clusters of 512 bytes to 2 KB were compared with `format /Q` of the same 1 GB partition in Windows 11 (build
  26300). The MFT bitmap takes 8 KB there. On 512-byte clusters, `$SDS` grows by one cluster after `$TxfLog.blf`.
- Partitions of 7.3 MB to 10.4 MB were bisected. TxF keeps `$TxfLog.blf` without containers once 4,258,816 bytes
  are free without it. This is an 8,167,424-byte partition with 4 KB clusters, or 8,159,232 bytes with 1 KB
  clusters. TxF adds containers above 10.4 MB.
- Windows' CLFS driver bugchecks (0xC1F5) on a log without containers whose clients name LSNs. That log is
  therefore kept byte for byte.

**Removable and fixed media** differ in byte 0x26 of the boot sector and in the root's security descriptor.
`MACRUFUS_DEBUG_FIXED_MEDIA=1` formats as for a fixed drive. On fixed media, Windows also adds `$Repair:$Corrupt`
and `$Verify` when it mounts the volume.

### The NTFS journal

The `$LogFile` that MacRufus writes is the clean journal that Windows leaves after the upgrade mount:

- restart pages with the clean flag,
- a checkpoint at page 19, placed by MacRufus, so that Windows' next mount starts a new sequence at page 4, as it
  does on its own volumes.

To check it:

1. Mount a helper-written volume in Windows.
2. Compare the restart pages and the first log pages with those of a Windows-made volume after the same mount. The
   sequence numbers, and the LSNs in the MFT records, follow from the page.
3. Run `chkdsk /scan`.
4. Mount the volume with NTFS-3G, which does no journal recovery, and with macOS.

### 4K-native drives

Every FormatEx layout was first measured on 512-byte sectors: FAT12/16, FAT32 and exFAT (`FormatEx.swift`), NTFS
(`FormatExNTFS.swift`) and UDF (`FormatExUDF.swift`). So was format_fat32.c's Large FAT32 in Rufus.

**Simulating a 4K-native drive.** macOS cannot attach a disk image with 4K sectors. In debug builds,
`MACRUFUS_DEBUG_SECTOR_SIZE=4096` makes a disk image stand in for a 4K-native drive:

- `RawDevice` reports 4096-byte sectors and refuses I/O that is not aligned to them, as such a drive does.
- The C libraries (mkntfs/NTFS-3G, ms-sys, libfat) open the node themselves, so their I/O is not checked.
- `--fsformatnode` formats the whole node, without a partition table, because the kernel would read a table in
  512-byte LBAs.
- `--fswrite` and `--fsverify` read the volume back through its writer instead of mounting it.

**What was verified this way.** FAT16, FAT32, Large FAT32, exFAT, NTFS and UDF were formatted, filled with 200 to
300 MB in 300 to 400 files, and verified:

- FAT: `fsck_msdos -n` is clean.
- exFAT: an independent parser checked the boot checksums, backup region, FAT, bitmap and entry set checksums.
- NTFS: `--ntfsfixup`.

**Unit tests.** The partition tables in 4096-byte LBAs are tested by `PartitionPlanFourK`. The layouts are tested
by `FormatExTests.fourKSectorBootSignatures`, `FileSystemParamsTests.largeFAT32FourKSectors`,
`FormatExNTFSTests.fourKSectorLayoutMatchesWindows` and `FormatExUDFTests.fourKBlocks`.

**Comparison with Windows.** Windows 11 (build 26300) ran under QEMU with a 4096-byte-sector NVMe disk
(`logical_block_size=4096`):

- **FAT16, FAT32 (`/A:4096`) and exFAT** on 1 GB partitions: the layouts are FormatEx's, including exFAT's FAT at
  sector 32. Windows writes the boot signatures at bytes 510–511 of each sector, and the exFAT boot code's
  512-byte pieces at offsets 512 and 1024.
- **NTFS** on a 1023 MB partition (4 KB clusters, 1 KB records, the MFT at cluster 0x15500, its zone up to
  0x1D4E0): the layout is FormatExNTFS's layout of the same volume in 4 KB sectors.
- **The NTFS upgrade** at 8 GB and 64 GB also matches. TxF's CLFS log keeps its 512-byte sector signatures, but
  puts its blocks on 4 KB boundaries and scales the block offsets of its LSNs by 8
  (`FormatExNTFSUpgradeTests.txfLogOnFourKSectorsIsWindows`).
- **UDF** on 4K-native 1 GB and 8 GB drives: the layout is uudf's with 4 KB blocks. The main volume descriptor
  sequence is at block 32, an 8 KB integrity sequence at block 64, and the recognition descriptors are still 2 KB
  apart. The whole partition is used (`FormatExUDFTests.fourKBlocks`).

Images written with `MACRUFUS_DEBUG_SECTOR_SIZE=4096` and attached to Windows as 4Kn USB disks pass `chkdsk`.

### FFU images

FFU images are checked against DISM in WinPE under QEMU. Use the UEFI recipe from
[Booting the result in QEMU](#booting-the-result-in-qemu), with the target disks added as `ide-hd` devices.

- DISM captures a small GPT disk. The helper applies the image to a disk image of the same size. The two are
  compared sector by sector.
- The other way round: `dism /Apply-Ffu` applies a helper-written image.

Run `mountvol /N` in WinPE first. Otherwise Windows mounts the applied volumes and writes to them.
