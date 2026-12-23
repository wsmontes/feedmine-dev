#!/usr/bin/env python3
"""Corrects, in the OPML files, languages that a source's own name contradicts.

A detector run over a batch of YouTube channels took Japanese for "pt", Thai for "vi", Arabic for "da" and Greek for
"ro". A name written in one of those scripts settles the language. A channel of the same batch with a Latin name does
not: when its language is not one its country publishes in, it goes back to "und", which claims nothing.

    python3 scripts/correct_catalog_languages.py [--write]
"""

from __future__ import annotations

import argparse
import collections
import html
import re
from pathlib import Path

ROOT = Path("feedmine/Resources/Feeds")
OUTLINE = re.compile(r"<outline\b[^>]*\bxmlUrl=[^>]*>")
SPEAKS = {
    "kana": {"ja"}, "hangul": {"ko"}, "thai": {"th"}, "greek": {"el"}, "hebrew": {"he", "iw", "yi"},
    "arabic": {"ar", "fa", "ur", "ps", "ku", "ckb", "sd", "ug", "pa"},
    "cyrillic": {"ru", "uk", "bg", "sr", "mk", "be", "kk", "ky", "mn", "tg", "tt", "uz"},
    "devanagari": {"hi", "mr", "ne", "sa"}, "han": {"zh", "ja", "ko", "yue"},
}
RANGES = {
    "kana": "\u3040-\u30ff", "hangul": "\uac00-\ud7af", "thai": "\u0e00-\u0e7f", "greek": "\u0370-\u03ff",
    "hebrew": "\u0590-\u05ff", "arabic": "\u0600-\u06ff", "cyrillic": "\u0400-\u04ff",
    "devanagari": "\u0900-\u097f", "han": "\u4e00-\u9fff",
}


def attribute(tag: str, name: str) -> str | None:
    found = re.search(rf'\s{name}="([^"]*)"', tag)
    return html.unescape(found.group(1)) if found else None


def script_of(name: str) -> str | None:
    """The script most of the name is written in, when that says something about the language."""
    letters = sum(c.isalpha() for c in name)
    counts = {script: len(re.findall(f"[{chars}]", name)) for script, chars in RANGES.items()}
    if counts["kana"] >= 2 and (counts["kana"] + counts["han"]) * 2 >= letters:
        return "kana"
    script = max(counts, key=counts.get)
    return script if counts[script] >= 3 and counts[script] * 2 >= letters else None


def language_of(name: str, script: str, country: str | None) -> str | None:
    """None when the script is shared and nothing tells which of its languages this is."""
    low = name.lower()
    if script == "arabic":
        if re.search("[ٹڈڑے]", name):
            return "ur"
        if country == "iran":
            return "fa"
        # Persian, Urdu and Kurdish share these letters, and in these countries so does everything else.
        if re.search("[پچژگڵێۆ]", name) or country in ("pakistan", "india", "afghanistan"):
            return None
        return "ar"
    if script == "cyrillic":
        for letters, code in (("[іїєґ]", "uk"), ("ў", "be"), ("[ђћљњџ]", "sr"), ("[ѓќѕ]", "mk"), ("[ыэё]", "ru")):
            if re.search(letters, low):
                if letters == "[іїєґ]" and country in ("belarus", "kazakhstan"):
                    return None
                return code
        return {"bulgaria": "bg", "serbia": "sr", "russia": "ru"}.get(country or "")
    if script == "devanagari":
        return {"nepal": "ne", "india": "mr" if "ळ" in name else "hi"}.get(country or "")
    if script == "han":
        return {"japan": "ja", "taiwan": "zh", "china": "zh", "singapore": "zh", "malaysia": "zh"}.get(country or "")
    return {"kana": "ja", "hangul": "ko", "thai": "th", "greek": "el", "hebrew": "he"}[script]


def country_of(path: Path) -> str | None:
    parts = path.relative_to(ROOT).parts
    return parts[1] if parts[0] == "90_countries" and len(parts) > 1 else None


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("--write", action="store_true")
    write = parser.parse_args().write
    files = {path: path.read_text(encoding="utf-8") for path in sorted(ROOT.rglob("*.opml"))}

    published: dict[str, collections.Counter] = collections.defaultdict(collections.Counter)
    for path, text in files.items():
        if country := country_of(path):
            for tag in OUTLINE.findall(text):
                if "youtube.com" not in tag and (spoken := attribute(tag, "language")) and spoken != "und":
                    published[country][spoken.split("-")[0]] += 1
    local = {
        country: {code for code, n in counts.items() if n * 20 >= sum(counts.values())} | {"en"}
        for country, counts in published.items()
    }

    changes: collections.Counter = collections.Counter()
    for path, text in files.items():
        country = country_of(path)

        def corrected(match: re.Match) -> str:
            tag = match.group(0)
            stated = attribute(tag, "language")
            if stated is None:
                return tag
            name, base = attribute(tag, "title") or attribute(tag, "text") or "", stated.split("-")[0]
            script = script_of(name)
            if script:
                if base in SPEAKS[script]:
                    return tag
                right = language_of(name, script, country) or "und"
            elif "youtube.com" in tag and country and base != "und" and base not in local.get(country, {base}):
                right = "und"
            else:
                return tag
            if right == stated:
                return tag
            changes[(base, right)] += 1
            return re.sub(r'(\slanguage=")[^"]*"', rf'\g<1>{right}"', tag, count=1)

        fixed = OUTLINE.sub(corrected, text)
        if write and fixed != text:
            path.write_text(fixed, encoding="utf-8")
    print(sum(changes.values()), "sources")
    for (old, new), n in changes.most_common():
        print(f"{n:5} {old} -> {new}")


if __name__ == "__main__":
    main()
