"""Every language the reader can choose has every text the app shows, in that language's own writing."""

import json
import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent / "feedmine"
PLACEHOLDER = re.compile(r"%(?:\d+\$)?(?:lld|@)")
WRITING = {
    "ar": "\u0600-\u06ff", "he": "\u0590-\u05ff", "el": "\u0370-\u03ff\u1f00-\u1fff", "hi": "\u0900-\u097f",
    "th": "\u0e00-\u0e7f", "ru": "\u0400-\u04ff", "uk": "\u0400-\u04ff", "ja": "\u3040-\u30ff\u4e00-\u9fff",
    "ko": "\uac00-\ud7af", "zh-Hans": "\u4e00-\u9fff", "zh-Hant": "\u4e00-\u9fff",
}
# Names, and texts that are the same word everywhere.
SAME = re.compile(r"\b(?:via|from)\b|FeedMine|Feedmine|feedmine\.app|OPML|RSS|SF Mono|New York|Georgia|San Francisco|Podcasts?|FeedKit|GitHub|OK|min\b")


RIGHT_TO_LEFT = ("ar", "he")
RIGHT_TO_LEFT_MARK = "\u200f"


def starts_backwards(text: str) -> bool:
    """iOS lays a paragraph out by its first letter: a Latin name there turns a Hebrew sentence around."""
    for line in text.split("\n"):
        first = re.search("%(?:\\d+\\$)?@|[A-Za-z\u0590-\u06ff\u200f]", line.replace("lld", ""))
        if first and re.search("[\u0590-\u06ff]", line) and re.match("[%A-Za-z]", first[0]):
            return True
    return False


def problems(language: str, strings: dict) -> list[str]:
    found = []
    for key, entry in strings.items():
        # German has every live text: what it lacks is a name or a debug label.
        if "de" not in entry.get("localizations", {}) or "ja" not in entry["localizations"]:
            continue
        value = entry["localizations"].get(language, {}).get("stringUnit", {}).get("value")
        if not value:
            found.append(f"missing: {key}")
            continue
        wanted, stated = PLACEHOLDER.findall(key), PLACEHOLDER.findall(value)
        # The second placeholder of the tip is a plural "s": Portuguese uses it twice, most languages must not print it.
        if len(wanted) != len(stated) and not (key.startswith("Tip: ") and stated[0] == "%1$lld"):
            found.append(f"placeholders: {key} -> {value}")
        if language in RIGHT_TO_LEFT and starts_backwards(value):
            found.append(f"direction: {key} -> {value}")
        words = re.search(r"[A-Za-z]{3}", SAME.sub("", PLACEHOLDER.sub("", key)))
        symbol = re.fullmatch(r"[a-z0-9]+(\.[a-z0-9]+)*", key)
        if words and not symbol and language in WRITING and not re.search(f"[{WRITING[language]}]", value):
            found.append(f"writing: {key} -> {value}")
    return found


SHOWN = re.compile(
    r'(?<![A-Za-z.])(?:Text|Label|Button|Toggle|Section|LabeledContent|Picker|Menu|TextField|NavigationLink|ProgressView'
    r'|Link|ContentUnavailableView|String\(localized:)\(?\s*(?:quiet:\s*)?"((?:[^"\\\n]|\\.)*)"'
    r'|\.(?:navigationTitle|accessibilityLabel|accessibilityHint)\((?:Text\()?"((?:[^"\\\n]|\\.)*)"'
    r'|"((?:[^"\\\n]|\\.)*)"\.shown'
)


def key_of(literal: str) -> str:
    """The catalogue's form of a Swift literal: each interpolation is one placeholder."""
    out, index = "", 0
    while index < len(literal):
        if literal.startswith("\\(", index):
            depth, index = 1, index + 2
            while depth and index < len(literal):
                depth += (literal[index] == "(") - (literal[index] == ")")
                index += 1
            out += "%"
        else:
            out += literal[index]
            index += 1
    return out.replace("\\n", "\n")


class InterfaceLanguagesTests(unittest.TestCase):
    def test_every_text_on_a_screen_is_in_the_catalogue(self):
        strings = json.loads((ROOT / "Resources/Localizable.xcstrings").read_text(encoding="utf-8"))["strings"]
        known = {PLACEHOLDER.sub("%", key) for key, entry in strings.items() if "ja" in entry.get("localizations", {})}
        missing = []
        for path in sorted(ROOT.rglob("*.swift")):
            code = "\n".join("" if line.lstrip().startswith("//") else line for line in path.read_text(encoding="utf-8").split("\n"))
            for match in SHOWN.finditer(code):
                literal = next(group for group in match.groups() if group is not None)
                # A quote inside an interpolation cuts the literal short: nothing to compare.
                if literal.endswith("\\") or literal.count("(") != literal.count(")"):
                    continue
                key = key_of(literal)
                if re.search("[A-Za-z]{2}", key) and key not in known and key != "FeedMine":
                    missing.append(f"{path.name}: {key}")
        self.assertEqual(missing, [])

    def test_every_language_offered_is_complete(self):
        strings = json.loads((ROOT / "Resources/Localizable.xcstrings").read_text(encoding="utf-8"))["strings"]
        offered = re.findall(r'Language\(code: "([^"]+)"', (ROOT / "Services/LocaleManager.swift").read_text())
        self.assertGreater(len(offered), 30)
        for language in offered:
            if not language.startswith("en"):  # English is the key itself.
                with self.subTest(language=language):
                    self.assertEqual(problems(language, strings), [])


if __name__ == "__main__":
    unittest.main()
