#!/usr/bin/env python3
"""Writes the files of a MacRufus release from CHANGELOG.md (docs/RELEASE.md):

- update/macrufus_mac_<flavour>.ver: the three version files, in the format of Rufus' rufus.ver (parser.c
  parse_update), with the release's CHANGELOG entries as RTF release notes;
- the GitHub release notes (Markdown), to the file given with --notes.

Usage: scripts/release-files.py --notes <file>
The version comes from scripts/version.sh. The CHANGELOG.md section of that version must exist.
"""
import argparse
import pathlib
import re
import subprocess
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
REPO = "https://github.com/LeventeHogger/macrufus"
FLAVOURS = [  # MacRufusFlavour order: the release page lists the universal DMG first
    ("universal", "", "Any Mac (Apple silicon and Intel)"),
    ("arm64", "_arm64", "Apple silicon only (smaller)"),
    ("x64", "_x64", "Intel only (smaller)"),
]


def version(kind):
    return subprocess.run([str(ROOT / "scripts/version.sh"), kind], check=True, capture_output=True,
                          text=True).stdout.strip()


def changelog_section(display):
    """The body of '## [<display>] - <date>' in CHANGELOG.md, up to the next release heading."""
    text = (ROOT / "CHANGELOG.md").read_text(encoding="utf-8")
    m = re.search(r"^## \[" + re.escape(display) + r"\][^\n]*\n(.*?)(?=^## \[|^\[[^\]]+\]: |\Z)", text, re.M | re.S)
    if not m or not m.group(1).strip():
        sys.exit(f"error: CHANGELOG.md has no section for {display}")
    return m.group(1).strip()


def bullets(section):
    """The '- ' items of a CHANGELOG section, each on one line."""
    items = []
    for line in section.splitlines():
        if line.startswith("- "):
            items.append(line[2:].strip())
        elif items and line.startswith("  ") and line.strip():
            items[-1] += " " + line.strip()
    return items


def plain(md):
    """Markdown to the plain ASCII text an RTF line of a .ver file can carry: parse_update() turns anything outside
    its allowed sets into spaces, and braces or backslashes would break the RTF."""
    s = re.sub(r"\[([^\]]+)\]\([^)]+\)", r"\1", md)
    s = s.replace("**", "").replace("`", "")
    s = s.replace("’", "'").replace("‘", "'").replace("“", '"').replace("”", '"')
    s = s.replace("–", "-").replace("—", "-").replace("…", "...").replace("→", "->")
    s = re.sub(r"[{}\\]", "", s)
    return s.encode("ascii", "replace").decode()


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--notes", required=True, help="where to write the GitHub release notes")
    args = ap.parse_args()

    display, machine, base = version("--display"), version("--machine"), version("--base")
    base_release, base_build = base.rsplit(".", 1)
    section = changelog_section(display)
    items = bullets(section)
    if not items:
        sys.exit(f"error: the CHANGELOG.md section of {display} has no entries")

    rtf = [r"{\rtf1\ansi\ansicpg1252\deff0\deflang1033{\fonttbl{\f0\fnil\fcharset0 Segoe UI;}}",
           rf"\viewkind4\uc1\pard\sa80\fs16\b Changes for MacRufus {display} (based on Rufus {base_release}, "
           rf"build {base_build}):\b0\par"]
    for i, item in enumerate(items):
        lead = r"\pard\sa20\fi-180\li180\tx180" if i == 0 else ""
        rtf.append(rf"{lead}\'95\tab {plain(item)}\par")
    rtf.append("}")

    for flavour, suffix, _ in FLAVOURS:
        url = f"{REPO}/releases/download/v{display}/MacRufus-{display}{suffix}.dmg"
        ver = "\n".join([
            "# MacRufus version file, in the format of Rufus' rufus.ver (parser.c parse_update)",
            f"version = {machine}",
            "platform_min = 14.0",
            f"download_url = {url}",
            f"download_url_{flavour} = {url}",
            "release_notes = " + "\n".join(rtf),
        ]) + "\n"
        (ROOT / f"update/macrufus_mac_{flavour}.ver").write_text(ver, encoding="ascii")

    rows = "\n".join(f"| `MacRufus-{display}{suffix}.dmg` | {what} |" for _, suffix, what in FLAVOURS)
    notes = f"""{section}

## Downloads

| File | For |
|---|---|
{rows}

Requires macOS 14 or later. Each build updates itself to a newer build of the same kind.

## First launch

MacRufus is not notarized, so macOS blocks the first launch. See [Install]({REPO}#install) in the README for the two
ways to allow it.

See [CHANGELOG.md]({REPO}/blob/main/CHANGELOG.md) for all releases.
"""
    pathlib.Path(args.notes).write_text(notes, encoding="utf-8")


if __name__ == "__main__":
    main()
