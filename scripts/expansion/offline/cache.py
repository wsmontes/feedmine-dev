"""Verify cached feed decisions against local evidence."""

import hashlib
import json
import re
import sqlite3
import zlib

import pyarrow.parquet as pq

from scripts.curate_opml_catalog import TOPIC_RULES
from scripts.expansion.checks import language as cld_language
from scripts.expansion.deep import pending
from scripts.expansion.review import csvrows

VERSION = "v3"

TOPICS = {r.subcategory: r.label for r in TOPIC_RULES}


def clean(s, n):
    return " ".join(str(s or "").split())[:n]


def evidence(a):
    seen = set()
    items = []
    for x in a["items"]:
        title = clean(x[0], 120)
        snippet = clean(x[3], 160)
        key = (title or snippet).lower()
        if not key or key in seen:
            continue
        seen.add(key)
        items.append({"title": title, "snippet": snippet})
        if len(items) == 8:
            break
    return {
        "t": clean(a["title"], 120),
        "d": clean(a.get("description"), 200),
        "items": items,
    }


def extended(folder):
    db = sqlite3.connect(f"file:{folder / 'more.sqlite'}?mode=ro", uri=True)
    rows = {
        i: json.loads(zlib.decompress(body))
        for i, body in db.execute("select id, body from more where error is null")
    }
    db.close()
    return rows


def screened(root):
    out = {}
    for p in sorted((root / "screened").glob("*.parquet")):
        for r in pq.read_table(
            p,
            columns=["input_id", "state", "media", "items", "language", "subcategory"],
        ).to_pylist():
            out[r["input_id"]] = r
    return out


def prepared(root, report):
    """Yield (input_id, evidence|None, screen row, local hold reason|None)."""
    rows = pending(report)
    acc = {r["input_id"] for r in csvrows(root / "deepreview/decisions.csv")}
    scr = screened(root)
    more = extended(root / "deep")
    db = sqlite3.connect(f"file:{root / 'queue.sqlite'}?mode=ro", uri=True)
    out = []
    for i in rows:
        if i in acc:
            continue
        s = scr[i]
        if s["media"] != "text":
            out.append((i, None, s, "non-text media"))
            continue
        if int(s["items"]) < 3 or "thin" in s["state"].split("+"):
            out.append((i, None, s, "insufficient content"))
            continue
        if i in more:
            a = more[i]
        else:
            raw = db.execute(
                "select result from attempts where id=? order by rowid limit 1", (i,)
            ).fetchone()
            if not raw:
                out.append((i, None, s, "missing attempt"))
                continue
            a = json.loads(raw[0])
        ev = evidence(a)
        if len(ev["items"]) < 3:
            out.append((i, None, s, "insufficient content"))
            continue
        out.append((i, ev, s, None))
    db.close()
    return out


def grounded(tag, text, english=True):
    if not tag.isascii():
        return False
    words = re.findall(r"[a-z0-9]+", tag.lower())
    if not words:
        return False
    return all(w in text for w in words) if english else True


def validate(ev, res, cld):
    """Return (signal|None, hold reason|None)."""
    if not isinstance(res, dict):
        return None, "malformed"
    if res.get("v") != "include":
        reason = str(res.get("r") or "").strip().lower()
        return None, reason if reason in {
            "mixed",
            "insufficient",
            "promotional",
            "adult",
            "spam",
            "off-topic",
        } else "hold"
    sub = str(res.get("s") or "").strip()
    if sub not in TOPICS:
        return None, "subcategory"
    declared = str(res.get("l") or "").strip().lower()
    if cld not in ("und", "", None) and declared != cld:
        return None, "language mismatch"
    tags = res.get("t")
    if not isinstance(tags, list):
        return None, "tags"
    tags = [clean(x, 40).lower() for x in tags if isinstance(x, str)]
    text = " ".join(
        [ev["t"], ev["d"]] + [x["title"] + " " + x["snippet"] for x in ev["items"]]
    ).lower()
    english = (cld or declared) in ("en", "", None)
    tags = list(dict.fromkeys(t for t in tags if grounded(t, text, english)))
    if len({t.removesuffix("s") for t in tags}) < 3:
        return None, "tags"
    tags = tags[:5]
    desc = clean(res.get("d"), 400)
    if len(desc) < 25 or len(desc) > 280 or desc.startswith(("Title:", "This feed")):
        return None, "description"
    hits = sum(
        any(
            grounded(t, (x["title"] + " " + x["snippet"]).lower(), english)
            for t in tags
        )
        for x in ev["items"]
    )
    lang = cld if cld not in ("und", "", None) else declared
    if not re.fullmatch(r"[a-z]{2}", lang or ""):
        return None, "language"
    return {
        "subcategory": sub,
        "tags": ", ".join(tags),
        "hits": hits,
        "language": lang,
        "description": desc,
    }, None


def verify_cache(root, report, out):
    items = prepared(root, report)
    db = sqlite3.connect((root / "llm/replies.sqlite").as_uri() + "?mode=ro", uri=True)
    cache = {
        i: (h, json.loads(r) if r else None)
        for i, h, r in db.execute(
            "select id,evidence,response from replies where version=?", (VERSION,)
        )
    }
    with out.open("x") as f:
        for i, e, s, w in items:
            sig = None
            if not w:
                h, a = cache.get(i, (None, None))
                if not a:
                    w = "no-response"
                elif (
                    h
                    != hashlib.sha256(
                        json.dumps(e, sort_keys=True, ensure_ascii=False).encode()
                    ).hexdigest()
                ):
                    w = "changed"
                else:
                    lang = cld_language(
                        " ".join(x["title"] + " " + x["snippet"] for x in e["items"])[
                            :3000
                        ]
                    )
                    sig, w = validate(e, a, lang)
            f.write(json.dumps([i, w, sig, s], ensure_ascii=False) + "\n")
    db.close()
