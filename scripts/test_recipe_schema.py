import json
import subprocess
import sys
import time
import unittest
from pathlib import Path

from scripts.recipe_check import load, problems

ROOT = Path(__file__).resolve().parent.parent
FIXTURES = ROOT / "Packages/FeedRuntimeV2/Tests/FeedDomainTests/RecipeFixtures"
SCHEMA = ROOT / "feedmine/Resources/recipe-1.schema.json"


def fixtures(kind):
    return {path.name: json.loads(path.read_text(encoding="utf-8")) for path in sorted((FIXTURES / kind).glob("*.json"))}


def recipe(**lane):
    return {"format": "feedmine.recipe", "version": 1, "name": "x",
            "lanes": [{"name": "x", "share": 1, "from": {}, **lane}]}


def nested(levels):
    condition = {"media": ["video"]}
    for _ in range(levels - 1):
        condition = {"not": condition}
    return condition


class RecipeSchemaTests(unittest.TestCase):
    def test_every_valid_fixture_is_accepted(self):
        valid = fixtures("valid")
        self.assertEqual(len(valid), 35)
        for name, value in valid.items():
            with self.subTest(name):
                self.assertEqual(problems(value), [])

    def test_every_refused_fixture_is_refused_where_it_says(self):
        refused = fixtures("refused")
        self.assertEqual(len(refused), 50)
        for name, value in refused.items():
            with self.subTest(name):
                self.assertEqual(sorted(value), ["at", "recipe"])
                found = problems(value["recipe"])
                self.assertTrue(any(p.startswith(value["at"]) for p in found), found)
                # RecipeReader.swift is held to the same: this problem and no other.
                if name.startswith("look-"):
                    self.assertEqual([p.split(": ")[0] for p in found], [value["at"]])

    def test_the_limits_themselves_are_accepted(self):
        self.assertEqual(problems(recipe(**{"from": nested(5)})), [])
        addresses = [f"https://example.com/{i}" for i in range(500)]
        self.assertEqual(problems(recipe(**{"from": {"sources": addresses}})), [])

    def test_conditions_are_counted_over_the_whole_recipe(self):
        value = recipe()
        value["lanes"] = [{"name": "x", "share": 1, "from": {"any": [{}] * 19}} for _ in range(14)]
        value["exclude"] = {"matching": {"any": [{}] * 19}}
        self.assertEqual(problems(value), [])
        value["exclude"]["matching"]["not"] = {}
        self.assertEqual(problems(value), ["exclude.matching.any[18]: more than 300 conditions in the recipe"])

    def test_the_depth_limit_also_holds_for_exclusions(self):
        value = recipe()
        value["exclude"] = {"matching": nested(6)}
        self.assertTrue(problems(value)[0].startswith("exclude.matching.not.not.not.not.not: "))

    def test_absurd_nesting_is_refused_without_crashing(self):
        self.assertTrue(problems(recipe(**{"from": nested(5000)})))

    def test_a_repeated_value_is_refused(self):
        found = problems(recipe(**{"from": {"media": ["video", "video"]}}))
        self.assertTrue(found[0].startswith("lanes[0].from.media: "), found)

    def test_true_is_not_version_one(self):
        self.assertTrue(problems({**recipe(), "version": True})[0].startswith("version: "))

    def test_a_newer_version_is_the_only_problem(self):
        newer = ["version: this recipe is from a newer version of FeedMine"]
        self.assertEqual(problems({**recipe(), "version": 2}), newer)
        self.assertEqual(problems({**recipe(**{"from": nested(6)}), "version": 2, "mood": "calm"}), newer)

    def test_patterns_cover_the_whole_text(self):
        self.assertTrue(problems({**recipe(), "languages": ["pt\n"]})[0].startswith("languages[0]: "))
        self.assertTrue(problems({**recipe(), "prefer": {"media:video\n": 1}})[0].startswith("prefer.media:video"))

    def test_an_address_is_a_real_one(self):
        for address in ["http://", "https://a b", "https://a.com/x y", "https:///feed", "https://a.com/\n",
                        "https://?q=1", "https://:80/", "ftp://a.com", "https://user@/x"]:
            with self.subTest(address):
                found = problems(recipe(**{"from": {"sources": [address]}}))
                self.assertTrue(found and found[0].startswith("lanes[0].from.sources[0]: "), found)
        good = ["http://a.com", "https://a.com:8080/feed.xml?a=1&b=c#d", "https://user:pw@a.com/", "https://[::1]/x",
                "https://münchen.de/ação"]
        self.assertEqual(problems(recipe(**{"from": {"sources": good}})), [])

    def test_a_key_written_twice_is_refused(self):
        def found(condition):
            text = json.dumps(recipe(**{"from": "HERE"})).replace('"HERE"', condition)
            return problems(load(text))
        self.assertEqual(found('{"topic":["sports"],"topic":["sports"]}'), ["lanes[0].from.topic: written twice"])
        self.assertEqual(found(r'{"topic":["sports"],"t\u006fpic":["sports"]}'), ["lanes[0].from.topic: written twice"])
        self.assertEqual(found('{"any":[{},{"not":{},"not":{},"not":{}}]}'), ["lanes[0].from.any[1].not: written twice"])
        self.assertEqual(found('{"any":[{"media":["text"]},{"media":["text"]}]}'), [])

    def test_a_whole_number_may_have_a_decimal_point(self):
        self.assertEqual(problems(recipe(**{"from": {"minQuality": 70.0}})), [])
        self.assertTrue(problems(recipe(**{"from": {"minQuality": 70.5}})))
        self.assertTrue(problems(recipe(**{"from": {"minQuality": float("inf")}})))

    def test_a_lane_may_use_the_own_forms_of_the_feed(self):
        lane = {"forms": {"mine": 1}, "never": ["mine"], "rules": [{"when": {}, "use": ["mine", "card"]}]}
        value = recipe(look=lane)
        self.assertEqual(len(problems(value)), 3)
        self.assertEqual(problems({**value, "look": {"custom": {"mine": {"count": 2}}}}), [])

    def test_no_part_of_a_look_is_read_as_another_type(self):
        for look, at in [(None, "look"), ([], "look"), ({}, "look"), ({"base": True}, "look.base"),
                         ({"rhythm": 1}, "look.rhythm"), ({"never": "comic"}, "look.never"), ({"rules": [1]}, "look.rules[0]"),
                         ({"rules": [{"when": {}, "use": [["card"]]}]}, "look.rules[0].use[0]"),
                         ({"custom": []}, "look.custom"), ({"custom": {"mine": 1}}, "look.custom.mine"),
                         ({"custom": {"mine": {"lead": 1}}}, "look.custom.mine.lead"),
                         ({"custom": {"mine": {"picture": True}}}, "look.custom.mine.picture"),
                         ({"custom": {"mine": {"picture": 0}}}, "look.custom.mine.picture"),
                         ({"custom": {"mine": {"picture": {}}}}, "look.custom.mine.picture"),
                         ({"custom": {"mine": {"arrange": ["grid"], "columns": 2}}}, "look.custom.mine.arrange"),
                         ({"custom": {"mine": {"columns": 2}}}, "look.custom.mine.columns")]:
            with self.subTest(look):
                self.assertEqual([p.split(": ")[0] for p in problems({**recipe(), "look": look})], [at])

    def test_the_looks_of_the_guide_are_accepted(self):
        guide = json.loads(SCHEMA.read_text(encoding="utf-8"))["$defs"]["look"]["description"]
        examples = [line for line in guide.split("\n") if line.startswith("- ") and line.endswith("}")]
        self.assertEqual(len(examples), 7)
        for example in examples:
            with self.subTest(example):
                look = json.loads(example[example.index(": {") + 2:])
                self.assertEqual(problems({**recipe(), "look": look}), [])

    def test_schema_matches_the_catalogue(self):
        run = subprocess.run([sys.executable, str(ROOT / "scripts/recipe_schema.py"), "--check"],
                             cwd=ROOT, capture_output=True, text=True)
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)

    def test_the_manual_says_where_the_look_goes(self):
        manual = json.loads(SCHEMA.read_text(encoding="utf-8"))["description"]
        self.assertIn("goes in `look`, and only when the person asks", manual)
        combine = manual[manual.index("HOW TO COMBINE"):manual.index("WHAT A RECIPE CANNOT SAY")]
        for word in ("`look`", "`rhythm`", "`sets`", "`variety`", "(`faces-2`", "one `look` still holds more than 20",
                     "forms are all in that lane's `never`"):
            self.assertIn(word, combine)
        self.assertNotIn("30", combine[combine.index("(c)"):])
        self.assertNotIn("length or duration", manual)

    def test_a_flood_of_own_forms_costs_little(self):
        value = {**recipe(), "look": {"custom": {f"form-{i}": {} for i in range(20_000)}}}
        value["lanes"] = [{"look": {"never": ["frm"]}} for _ in range(20_000)]
        started = time.monotonic()
        self.assertTrue(problems(value))
        self.assertLess(time.monotonic() - started, 5)

    def test_pieces_that_cannot_work_together(self):
        rules = [{"when": {}, "use": ["plates", "mural"]}]
        self.assertEqual(problems(recipe(look={"never": ["plates"], "rules": rules})), [])
        feed = {"never": ["plates", "mural"]}
        self.assertEqual(problems({**recipe(look={"rules": rules}), "look": feed}), [])
        self.assertEqual(len(problems(recipe(look={"never": ["platz"], "rules": [{"when": {}, "use": ["platz"]}]}))), 2)
        for over, under, fits in [(40, 42, True), (40, 41, False), (80, 40, False)]:
            when = {"titleOver": over, "titleUnder": under}
            self.assertEqual(not problems(recipe(look={"rules": [{"when": when, "use": ["card"]}]})), fits, when)
        for needs, fits in [({"any": [{"media": ["text"]}, {"media": ["audio"]}]}, True), ({"any": [{"media": ["text"]}, {}]}, True),
                            ({"all": [{"media": ["text"]}, {"titleUnder": 9}]}, False), ({"not": {"media": ["text"]}}, True)]:
            form = {"measure": "duration", "needs": needs}
            self.assertEqual(not problems(recipe(look={"custom": {"mine": form}})), fits, needs)

    def test_a_value_that_is_not_text_is_the_only_problem(self):
        def found(look):
            return [p.split(": ")[0] for p in problems({**recipe(), "look": look})]
        self.assertEqual(found({"never": ["plates"], "rules": [{"when": {}, "use": ["plates", 5]}]}), ["look.rules[0].use[1]"])
        for needs, at in [({"media": ["text", 5]}, "media[1]"), ({"all": [{"media": [5, "text"]}]}, "all[0].media[0]"),
                          ({"any": [{"media": ["text"]}, {"media": ["forum", None]}]}, "any[1].media[1]")]:
            form = {"measure": "duration", "needs": needs}
            self.assertEqual(found({"custom": {"mine": form}}), [f"look.custom.mine.needs.{at}"])

    def test_compact_schema_stays_within_its_bound(self):
        schema = json.loads(SCHEMA.read_text(encoding="utf-8"))
        self.assertLess(len(json.dumps(schema, ensure_ascii=False, separators=(",", ":"))), 64_000)


if __name__ == "__main__":
    unittest.main()
