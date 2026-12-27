import json
import unittest
from pathlib import Path

from scripts.build_catalog import scan_opml, topic_path

ROOT = Path(__file__).resolve().parents[1]


class BuildCatalogTests(unittest.TestCase):
    def test_a_topic_is_written_as_the_app_writes_it(self):
        self.assertEqual(topic_path("Technology & Science", "Space & Astronomy"), "technology-science/space-astronomy")
        self.assertEqual(topic_path("Sports", None), "sports")
        self.assertIsNone(topic_path(None, None))
        self.assertIsNone(topic_path(" & ", "Football"))

    def test_the_schema_knows_the_topic_of_every_source(self):
        schema = json.loads((ROOT / "feedmine/Resources/recipe-1.schema.json").read_text(encoding="utf-8"))
        known = {value["const"] for value in schema["$defs"]["topic"]["oneOf"]}
        occurrences, _, _, _ = scan_opml(ROOT / "feedmine/Resources/Feeds")
        paths = {occurrence.topic for occurrence in occurrences}
        self.assertNotIn(None, paths)
        # The schema leaves out the subtopic of a topic that has only one.
        self.assertEqual({path for path in paths if path not in known and path.split("/")[0] not in known}, set())


if __name__ == "__main__":
    unittest.main()
