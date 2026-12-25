#!/usr/bin/env python3
"""Write the hand-picked showcase (editorial/showcase/*.csv) into the bundled OPML files.

A picked source carries one tag, `showcase:<theme>`, or `gem:<theme>` when it is a little-known one. The app
opens the feed with them. The CSV files are the record: a source taken out of them loses its tag here.
Rebuild catalog.sqlite afterwards with scripts/build_catalog.py.
"""

from __future__ import annotations

import argparse
import csv
import re
from datetime import datetime, timezone
from html import unescape
from pathlib import Path

try:
    from scripts.apply_policy_exclusions import restate
    from scripts.build_catalog import canonical_url_key
except ModuleNotFoundError:  # Run as a file.
    from apply_policy_exclusions import restate
    from build_catalog import canonical_url_key

ADDRESS = re.compile(r'\bxmlUrl="([^"]*)"')
TAGS = re.compile(r'(\bcategory=")([^"]*)(")')
MARKS = ("showcase:", "gem:")
THEMES = {
    "news", "stories", "science", "history", "ideas", "books", "arts", "film", "music", "food", "outdoors",
    "nature", "technology", "humour", "people", "money", "sport", "games",
}


def picks(folder: Path) -> dict[str, str]:
    marks: dict[str, str] = {}
    for path in sorted(folder.glob("*.csv")):
        with path.open(newline="", encoding="utf-8") as handle:
            for row in csv.DictReader(handle):
                if row["theme"] not in THEMES or row["kind"] not in ("", "gem"):
                    raise ValueError(f"{path.name}: {row['title']} has no such theme or kind")
                marks[canonical_url_key(row["url"])] = f"{row['kind'] or 'showcase'}:{row['theme']}"
    return marks


def marked(line: str, marks: dict[str, str], found: set[str]) -> str:
    address = ADDRESS.search(line)
    if address is None:
        return line
    key = canonical_url_key(unescape(address.group(1)))
    mark = marks.get(key)
    if mark:
        found.add(key)
    elif not any(name in line for name in MARKS):
        return line

    def rewrite(match: re.Match[str]) -> str:
        tags = [tag for tag in match.group(2).split(",") if tag.strip() and not tag.strip().startswith(MARKS)]
        return match.group(1) + ",".join(tags + ([mark] if mark else [])) + match.group(3)

    if TAGS.search(line):
        return TAGS.sub(rewrite, line, count=1)
    return ADDRESS.sub(lambda match: f'{match.group(0)} category="{mark}"', line, count=1) if mark else line


def apply(feeds: Path, manifest: Path, showcase: Path, generated_at: str) -> tuple[int, set[str]]:
    """How many lines changed, and the picks that no list has."""
    marks = picks(showcase)
    found: set[str] = set()
    changed = 0
    for path in sorted(feeds.rglob("*.opml")):
        lines = path.read_text(encoding="utf-8").splitlines(keepends=True)
        after = [marked(line, marks, found) for line in lines]
        if after != lines:
            changed += sum(a != b for a, b in zip(lines, after))
            path.write_text("".join(after), encoding="utf-8")
    if changed:
        restate(feeds, manifest, generated_at)
    return changed, set(marks) - found


def main() -> None:
    root = Path(__file__).resolve().parent.parent
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--feeds", type=Path, default=root / "feedmine/Resources/Feeds")
    parser.add_argument(
        "--manifest", type=Path, default=root / "feedmine/Resources/FeedEngine/catalog-update-manifest.json"
    )
    parser.add_argument("--showcase", type=Path, default=root / "editorial/showcase")
    arguments = parser.parse_args()
    now = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    changed, missing = apply(arguments.feeds, arguments.manifest, arguments.showcase, now)
    print("changed", changed)
    if missing:
        raise SystemExit("not in the catalogue: " + ", ".join(sorted(missing)))


if __name__ == "__main__":
    main()
