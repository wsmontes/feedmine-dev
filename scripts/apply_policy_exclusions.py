#!/usr/bin/env python3
"""Remove the sources listed in policy-exclusions.csv from the bundled OPML files.

The list is the record of why a source is not in the catalogue. This applies it to the tree the app ships,
and restates the update manifest. Rebuild catalog.sqlite afterwards with scripts/build_catalog.py.
"""

from __future__ import annotations

import argparse
import csv
import hashlib
import json
import re
from datetime import datetime, timezone
from pathlib import Path

SOURCE_ID = re.compile(r'feedmineSourceId="([^"]+)"')

# Words with no innocent use in a source's own metadata. Judgement calls belong in the list, not here.
UNMISTAKABLE = re.compile(
    r"\bbokep|pornhub|xvideos|xhamster|xnxx\.|\bporn (?:videos?|clips?|scenes?)|porn,|,porn\b(?! industry)|"
    r"\badult videos?\b|\bcall girls?\b|escort services?|erotic stories|หนังโป๊|"
    r"\biptv\b.{0,40}(?:links?|m3u|playlists?|codes)|\bmod apk\b|\btorrent (?:bluray|download)|crack(?:ed)? software|"
    r"online casino,|,online casino|casino bonus|casino reviews?,|\btogel\b|slot gacor|sbobet",
    re.IGNORECASE,
)


def unmistakable(line: str) -> bool:
    return "xmlUrl=" in line and UNMISTAKABLE.search(line) is not None


def restate(feeds: Path, manifest_path: Path, generated_at: str, removed: int = 0) -> None:
    """Says in the update manifest what the files are now, as a new revision."""
    manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    for entry in manifest["files"]:
        data = (feeds.parent / entry["path"]).read_bytes()
        entry["bytes"], entry["sha256"] = len(data), hashlib.sha256(data).hexdigest()
    manifest["revision"] += 1
    manifest["sourceCount"] -= removed
    manifest["generatedAt"] = generated_at
    manifest_path.write_text(json.dumps(manifest, indent=2, sort_keys=True) + "\n", encoding="utf-8")


def apply(feeds: Path, manifest_path: Path, exclusions: Path, generated_at: str) -> int:
    with exclusions.open(newline="", encoding="utf-8") as handle:
        listed = {row["source_id"].strip() for row in csv.DictReader(handle)}

    def is_listed(line: str) -> bool:
        match = SOURCE_ID.search(line)
        return match is not None and match.group(1) in listed

    removed = 0
    for path in sorted(feeds.rglob("*.opml")):
        lines = path.read_text(encoding="utf-8").splitlines(keepends=True)
        kept = [line for line in lines if not is_listed(line)]
        if len(kept) < len(lines):
            removed += len(lines) - len(kept)
            path.write_text("".join(kept), encoding="utf-8")
    if removed == 0:
        return 0

    restate(feeds, manifest_path, generated_at, removed=removed)
    return removed


def main() -> None:
    root = Path(__file__).resolve().parent.parent
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--feeds", type=Path, default=root / "feedmine/Resources/Feeds")
    parser.add_argument(
        "--manifest", type=Path, default=root / "feedmine/Resources/FeedEngine/catalog-update-manifest.json"
    )
    parser.add_argument("--exclusions", type=Path, default=root / "editorial/feed-curation/policy-exclusions.csv")
    arguments = parser.parse_args()
    now = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    print("removed", apply(arguments.feeds, arguments.manifest, arguments.exclusions, now))


if __name__ == "__main__":
    main()
