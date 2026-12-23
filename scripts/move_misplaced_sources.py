#!/usr/bin/env python3
"""Move the sources listed in country-misplacements.csv out of their country, into their own topic.

They were found by the name of a place ("Sucre", "Salto", "Constantine") and have nothing to do with the
country they were filed under. None is removed: each keeps its identity, topic and subcategory. Rebuild
catalog.sqlite afterwards with scripts/build_catalog.py.
"""

from __future__ import annotations

import argparse
import csv
import hashlib
import json
import re
from datetime import datetime, timezone
from pathlib import Path

ATTRIBUTE = re.compile(r'(feedmineSourceId|feedmineTopic|feedmineSubcategory)="([^"]*)"')


def topic_file(feeds: Path, topic: str) -> Path:
    name = topic.replace("&amp;", "&").replace(" ", "_")
    found = [path for path in feeds.glob(f"*_{name}/*.opml") if path.parent.name.split("_", 1)[1] == name]
    if len(found) != 1:
        raise ValueError(f"no single file for topic {topic!r}")
    return found[0]


def move(feeds: Path, manifest_path: Path, listing: Path, generated_at: str) -> int:
    with listing.open(newline="", encoding="utf-8") as handle:
        listed = {(row["country"], row["source_id"]) for row in csv.DictReader(handle)}

    kept: dict[Path, str] = {}
    arriving: dict[tuple[Path, str], list[str]] = {}
    moved = 0
    for path in sorted((feeds / "90_countries").rglob("*.opml")):
        country = path.relative_to(feeds / "90_countries").parts[0]
        staying = []
        for line in path.read_text(encoding="utf-8").splitlines(keepends=True):
            of = dict(ATTRIBUTE.findall(line))
            if (country, of.get("feedmineSourceId")) not in listed:
                staying.append(line)
                continue
            place = topic_file(feeds, of["feedmineTopic"]), of["feedmineSubcategory"]
            arriving.setdefault(place, []).append("      " + line.lstrip())
            moved += 1
        kept[path] = "".join(staying)
    if moved == 0:
        return 0

    for (path, group), lines in arriving.items():
        text = kept.get(path) or path.read_text(encoding="utf-8")
        start = text.find(f'    <outline text="{group}"')
        if start < 0:
            raise ValueError(f"no group {group!r} in {path.name}")
        end = text.index("\n    </outline>\n", start) + 1
        kept[path] = text[:end] + "".join(lines) + text[end:]

    for path, text in kept.items():
        path.write_text(text, encoding="utf-8")

    manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    for entry in manifest["files"]:
        data = (feeds.parent / entry["path"]).read_bytes()
        entry["bytes"], entry["sha256"] = len(data), hashlib.sha256(data).hexdigest()
    manifest["revision"] += 1
    manifest["generatedAt"] = generated_at
    manifest_path.write_text(json.dumps(manifest, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    return moved


def main() -> None:
    root = Path(__file__).resolve().parent.parent
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--feeds", type=Path, default=root / "feedmine/Resources/Feeds")
    parser.add_argument(
        "--manifest", type=Path, default=root / "feedmine/Resources/FeedEngine/catalog-update-manifest.json"
    )
    parser.add_argument("--listing", type=Path, default=root / "editorial/feed-curation/country-misplacements.csv")
    arguments = parser.parse_args()
    now = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    print("moved", move(arguments.feeds, arguments.manifest, arguments.listing, now))


if __name__ == "__main__":
    main()
