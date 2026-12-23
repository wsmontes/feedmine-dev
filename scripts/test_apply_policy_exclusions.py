import csv
import hashlib
import json
import tempfile
import unittest
from pathlib import Path

from scripts.apply_policy_exclusions import apply, unmistakable

OPML = """<?xml version='1.0' encoding='utf-8'?>
<opml version="2.0">
  <body>
    <outline text="News" title="News">
      <outline text="Keep" title="Keep" type="rss" xmlUrl="https://a.test/keep" feedmineSourceId="keep" />
      <outline text="Drop" title="Drop" type="rss" xmlUrl="https://a.test/drop" feedmineSourceId="drop" />
    </outline>
  </body>
</opml>
"""


class ApplyPolicyExclusionsTests(unittest.TestCase):
    def test_removes_the_listed_sources_and_restates_the_manifest(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            feed = root / "Feeds" / "01_News" / "01_News.opml"
            feed.parent.mkdir(parents=True)
            feed.write_text(OPML, encoding="utf-8")
            manifest = root / "manifest.json"
            manifest.write_text(json.dumps({
                "revision": 5, "schemaVersion": 1, "generatedAt": "x", "sourceCount": 2, "fileCount": 1,
                "files": [{"path": "Feeds/01_News/01_News.opml", "bytes": 1, "sha256": "0"}],
            }))
            exclusions = root / "exclusions.csv"
            exclusions.write_text("source_id,reason\ndrop,spam\n")

            self.assertEqual(apply(root / "Feeds", manifest, exclusions, "2026-12-22T00:00:00Z"), 1)
            self.assertEqual(feed.read_text(), OPML.replace(OPML.splitlines(True)[5], ""))
            stated = json.loads(manifest.read_text())
            self.assertEqual((stated["revision"], stated["sourceCount"]), (6, 1))
            data = feed.read_bytes()
            self.assertEqual(stated["files"][0]["bytes"], len(data))
            self.assertEqual(stated["files"][0]["sha256"], hashlib.sha256(data).hexdigest())

            self.assertEqual(apply(root / "Feeds", manifest, exclusions, "later"), 0)
            self.assertEqual(json.loads(manifest.read_text())["revision"], 6, "nothing removed, nothing restated")

    def test_the_shipped_catalogue_has_none_of_the_listed_sources_nor_unmistakable_ones(self):
        repository = Path(__file__).resolve().parent.parent
        with (repository / "editorial/feed-curation/policy-exclusions.csv").open(encoding="utf-8") as handle:
            listed = {row["source_id"] for row in csv.DictReader(handle)}
        text = "\n".join(
            path.read_text(encoding="utf-8")
            for path in sorted((repository / "feedmine/Resources/Feeds").rglob("*.opml"))
        )
        self.assertEqual([source for source in listed if f'"{source}"' in text], [])
        self.assertEqual([line.strip()[:160] for line in text.splitlines() if unmistakable(line)], [])


if __name__ == "__main__":
    unittest.main()
