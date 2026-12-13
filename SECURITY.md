# Security policy

This page explains which versions receive security fixes, how to report a vulnerability, what is in scope, and how
MacRufus verifies its updates.

## Supported versions

Only the latest release of MacRufus receives security fixes. A fix ships as a new release. The app's update check
offers it to every build: universal, arm64 and x64.

| Version | Supported |
|---|---|
| Latest release | Yes |
| Older releases | No |

## Reporting a vulnerability

Report vulnerabilities privately through GitHub's private vulnerability reporting:

1. Open the repository's **Security** tab.
2. Click **Report a vulnerability**.

Do not open a public issue, pull request or discussion for a vulnerability.

Please include:

- the MacRufus version and build. The first line of the Log window shows both.
- your macOS version and Mac model.
- what an attacker controls, and what they gain. An attacker might control an image file, a file on the drive, the
  network or another local process.
- steps to reproduce, or a proof of concept. If an image file is needed, describe how to build it instead of
  attaching a large file.

You will get an answer in the advisory. The fix is released before the advisory is published. If the problem is in
Rufus' own logic and also affects Rufus on Windows, it is also reported to Rufus, in coordination with you.

## Scope

### In scope

- **The privileged helper** (`Sources/macrufus-helper`). The helper runs as root for one operation. Report any way
  to make it do one of the following:
  - write to a drive other than the one selected,
  - touch files or paths that another process can swap,
  - run code,
  - stay privileged after the operation.

  The design is described in
  [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md#the-gui-and-the-privileged-helper).
- **Parsing of untrusted images.** This covers:
  - ISO 9660, Joliet, Rock Ridge and UDF (libcdio),
  - compressed images and archives (Bled),
  - VHD/VHDX and FFU,
  - WIM (wimlib),
  - registry hives, BCD stores and the boot files read from an image.

  The GUI scans images as the user, but the helper reads and extracts them as root. Memory safety bugs, path
  traversal out of the target volume, and symlink tricks during extraction are in scope.
- **The update path.** Report any way to make the app do one of the following:
  - accept a version file or a downloaded update that was not signed with the MacRufus key,
  - install an app that fails the checks under [How updates are verified](#how-updates-are-verified),
  - downgrade itself.
- **The vendored libraries**, as far as MacRufus uses them. Please also report a bug in their upstream code to the
  upstream project.

### Out of scope

- Bugs that also happen in Rufus on Windows. Report them to [Rufus](https://github.com/pbatard/rufus/issues).
- The app is signed ad hoc and not notarized. The [README](README.md#install) explains how to allow the first
  launch.
- Writing to a drive that the user selected and confirmed. This is what the app does.
- Attacks that need root, or an administrator password that the user has already given to someone else.

## How updates are verified

The update check follows Rufus' `CheckForUpdatesThread()`. It uses the MacRufus key in place of Rufus' key. The
code is in `Sources/RufusCore/Update.swift`, `Sources/MacRufus/Updates.swift` and
`Sources/MacRufus/UpdateDialogs.swift`.

### Version files

1. The app downloads the version file for its build from the `update/` directory of this repository:
   `https://raw.githubusercontent.com/LeventeHogger/macrufus/main/update/`.
2. It uses HTTPS and refuses a redirect from HTTPS to HTTP.
3. Before it parses the file, it downloads `<file>.sig` and verifies it.
   - The signature is a raw 256-byte RSA-2048 PKCS#1 v1.5 signature over the SHA-256 of the file. This is the
     format of Rufus' `ValidateOpensslSignature()`.
   - It is checked against the public key compiled into the app (`RufusUpdateCheck.modulus`).
4. A missing or invalid signature stops the check.

### Downloads

1. The app keeps a downloaded disk image in memory until it has verified its signature,
   `update/<file name>.sig`, with the same key.
2. Only then does it write the disk image to disk.
3. When the user clicks **Launch**, the app verifies the file on disk again before it uses it.

### Installation

1. The app attaches the disk image read-only.
2. It accepts the app inside only if all of these are true:
   - the bundle identifier is the same,
   - the version is newer, unless the user forces the update, as in Rufus,
   - `codesign --verify --deep --strict` passes,
   - the build is the same (universal, arm64 or x64).
3. It replaces the running app with one atomic rename.

### Signing

- `scripts/sign-update.sh` produces the signatures with OpenSSL. It verifies each one against the public half of
  the key.
- The private key is never stored in the repository.
- To replace the key, a release must embed the new public key and be signed with the old key.

### Files not signed with the MacRufus key

As in Rufus, some files are verified differently:

| File | How it is checked |
|---|---|
| `update/Fido.ver` | Not signed. It only names the Fido release that enables the ISO download. |
| Boot files from rufus.ie | Verified with Rufus' own public key: in the GUI after the download, and again in the helper. |
| `diskcopy.dll` | Checked by size and SHA-256. |
| UEFI revocation lists (DBX) | Downloaded over HTTPS from Microsoft's repository, through the GitHub API. |
