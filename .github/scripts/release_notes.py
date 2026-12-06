#!/usr/bin/env python3
"""Write the HTML release notes of one version from its section in CHANGELOG.md."""
import datetime
import html
import re
import subprocess
import sys

TITLE = "Patron Order Workbench"
REPOSITORY = "https://github.com/inxcitus/patron-workbench"


def section(changelog, version):
    lines, inside = [], False
    for line in changelog.splitlines():
        if line.startswith("## "):
            if inside:
                break
            inside = line[3:].strip() == version
            continue
        if inside:
            lines.append(line)
    return lines


def inline(text):
    escaped = html.escape(text, quote=False)
    return re.sub(r"`([^`]+)`", r"<code>\1</code>", escaped)


def release_date(version):
    try:
        stamp = subprocess.run(["git", "log", "-1", "--format=%cs", version], capture_output=True, text=True, check=True).stdout.strip()
        day = datetime.date.fromisoformat(stamp)
    except (subprocess.CalledProcessError, ValueError):
        day = datetime.date.today()
    return f"{day:%B} {day.day}, {day.year}"


def main():
    version, source, target = sys.argv[1], sys.argv[2], sys.argv[3]
    with open(source, encoding="utf-8") as handle:
        lines = section(handle.read(), version)
    items = [line[2:].strip() for line in lines if line.startswith("- ")]
    if not items:
        sys.exit(f"CHANGELOG.md has no entries for {version}")
    parts = [
        f"<h3>{TITLE} v{html.escape(version)}</h3>",
        f"<p>Released {release_date(version)}</p>",
        f'<p><a href="{REPOSITORY}/blob/{version}/CHANGELOG.md">Full Release Notes</a> · <a href="{REPOSITORY}/releases">Previous Releases</a></p>',
        "<ul>",
        *[f"<li>{inline(item)}</li>" for item in items],
        "</ul>",
    ]
    with open(target, "w", encoding="utf-8") as handle:
        handle.write("\n".join(parts) + "\n")


if __name__ == "__main__":
    main()
