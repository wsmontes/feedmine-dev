import sqlite3
import unittest
from pathlib import Path

from scripts.correct_video_kinds import OUTLINE, corrected

RESOURCES = Path(__file__).resolve().parent.parent / "feedmine/Resources"


def tag(address, kind="video"):
    return f'<outline text="a" xmlUrl="{address}" feedmineMediaKind="{kind}" />'


class CorrectVideoKindsTests(unittest.TestCase):
    def test_a_site_becomes_text_a_podcast_audio_and_a_channel_stays(self):
        channel = "https://www.youtube.com/feeds/videos.xml?channel_id=1"
        podcast = "https://feeds.libsyn.com/poetasradio"
        text, changed = corrected(tag("https://games.test/feed") + tag(podcast) + tag(channel))
        self.assertEqual(changed, 2)
        self.assertEqual(text, tag("https://games.test/feed", "text") + tag(podcast, "audio") + tag(channel))

    def test_the_shipped_catalogue_calls_only_channels_video(self):
        wrong = [
            match.group(1)
            for path in (RESOURCES / "Feeds").rglob("*.opml")
            for match in OUTLINE.finditer(path.read_text(encoding="utf-8"))
            if 'feedmineMediaKind="video"' in match.group(0) and "youtube.com/" not in match.group(1)
        ]
        self.assertEqual(wrong, [])

    def test_the_shipped_database_agrees(self):
        database = sqlite3.connect(f"file:{RESOURCES}/FeedEngine/catalog.sqlite?mode=ro", uri=True)
        self.addCleanup(database.close)
        count = database.execute(
            "SELECT count(*) FROM catalog_source WHERE media_kind = 'video' AND request_url NOT LIKE '%youtube.com/%'"
        ).fetchone()[0]
        self.assertEqual(count, 0)


if __name__ == "__main__":
    unittest.main()
