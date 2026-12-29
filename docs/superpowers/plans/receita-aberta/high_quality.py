"""Compare turns in isolation. This does not measure network supply, launch time or a real device."""
import collections
import json
import re
import sqlite3
from pathlib import Path

ROOT = Path(__file__).resolve().parents[4]
DB = ROOT / "feedmine/Resources/FeedEngine/catalog.sqlite"
SCORER = ROOT / "feedmine/Services/PresetScorer.swift"


def example():
    text = SCORER.read_text()
    bars = text.split("private static let shares:", 1)[1].split("]", 2)[1]
    every = {name: int(n) for name, n in re.findall(r'"(\w+)": (\d+)', bars)}
    with sqlite3.connect(DB.as_uri() + "?mode=ro", uri=True) as db:
        marked = {tag for (tags,) in db.execute("select tags from catalog_source where tags is not null")
                  for tag in tags.split(",") if tag.startswith(("gem:", "showcase:"))}
    gems = sorted(tag for tag in marked if tag.startswith("gem:"))
    names = sorted(tag.split(":")[1] for tag in marked if tag.startswith("showcase:"))
    periods = {"gem": 6, **{name: every.get(name, 34) for name in names}, "narrow": 60, "other": 8}
    narrow = re.findall(r'"([^"]+)"', text.split("private static let narrow: Set<String> = [", 1)[1].split("]", 1)[0])
    selectors = {"gem": {"tags": gems}, **{name: {"tags": ["showcase:" + name]} for name in names},
                 "narrow": {"minQuality": 85, "any": [{"media": ["video"]}] +
                           [{"tags": narrow[i:i+20]} for i in range(0, len(narrow), 20)]},
                 "other": {"minQuality": 85}}
    lanes = [{"name": key, "share": round(100 / n, 2), "from": selectors[key]} for key, n in periods.items()]
    return {"format": "feedmine.recipe", "version": 1, "name": "High Quality", "lanes": lanes}, periods


def compare(recipe, periods, count=300):
    # Model one continuously stocked queue per section. Use file order to break ties.
    last, old, new = {}, collections.Counter(), collections.Counter()
    credit = dict.fromkeys(periods, 0.0)
    shares = {lane["name"]: lane["share"] for lane in recipe["lanes"]}
    total = sum(shares.values())
    for turn in range(1, count + 1):
        def wait(name):
            interval = periods[name]
            return (turn - last.get(name, 0 if name in ("other", "narrow") else -interval)) / interval
        due = [name for name in periods if name not in ("other", "narrow") or wait(name) >= 1]
        pick = max(due, key=wait)
        last[pick] = turn
        old[pick] += 1
        for name in credit:
            credit[name] = min(1, credit[name] + shares[name] / total)
        pick = max(credit, key=credit.get)
        credit[pick] -= 1
        new[pick] += 1
    return old, new


if __name__ == "__main__":
    recipe, periods = example()
    expected = Path(__file__).with_name("high-quality.feedmine")
    assert json.loads(expected.read_text()) == recipe, "Update the example after catalogue changes"
    old, new = compare(recipe, periods)
    assert sum(old.values()) == sum(new.values()) == 300
    for name in periods:
        print(name, old[name], new[name], round((new[name] - old[name]) / 3, 2))
