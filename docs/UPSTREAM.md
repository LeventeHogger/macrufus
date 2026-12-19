# Following a new Rufus release

This page is for contributors. It explains how MacRufus notices a new Rufus or Fido release, how to port it, and
how to port the fixes Rufus makes between two releases.

It covers, in this order: what is pinned, how a new release is noticed, the report that sorts its changes, the
porting steps, and fixes between releases.

- [What is pinned](#what-is-pinned)
- [How a new release is noticed](#how-a-new-release-is-noticed)
- [The report](#the-report)
- [Porting a release](#porting-a-release)
- [Fixes between releases](#fixes-between-releases)

## What is pinned

MacRufus ports one Rufus release and the Fido version that release uses. Both are pinned in
[`UPSTREAM`](../UPSTREAM). MacRufus has its own version (see [RELEASE.md](RELEASE.md#versions)).
`RufusBaseVersion` in `Sources/RufusCore/Version.swift` names the Rufus version and build that MacRufus ports, and
a test checks it against `UPSTREAM`.

## How a new release is noticed

The `Upstream` workflow (`.github/workflows/upstream.yml`) runs every Monday. It calls
`scripts/rufus-upstream.sh check`. When Rufus or Fido has a newer release tag, the workflow opens an issue that
holds [the report](#the-report). It opens one issue per release.

You can run the script by hand at any time:

```sh
scripts/rufus-upstream.sh check            # exit 0: up to date, exit 3: newer release
scripts/rufus-upstream.sh report v4.17     # what changed since the pinned release, sorted by what to do
```

## The report

The report sorts the changes since the pinned release into four sections:

| Section | What it holds | What to do |
|---|---|---|
| 1. Files MacRufus ships unchanged | Files of `Resources/` and `Sources/C*` whose content is a Rufus file at the pinned tag (found by content, no list to keep) | `scripts/rufus-upstream.sh sync <tag>` copies them, then review `git diff` |
| 2. Vendored libraries | Other changes under Rufus' `src/bled`, `libcdio`, `ms-sys`, `syslinux`, `ext2fs`, `wimlib`, `getopt` | Merge by hand into the matching `Sources/C*` target; its `VENDOR.md` lists the local changes |
| 3. Rufus' own code and data | `src/*.c`, `src/*.h`, `rufus.rc`, `res/` | Port to Swift ([Porting a release](#porting-a-release), step 3) |
| 4. Windows build and tooling | Makefiles, Visual Studio projects, CI, translations' `.po` files | Normally nothing |

The report also lists:

- the change log of the new release,
- the new and changed English messages of `rufus.loc`,
- the diff of `Fido.ps1`, when Fido has a new release.

## Porting a release

1. **Copy the unchanged files** (section 1 of the report). Create a branch, then run:

   ```sh
   scripts/rufus-upstream.sh sync <tag>
   ```

   Review the copied files: translations, DBX, GRUB, Syslinux, FreeDOS, the setup wrapper and others.

2. **Merge the vendored libraries** (section 2) into the vendored targets. Update their `VENDOR.md` and
   [THIRD_PARTY_NOTICES.md](../THIRD_PARTY_NOTICES.md).

3. **Port Rufus' own code** (section 3). Use the change log as the checklist. Diff each file:

   ```sh
   git diff <old> <new> -- src/<file>.c
   ```

   The Swift code cites the Rufus file and function it ports, so a search finds the place:

   ```sh
   grep -rn 'format.c\|FormatThread' Sources
   ```

   Follow the rules in [AGENTS.md](../AGENTS.md): port one to one, and mark differences with
   `MacRufus deviation:` comments. These files need specific handling:

   - `rufus.rc` and `resource.h` hold the dialog layouts and control IDs. Port them to
     `Sources/RufusCore/UIRules*Layout.swift`.
   - Use new `MSG_` IDs through `loc.msg(id)`, and new control texts through `loc.control`.
   - Regenerate the download hash table (the ✓/✗ of downloads) from `db.h`:

     ```sh
     scripts/gen-hash-db.py <rufus>/src/db.h > Sources/RufusCore/HashDBData.swift
     ```

4. **Port the `Fido.ps1` diff** to `Sources/RufusCore/Fido.swift` and `Sources/MacRufus/FidoDownload.swift`.

5. **Update the version references.**
   - `UPSTREAM`: tag, commit, version and Fido tag. Remove `rufus_ported`: the new release contains those fixes.
   - `Version.swift`: `RufusBaseVersion`, and `MacRufusVersion.revision` back to 1 (the release becomes
     `<new Rufus release>-1`, see [RELEASE.md](RELEASE.md#versions)).
   - The `Rufus 4.x` references in the Markdown files: README.md, THIRD_PARTY_NOTICES.md, the pages in `docs/`
     and the `VENDOR.md` files. To find the references:

     ```sh
     grep -rn '4\.16' --include=*.md .
     ```

     Past entries in CHANGELOG.md stay as they are. So do the test records in TESTING.md that name the Rufus
     version they were made with, until the tests are repeated.

6. **Test and release.** Test as [TESTING.md](TESTING.md) describes. Then release as [RELEASE.md](RELEASE.md)
   describes.

## Fixes between releases

MacRufus can also port the fixes that Rufus makes on its master branch after a release. `rufus_ported` in
`UPSTREAM` then names the last commit that is ported. The release pin stays as it is, and the MacRufus release
that carries the fixes raises only its revision (4.16-2).

1. **List the commits and their diff.** `scripts/rufus-upstream.sh` keeps its clone of Rufus under
   `~/Library/Caches/macrufus-upstream`:

   ```sh
   git -C ~/Library/Caches/macrufus-upstream/rufus log --reverse --stat <rufus_ported or tag>..<commit> -- src
   ```

2. **Port them** as described in [Porting a release](#porting-a-release), step 3.

3. **Cite each change with its commit** in the comment (`Rufus c070e5a, after 4.16`), and list it in
   [CHANGELOG.md](../CHANGELOG.md).

4. **Set `rufus_ported` to the commit.** The report of the next release starts from that commit, so it does not
   list the changes again.
