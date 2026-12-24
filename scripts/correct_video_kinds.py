#!/usr/bin/env python3
"""Takes "video" away from sources that publish none, so that the Videos filter brings only videos.

Sites about video games were taken for video, and so were some podcasts. Of the 84 sources marked
"video" outside YouTube, 72 answered on 2026-12-23: ten are podcasts, the others publish articles, and none is a video
channel. The 12 that did not answer are article sites by their name and address.
Rebuild catalog.sqlite afterwards with scripts/build_catalog.py.

    python3 scripts/correct_video_kinds.py
"""

from __future__ import annotations

import hashlib
import json
import re
from datetime import datetime, timezone
from pathlib import Path

OUTLINE = re.compile(r'<outline\b[^>]*\bxmlUrl="([^"]*)"[^>]*>')
PODCASTS = {
    "https://media.rss.com/escuela-brasil-montevideo/feed.xml",
    "https://feeds.ivoox.com/feed_fg_f1126082_filtro_1.xml",
    "https://rss2.flightcast.com/zjbdkvgxxgww962mcnprryjo.xml",
    "https://feeds.megaphone.fm/OLD5345909472",
    "https://feeds.megaphone.fm/LEME9795629446",
    "https://feeds.transistor.fm/the-double-win-a602ba7a-b838-4bd2-91e5-5215cbb0a6a8",
    "https://feeds.libsyn.com/shapedbydog",
    "https://feeds.libsyn.com/dataviztoday",
    "https://feeds.libsyn.com/poetasradio",
    "https://anchor.fm/s/fe838bec/podcast/rss",
}


def corrected(text: str) -> tuple[str, int]:
    changed = 0

    def fix(match: re.Match) -> str:
        nonlocal changed
        tag, address = match.group(0), match.group(1)
        if 'feedmineMediaKind="video"' not in tag or "youtube.com/" in address:
            return tag
        changed += 1
        kind = "audio" if address in PODCASTS else "text"
        return tag.replace('feedmineMediaKind="video"', f'feedmineMediaKind="{kind}"')

    return OUTLINE.sub(fix, text), changed


def correct(feeds: Path, manifest_path: Path, generated_at: str) -> int:
    total = 0
    for path in sorted(feeds.rglob("*.opml")):
        text, changed = corrected(path.read_text(encoding="utf-8"))
        if changed:
            path.write_text(text, encoding="utf-8")
            total += changed
    if total:
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
        for entry in manifest["files"]:
            data = (feeds.parent / entry["path"]).read_bytes()
            entry["bytes"], entry["sha256"] = len(data), hashlib.sha256(data).hexdigest()
        manifest["revision"] += 1
        manifest["generatedAt"] = generated_at
        manifest_path.write_text(json.dumps(manifest, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    return total


if __name__ == "__main__":
    resources = Path(__file__).resolve().parent.parent / "feedmine/Resources"
    now = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    print("corrected", correct(resources / "Feeds", resources / "FeedEngine/catalog-update-manifest.json", now))
