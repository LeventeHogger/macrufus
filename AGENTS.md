# MacRufus – notes for coding agents

A native macOS (AppKit, Swift 6, SwiftPM) port of Rufus. The version is the Rufus release it ports plus a revision
(`4.16-1`; docs/RELEASE.md#versions): the release is pinned in `UPSTREAM` and `RufusBaseVersion`, the revision is
`MacRufusVersion.revision` (`Sources/RufusCore/Version.swift`). How the code fits together:
docs/ARCHITECTURE.md. Testing: docs/TESTING.md. Releasing: docs/RELEASE.md. Following Rufus: docs/UPSTREAM.md.

## Commands

```sh
swift build                    # .build/debug/MacRufus, .build/debug/macrufus-helper
swift test                     # unit tests (Swift Testing)
scripts/test-x86_64.sh         # the tests built for x86_64, under Rosetta
scripts/build-app.sh           # build/MacRufus.app (universal); --flavour arm64|x64
scripts/make-dmg.sh --all      # the three release DMGs
```

No new compiler warnings.

## Layout

- `Sources/MacRufus`: the GUI. It never writes to a disk: it builds a `FormatJob` and runs the helper.
- `Sources/macrufus-helper`: runs as root (AuthorizationExecuteWithPrivileges, never osascript: raw USB access
  needs the user's Removable Volumes permission, which a root audit session cannot get). Job JSON on stdin,
  `HelperMessage` JSON lines on stdout.
- `Sources/RufusCore`: logic shared by both (UI rules, image scanning, partitioning, settings, localisation).
- `Sources/C*`: vendored C. `Resources/`: files from Rufus' `res/`.

IMPORTANT: the root helper never touches a path the user could swap. User input is opened once as the user;
files for the user are created as the user (`UserFiles`, O_EXCL|O_NOFOLLOW); temporary files live in the helper's
own 0700 dir; the target is re-checked before every open (`Drive/TargetCheck.swift`).

## Porting rule

- Follow the pinned Rufus release one to one: same decisions, order, messages and log lines. Cite the Rufus source
  in comments (`format.c:1234`). Fixes from Rufus' master after the release are ported up to `rufus_ported` in
  `UPSTREAM` (docs/UPSTREAM.md#fixes-between-releases).
- Where macOS forces a difference, keep it minimal, mark it `MacRufus deviation:` with the reason, and list
  user-visible ones in docs/DIFFERENCES.md.
- User-visible strings come from `rufus.loc`; only strings Rufus lacks go into `MacRufusStrings` (English and
  Hungarian).
- Do not "improve" Rufus' behaviour. A real bug fix gets its own commit.

## Testing (IMPORTANT)

Never write to a real disk and never run the helper as root while testing. Use sparse disk images you attach
yourself (`diskutil image attach --noMount`), check that `diskN` is a disk image before every run, pass
`allowVirtual`, and eject and delete the image afterwards. Boot results in QEMU. Debug hooks and helper debug
commands stay behind `#if DEBUG` and are documented in docs/TESTING.md.

## Vendored code

Patch minimally, mark every change with a `MacRufus` comment, prefer glue files, and update
THIRD_PARTY_NOTICES.md. The generated `*Data.swift` tables are regenerated with their `scripts/` generator, never
edited by hand.

## Conventions

- English everywhere. Comments are short and say why.
- No personal names, e-mail addresses or local paths in the repository.
- The update signing key is never in the repository.
