# Releasing

This page is for maintainers. It lists the steps to build, sign and publish a MacRufus release, and how to check
the live update path afterwards.

It covers, in this order: what is built, how versions are written, the release steps, what a release consists of,
the update signing key, and the check of the live update path.

- [Builds](#builds)
- [Versions](#versions)
- [Release steps](#release-steps)
- [What a release consists of](#what-a-release-consists-of)
- [The update signing key](#the-update-signing-key)
- [Checking the live update path](#checking-the-live-update-path)

## Builds

MacRufus ships three flavors. Each has its own DMG:

| Flavor | Architectures | DMG |
|---|---|---|
| universal (the main build) | arm64 and x86_64 | `MacRufus-<version>.dmg` |
| arm64 | arm64 only | `MacRufus-<version>_arm64.dmg` |
| x64 | x86_64 only | `MacRufus-<version>_x64.dmg` |

`<version>` is the version as people read it, such as `4.16-1` (see [Versions](#versions)).

An app updates only to its own flavor. It reads `update/macrufus_mac_<flavour>.ver` and installs only an app of
that flavor (`MacRufusFlavour`, `RufusCore/Update.swift`).

GitHub lists release assets by name. The universal DMG has the plain name, and `.` sorts before `_`, so it comes
first (`MacRufusFlavour.dmgName`).

## Versions

A version is the Rufus release MacRufus ports, then the MacRufus release of that port: `4.16-1`, `4.16-2`, then
`4.17-1` after Rufus 4.17 is ported.

| Where | Form | Example |
|---|---|---|
| Window title, About box, log, update dialog, tag, release, DMG names | `<Rufus major>.<Rufus minor>-<revision>` | `4.16-1` |
| `CFBundleShortVersionString`, `version` in the `.ver` files | `<Rufus major>.<Rufus minor>.<revision>` | `4.16.1` |
| `CFBundleVersion` | `<Rufus build>.<revision>` | `2445.1` |

The machine form uses dots only: macOS wants dot-separated integers, and the update check reads the version as
Rufus' `parse_update()` does. Every 4.x version is newer than the first release, 1.0.0, so 1.0.0 updates normally.

`Sources/RufusCore/Version.swift` sets only `MacRufusVersion.revision`. Everything else comes from
`RufusBaseVersion`, which a test keeps equal to `UPSTREAM`.

## Release steps

A release is published by the [release workflow](../.github/workflows/release.yml), as github-actions[bot], when
its tag is pushed. The steps before the tag are checks on your own Mac.

1. **Set the version.**
   - Raise `MacRufusVersion.revision` in `Sources/RufusCore/Version.swift`.
   - When porting a new Rufus release, update `RufusBaseVersion` there and `UPSTREAM` instead, and set the revision
     back to 1. See [UPSTREAM.md](UPSTREAM.md).
   - Add the release to [CHANGELOG.md](../CHANGELOG.md) as `## [<version>] - <date>`, with the Rufus release it is
     based on, and its link at the bottom. The release notes on GitHub and in the update dialog are made from this
     section (`scripts/release-files.py`), so write it for users.

2. **Build and test** on Apple silicon. CI runs on Intel runners only, so `swift test` here is the only run of the
   arm64 tests. The last command runs the x86_64 tests under Rosetta.

   ```sh
   swift build -c release --arch arm64
   swift build -c release --arch x86_64
   swift test
   scripts/test-x86_64.sh
   ```

3. **Make the DMGs** and check them.

   ```sh
   scripts/make-dmg.sh --all      # build/MacRufus-<version>{,_arm64,_x64}.dmg
   ```

   - Check the output for a warning about the minimum macOS version.
   - Mount each DMG. Run `codesign --verify --deep --strict` and `lipo -archs` on the app.
   - Launch each app once. Launch the x64 app with `arch -x86_64`.

4. **Smoke test the release helper** of the universal app, `build/MacRufus.app/Contents/MacOS/macrufus-helper`.
   Run it natively and with `arch -x86_64`, on a sparse disk image, with two jobs:
   - a non-bootable FAT32 job,
   - an ISO job whose result boots in QEMU.

   See [TESTING.md](TESTING.md#running-the-helper-on-an-image).

5. **Push to `main`** and wait for a green CI run.

6. **Push the tag** on the tip of `main`:

   ```sh
   git tag "v$(scripts/version.sh)" && git push origin "v$(scripts/version.sh)"
   ```

   The release workflow then:
   1. runs the CI jobs again, which build and test the three DMGs,
   2. checks that the tag is `v<version>` of `Version.swift` and on the tip of `main`,
   3. writes and signs the update files (`scripts/release-files.sh`): the three `.ver` files from CHANGELOG.md and
      `update/<DMG name>.sig` for each DMG,
   4. creates the GitHub release `v<version>` with the three DMGs that the CI jobs built,
   5. commits the update files to `main`. The apps find the release from this moment.

   If a step fails, nothing after it happens. Fix the cause, delete the tag (and the release, if it was created),
   and push the tag again.

7. **Pull** the workflow's commit before the next change: `git pull`.

Then check the result as [Checking the live update path](#checking-the-live-update-path) describes.

## What a release consists of

| Item | Where | Notes |
|---|---|---|
| The three DMGs | The release page of `v<version>` | The release page carries only the DMGs. GitHub shows the SHA-256 digest of each asset by itself, and README.md points users to these digests. |
| The release notes | The release page and the update dialog | Made from the release's section of CHANGELOG.md. The app is ad-hoc signed and not notarized, so the notes point to the Gatekeeper steps in [README.md](../README.md#install). |
| `macrufus_mac_<flavour>.ver` and its `.sig`, for each flavor | `update/` on `main` | What the update check reads. |
| `<DMG name>.sig`, for each DMG | `update/` on `main` | What a downloaded DMG is checked against. |
| `Fido.ver` | `update/` on `main` | Names the Fido release that enables the ISO download. As Rufus does with its own `Fido.ver`, the app reads it without checking a signature. |
| The dSYMs of the three builds | Artifact `MacRufus-dSYMs` of the release workflow's run, kept for 90 days | The shipped binaries are stripped, so crash reports of the release are symbolicated with these files (below). |

To symbolicate an address of a crash report:

```sh
atos -arch <arm64|x86_64> -o <dSYM> -l <load address> <address>
```

Two things must stay as they are, or released apps stop updating:

- **The repository stays public.** The update check reads `update/` from raw.githubusercontent.com
  (`RufusUpdateCheck.serverURL`). It therefore works only while the repository is public.
- **The DMG keeps its layout, and the app its bundle identifier.** **Launch** in the update dialog installs the app
  found at the root of the DMG in place of the running app. The DMG must therefore keep the layout that
  `make-dmg.sh` creates.

`scripts/release-files.sh` also works locally, with the key of your own Mac, for a test server
([TESTING.md](TESTING.md#self-update-end-to-end)) or a release by hand.

## The update signing key

- The key is RSA-2048. It is never stored in the repository.
- The release workflow reads it from the `MACRUFUS_SIGNING_KEY` secret of the `release` environment. Only `v*`
  tags can deploy to that environment, so pull requests and the CI jobs never see the key.
- `sign-update.sh` reads it from `$MACRUFUS_SIGNING_KEY`, or from `~/.config/macrufus/update-signing-key.pem`.
- Its public half is `RufusUpdateCheck.modulus`.
- To replace the key, ship a release that embeds the new public key, signed with the old key.

## Checking the live update path

The update check reads `update/` from `https://raw.githubusercontent.com/LeventeHogger/macrufus/main/update/`.
While the repository is private, this URL answers 404. The app then logs the 404 and shows "Updates: Unable to
access version data" for 3 seconds, and nothing more.

Once the repository is public, check the live path:

1. **The files answer correctly.** The three version files, their signatures, the three DMG signatures and
   `Fido.ver` must answer 200 with a `Content-Length` and a `Date` header. The app needs both headers. Every
   signature must be 256 bytes and verify with the public key:

   ```sh
   B=https://raw.githubusercontent.com/LeventeHogger/macrufus/main/update
   V=<version>
   openssl pkey -in ~/.config/macrufus/update-signing-key.pem -pubout -out pub.pem
   for f in universal arm64 x64; do
     case $f in universal) d=MacRufus-$V.dmg.sig ;; *) d=MacRufus-${V}_$f.dmg.sig ;; esac
     for n in macrufus_mac_$f.ver macrufus_mac_$f.ver.sig $d; do
       curl -sI -H 'Accept-Encoding: identity' "$B/$n" | grep -iE '^(HTTP|content-length|date)'
     done
     curl -s "$B/macrufus_mac_$f.ver" -o v && curl -s "$B/macrufus_mac_$f.ver.sig" -o v.sig
     openssl dgst -sha256 -verify pub.pem -signature v.sig v
   done
   curl -sI -H 'Accept-Encoding: identity' "$B/Fido.ver" | grep -iE '^(HTTP|content-length|date)'
   ```

2. **The download links work.** The `download_url_<flavour>` of each version file names that flavor's DMG.
   - It follows its redirects to a final 200, over HTTPS only. The app refuses a redirect from HTTPS to HTTP.
   - The final answer has a `Content-Length`.
   - The downloaded DMG verifies against `$B/<its name>.sig`, as in step 1.
   - Its SHA-256 matches the digest on the release page.

3. **The release apps find no update.** Start the release app of each flavor once with `-VerboseUpdateCheck 2`.
   Start the x64 app with `arch -x86_64`. Click **Check Now** in the update settings. The log must show:
   - `Version signature is valid ✓` for the app's own `macrufus_mac_<flavour>.ver`,
   - `No new release version found.`

   The SELECT button must also get its DOWNLOAD arrow, which `Fido.ver` enables.

4. **An older test bundle finds the release.** Build a debug test bundle of a lower version in a scratch folder,
   and run it against the live server:

   ```sh
   scripts/build-app.sh --test 0.9.0
   ```

   Run it with `MACRUFUS_DEBUG_STATE=checknow MACRUFUS_DEBUG_AUTOCONFIRM=1 MACRUFUS_DEBUG_SAVEDIR=<dir>
   CFFIXED_USER_HOME=<dir>`. See [Self-update end to end](TESTING.md#self-update-end-to-end). The bundle:
   - finds the release and shows its notes,
   - downloads the DMG and logs `Download signature is valid ✓`,
   - stops at **Launch** with `bundle identifier 'io.github.leventehogger.macrufus' is not
     'io.github.leventehogger.macrufus.test'`.

   This shows that everything up to the install works with the live files.

5. **The full path on a real installation**, with the next release:
   1. Download the previous release with a browser.
   2. Copy it to /Applications and approve it once in Privacy & Security (**Open Anyway**).
   3. Check for updates, then click **Download** and **Launch**.

   The app must be replaced in place, and the new version must start without a Gatekeeper prompt. The DMG that
   MacRufus downloads carries no quarantine attribute.

   If macOS refuses the replacement, the log says `Cannot replace … in place` and the DMG opens in Finder
   instead. This happens under App Management, or for a standard user without write access to /Applications.
