import unittest
from release_tests import code_key, problem, reading

INFO = "<key>CFBundleVersion</key>\n\t<string>{}</string>\n<key>UIThing</key><string>{}</string>"
TREE = "100644 blob aaa\tfeedmine/App.swift\n100644 blob {}\tfeedmine/Info.plist"


class ReleaseTests(unittest.TestCase):
    def test_only_the_build_number_may_change_after_the_tests(self):
        tested = code_key(TREE.format("1"), INFO.format(70, "a"))
        self.assertEqual(tested, code_key(TREE.format("2"), INFO.format(71, "a")))
        self.assertNotEqual(tested, code_key(TREE.format("2"), INFO.format(70, "b")))
        self.assertNotEqual(tested, code_key(TREE.format("1").replace("aaa", "bbb"), INFO.format(70, "a")))

    def test_the_web_site_is_not_the_apps_code(self):
        site = "\n100644 blob {}\twebsite/build.py"
        tested = code_key(TREE.format("1") + site.format("a"), INFO.format(70, "a"))
        self.assertEqual(tested, code_key(TREE.format("1") + site.format("b"), INFO.format(70, "a")))

    def test_a_suite_passes_only_when_it_ran_and_nothing_failed(self):
        whole = "Executed 3 tests, with 0 failures\nExecuted 720 tests, with 2 tests skipped and 0 failures (0 unexpected)"
        self.assertIsNone(problem("app", reading(whole, 0)))
        self.assertEqual(reading(whole, 0)["ran"], 718)
        for result in [None, reading("", 0), reading("Executed 0 tests, with 0 failures", 0), reading(whole, 65),
                       reading("Executed 720 tests, with 1 failure (0 unexpected)", 65)]:
            self.assertIsNotNone(problem("app", result))


if __name__ == "__main__":
    unittest.main()
