import csv
import hashlib
import json
import re
import tempfile
import unittest
from pathlib import Path

from scripts.move_misplaced_sources import move

HEAD = "<?xml version='1.0' encoding='utf-8'?>\n<opml version=\"2.0\">\n  <body>\n"
TAIL = "  </body>\n</opml>\n"


def feed(name, topic="Arts &amp; Culture", group="Visual Arts", indent="      "):
    return (f'{indent}<outline text="{name}" xmlUrl="https://a.test/{name}" feedmineSourceId="{name}" '
            f'feedmineTopic="{topic}" feedmineSubcategory="{group}" />\n')


class MoveMisplacedSourcesTests(unittest.TestCase):
    def test_a_listed_source_leaves_its_country_for_its_own_topic_and_group(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            topic = root / "Feeds" / "02_Arts_&_Culture" / "02_Arts_&_Culture.opml"
            country = root / "Feeds" / "90_countries" / "algeria" / "algeria.opml"
            for path in (topic, country):
                path.parent.mkdir(parents=True)
            topic.write_text(
                HEAD + '    <outline text="Visual Arts" title="Visual Arts">\n' + feed("there") + "    </outline>\n" + TAIL,
                encoding="utf-8",
            )
            country.write_text(
                HEAD + '    <outline text="Arts &amp; Culture">\n      <outline text="Visual Arts">\n'
                + feed("stays", indent=" " * 8) + feed("goes", indent=" " * 8)
                + "      </outline>\n    </outline>\n" + TAIL,
                encoding="utf-8",
            )
            manifest = root / "manifest.json"
            manifest.write_text(json.dumps({"revision": 6, "generatedAt": "x", "sourceCount": 3, "files": [
                {"path": path.relative_to(root).as_posix(), "bytes": 1, "sha256": "0"} for path in (topic, country)
            ]}))
            listed = root / "listed.csv"
            listed.write_text("source_id,country,title,evidence\ngoes,algeria,goes,x\nthere,peru,there,x\n")

            self.assertEqual(move(root / "Feeds", manifest, listed, "now"), 1)
            self.assertNotIn("goes", country.read_text())
            self.assertIn("stays", country.read_text())
            self.assertIn(feed("there") + feed("goes") + "    </outline>", topic.read_text())
            stated = json.loads(manifest.read_text())
            self.assertEqual((stated["revision"], stated["sourceCount"]), (7, 3), "moved, none lost")
            for entry in stated["files"]:
                data = (root / entry["path"]).read_bytes()
                self.assertEqual((entry["bytes"], entry["sha256"]), (len(data), hashlib.sha256(data).hexdigest()))

            self.assertEqual(move(root / "Feeds", manifest, listed, "later"), 0)
            self.assertEqual(json.loads(manifest.read_text())["revision"], 7)

    def test_the_shipped_countries_have_none_of_the_listed_sources_and_none_was_lost(self):
        repository = Path(__file__).resolve().parent.parent
        with (repository / "editorial/feed-curation/country-misplacements.csv").open(encoding="utf-8") as handle:
            listed = {(row["country"], row["source_id"]) for row in csv.DictReader(handle)}
        feeds = repository / "feedmine/Resources/Feeds"
        placed = {}
        for path in feeds.rglob("*.opml"):
            for source in re.findall(r'feedmineSourceId="([^"]+)"', path.read_text(encoding="utf-8")):
                placed.setdefault(source, []).append(path.relative_to(feeds).parts)
        self.assertEqual([x for x in listed if any(p[:2] == ("90_countries", x[0]) for p in placed.get(x[1], []))], [])
        with (repository / "editorial/feed-curation/policy-exclusions.csv").open(encoding="utf-8") as handle:
            excluded = {row["source_id"] for row in csv.DictReader(handle)}
        self.assertEqual([source for _, source in listed if source not in placed and source not in excluded], [])
        self.assertEqual([source for source, places in placed.items() if len(places) > 1], [])


if __name__ == "__main__":
    unittest.main()
