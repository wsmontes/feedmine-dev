import json
import tempfile
import unittest
from pathlib import Path

from scripts.apply_showcase import apply


class ApplyShowcaseTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)
        self.feeds = self.root / "Feeds"
        self.feeds.mkdir()
        (self.root / "showcase").mkdir()
        self.opml = self.feeds / "a.opml"
        self.opml.write_text(
            '<outline title="A" xmlUrl="https://www.a.test/feed/" category="space,art" />\n'
            '<outline title="B" xmlUrl="https://b.test/feed?a=1&amp;b=2" />\n'
            '<outline title="C" xmlUrl="https://c.test/feed" category="x" />\n'
        )
        self.manifest = self.root / "manifest.json"
        self.manifest.write_text(json.dumps(
            {"revision": 4, "sourceCount": 3, "files": [{"path": "Feeds/a.opml", "bytes": 0, "sha256": ""}]}
        ))

    def pick(self, *rows):
        (self.root / "showcase/en.csv").write_text("theme,kind,title,url\n" + "".join(row + "\n" for row in rows))
        return apply(self.feeds, self.manifest, self.root / "showcase", "now")

    def test_picks_are_tagged_once_and_follow_the_list(self):
        rows = ["science,,A,https://a.test/feed", "music,gem,B,https://b.test/feed?a=1&b=2"]
        self.assertEqual(self.pick(*rows), (2, set()))
        text = self.opml.read_text()
        self.assertIn('category="space,art,showcase:science"', text)
        self.assertIn('category="gem:music"', text)
        self.assertIn('category="x"', text)
        manifest = json.loads(self.manifest.read_text())
        self.assertEqual((manifest["revision"], manifest["sourceCount"]), (5, 3))

        self.assertEqual(self.pick(*rows), (0, set()), "nothing moved, so nothing is a new revision")
        self.assertEqual(json.loads(self.manifest.read_text())["revision"], 5)

        self.assertEqual(self.pick("art,,A,https://a.test/feed".replace("art", "arts", 1))[0], 2)
        self.assertIn('category="space,art,showcase:arts"', self.opml.read_text())
        self.assertNotIn("gem:", self.opml.read_text())

    def test_a_pick_the_catalogue_does_not_have_is_said(self):
        self.assertEqual(len(self.pick("science,,Z,https://z.test/feed")[1]), 1)

    def test_a_theme_nobody_knows_is_refused(self):
        with self.assertRaises(ValueError):
            self.pick("sciense,,A,https://a.test/feed")


if __name__ == "__main__":
    unittest.main()
