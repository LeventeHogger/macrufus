# Releasing

This page lists the steps to build, sign and publish a MacRufus release, and how to check the live update path
afterwards. It is written for maintainers.

- [Builds](#builds)
- [Release steps](#release-steps)
- [The update signing key](#the-update-signing-key)
- [Checking the live update path](#checking-the-live-update-path)

## Builds

MacRufus ships three flavors. Each has its own DMG:

| Flavor | Architectures | DMG |
|---|---|---|
| universal (the main build) | arm64 and x86_64 | `MacRufus-<version>-1-universal.dmg` |
| arm64 | arm64 only | `MacRufus-<version>-2-arm64.dmg` |
| x64 | x86_64 only | `MacRufus-<version>-3-x64.dmg` |

An app updates only to its own flavor. It reads `update/macrufus_mac_<flavour>.ver` and installs only an app of that
flavor (`MacRufusFlavour`, `RufusCore/Update.swift`).

GitHub lists release assets by name. The numbers in the DMG names keep the universal DMG first and the x64 DMG last
(`MacRufusFlavour.dmgName`).

## Release steps

1. **Set the version.**
   - Raise `MacRufusVersion` in `Sources/RufusCore/Version.swift`. This is MacRufus' own major.minor.patch.
   - When porting a new Rufus release, also update `RufusBaseVersion` there and `UPSTREAM`. See
     [UPSTREAM.md](UPSTREAM.md).
   - Add the release to [CHANGELOG.md](../CHANGELOG.md), with its date and the Rufus release it is based on.

2. **Build and test.** The last command runs the x86_64 tests under Rosetta.

   ```sh
   swift build -c release --arch arm64
   swift build -c release --arch x86_64
   swift test
   scripts/test-x86_64.sh
   ```

3. **Make the DMGs.**

   ```sh
   scripts/make-dmg.sh --all      # build/MacRufus-<version>-{1-universal,2-arm64,3-x64}.dmg
   ```

   - Check the output for a warning about the minimum macOS version.
   - Mount each DMG. Run `codesign --verify --deep --strict` and `lipo -archs` on the app.
   - Launch each app once. Launch the x64 app with `arch -x86_64`.

4. **Smoke test the release helper** of the universal app, `build/MacRufus.app/Contents/MacOS/macrufus-helper`.
   Run it natively and with `arch -x86_64`, on a sparse disk image, with two jobs:
   - a non-bootable FAT32 job,
   - an ISO job whose result boots in QEMU.

   See [TESTING.md](TESTING.md#running-the-helper-on-an-image).

5. **Sign the DMGs.**

   ```sh
   scripts/sign-update.sh build/MacRufus-<version>-*.dmg
   ```

   This writes `update/MacRufus-<version>-<n>-<flavour>.dmg.sig`. The update dialog fetches these signatures from
   the update server, not from the release page.

6. **Publish the GitHub release** `v<version>`, with the three DMGs and nothing else.
   - The release page shows the SHA-256 digest of each asset. README.md points users to these digests.
   - The `.sha256` files that `make-dmg.sh` writes stay local.
   - The app is ad-hoc signed and not notarized. The release notes should point to the Gatekeeper steps in
     [README.md](../README.md#install).
   - Keep `build/MacRufus-<version>-<flavour>.dSYMs`, but do not publish them. The shipped binaries are stripped,
     so crash reports of the release are symbolicated with these files:

     ```sh
     atos -arch <arm64|x86_64> -o <dSYM> -l <load address> <address>
     ```

7. **Update the version files.**
   1. Update the three `update/macrufus_mac_<flavour>.ver` files. They use Rufus' `.ver` format: the version, then
      `download_url` and `download_url_<flavour>` pointing to that flavor's DMG, then RTF `release_notes`.
   2. Sign them:

      ```sh
      scripts/sign-update.sh update/macrufus_mac_*.ver
      ```

   3. Check the signatures. The test reports a missing signature as a known issue.

      ```sh
      swift test --filter committedVersionFileIsSigned
      ```

   4. Commit the `.ver` files, their `.sig` files and the DMG signatures from step 5 to `main`.

The update check reads `update/` from raw.githubusercontent.com (`RufusUpdateCheck.serverURL`). It therefore works
only while the repository is public. See [Checking the live update path](#checking-the-live-update-path).

`update/Fido.ver` names the Fido release that enables the ISO download. As Rufus does with its own `Fido.ver`, the
app reads it without checking a signature.

**Launch** in the update dialog installs the app found at the root of the DMG in place of the running app. The DMG
must therefore keep the layout that `make-dmg.sh` creates, and the app must keep its bundle identifier.

## The update signing key

- The key is RSA-2048. It is never stored in the repository.
- `sign-update.sh` reads it from `$MACRUFUS_SIGNING_KEY`, or from `~/.config/macrufus/update-signing-key.pem`.
- Its public half is `RufusUpdateCheck.modulus`.
- To replace the key, ship a release that embeds the new public key, signed with the old key.

## Checking the live update path

The release page carries only the three DMGs. GitHub shows a SHA-256 digest next to each asset by itself. The DMG
signatures live in `update/`.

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
     for n in macrufus_mac_$f.ver macrufus_mac_$f.ver.sig MacRufus-$V-*-$f.dmg.sig; do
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
   - stops at Launch with `bundle identifier 'io.github.leventehogger.macrufus' is not
     'io.github.leventehogger.macrufus.test'`.

   This shows that everything up to the install works with the live files.

5. **The full path on a real installation**, with the next release:
   1. Download the previous release with a browser.
   2. Copy it to /Applications and approve it once in Privacy & Security (**Open Anyway**).
   3. Check for updates, then click **Download** and **Launch**.
   4. The app is replaced in place, and the new version starts without a Gatekeeper prompt. The DMG that MacRufus
      downloads carries no quarantine attribute.

   If macOS refuses the replacement, the log says `Cannot replace … in place` and the DMG opens in Finder instead.
   This happens under App Management, or for a standard user without write access to /Applications.
