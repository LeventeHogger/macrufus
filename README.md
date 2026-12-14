# MacRufus

MacRufus is a native macOS port of [Rufus](https://rufus.ie). It formats USB drives and creates bootable drives.
It has the same options and dialogs as Rufus, makes the same drives, and is available in all 38 Rufus languages.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/main-dark.png">
    <img src="docs/images/main-light.png" width="380" alt="The MacRufus main window">
  </picture>
</p>

<p align="center">
  <a href="https://github.com/LeventeHogger/macrufus/releases/latest"><b>Download</b></a> ·
  macOS 14 or later · Apple silicon and Intel · based on Rufus 4.16 (build 2445)
</p>

## Features

- **Bootable drives** from ISO, IMG, VHD/VHDX and compressed images: Linux, Windows, Windows PE, FreeDOS and
  ReactOS. Raw (DD) writing is also supported.
- **MBR or GPT** partitioning for BIOS and UEFI, and persistent partitions for live Linux images.
- **FAT, FAT32, exFAT, NTFS, UDF, ReFS, ext2 and ext3**, laid out as Windows formats them. This includes Rufus'
  large FAT32 formatter.
- **Windows 11 setup options**: skip the TPM, Secure Boot and RAM checks, create a local account, set the region.
- **Windows To Go** and **FFU** images, without DISM.
- **Windows ISO download**, checksums, a bad block test, and saving a drive as a VHD, VHDX or FFU image.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/wue-dark.png">
    <img src="docs/images/wue-light.png" height="300" alt="The Windows User Experience dialog">
  </picture>
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/progress-dark.png">
    <img src="docs/images/progress-light.png" height="300" alt="Writing a Windows 11 image">
  </picture>
</p>

## Install

1. Download a disk image from the [latest release](https://github.com/LeventeHogger/macrufus/releases/latest).
   Choose one build:
   - **universal**: runs on any Mac.
   - **arm64**: smaller, for Apple silicon only.
   - **x64**: smaller, for Intel only.

   The release page lists the SHA-256 digest of each file.
2. Open the disk image and drag **MacRufus** to **Applications**.
3. Open MacRufus. It is not notarized, so macOS blocks the first launch. Click **Done**. Then click
   **Open Anyway** in **System Settings → Privacy & Security**. Alternatively, run this command in Terminal:

   ```sh
   xattr -dr com.apple.quarantine /Applications/MacRufus.app
   ```

Writing to a drive asks for an administrator password. A helper then runs as root for that one operation. Nothing
is installed, and nothing keeps running afterwards.

MacRufus updates itself from the releases of this repository. Every update is verified with a signature.

**Versions.** A version names the Rufus release it is based on: MacRufus 4.16-2 is the second MacRufus release
based on Rufus 4.16. The number after the dash starts again at 1 with each new Rufus release. MacRufus 1.0.0 was
the first release, based on Rufus 4.16.
[Using MacRufus](docs/USAGE.md) explains the administrator prompt, permissions and updates.

## Building

Building requires Xcode 16 or later (Swift 6). All libraries are included in the repository, so the build
downloads nothing.

```sh
swift build && swift test
scripts/build-app.sh          # build/MacRufus.app
scripts/make-dmg.sh --all     # the three disk images
```

Never test on a real drive. [Testing MacRufus](docs/TESTING.md) explains how to test on disk images.

## Documentation

For users:

- [Using MacRufus](docs/USAGE.md): the administrator prompt, permissions, downloads, updates, shortcuts and the
  command line.
- [Differences from Rufus on Windows](docs/DIFFERENCES.md): what MacRufus does differently, and why.
- [Changelog](CHANGELOG.md): what changed in each release.
- [Security policy](SECURITY.md): how to report a vulnerability, and how updates are verified.

For contributors:

- [Architecture](docs/ARCHITECTURE.md): how the code fits together.
- [Testing](docs/TESTING.md): how to test on disk images and boot the result in QEMU.
- [Following Rufus releases](docs/UPSTREAM.md): how a new Rufus release is ported.
- [Releasing](docs/RELEASE.md): how a MacRufus release is built and published.
- [Third-party notices](THIRD_PARTY_NOTICES.md): the bundled components and their licenses.

## Credits and license

MacRufus exists because of [Rufus](https://github.com/pbatard/rufus) by Pete Batard, its contributors and its
translators. It also builds on the libraries listed in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
MacRufus is not affiliated with or endorsed by the Rufus project.

Copyright © 2026 the MacRufus authors. Licensed under the [GNU GPL v3 or later](LICENSE), like Rufus.
