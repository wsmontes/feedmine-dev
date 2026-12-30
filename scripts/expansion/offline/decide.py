"""Offline decisions over the first survey snapshot and saved classifications."""

import argparse
import json
import re
import sqlite3
import zlib
from collections import Counter, defaultdict
from datetime import datetime, timezone
from pathlib import Path

from scripts.curate_opml_catalog import quality_score, write_opml
from scripts.expansion.collect import sid
from scripts.expansion.combine import merged
from scripts.expansion.deep import distinct, pending
from scripts.expansion.evidence import VOCAB
from scripts.expansion.offline.cache import verify_cache
from scripts.expansion.propose import MANUAL_HOLDS, existing, propose
from scripts.expansion.review import csvrows, date, history, save


def local_signal(texts, vote, screen):
    topic = vote["topic"]
    if (
        not topic
        or screen["subcategory"] != topic
        or screen["language"] != "en"
        or int(vote["votes"]) < 5
    ):
        return None
    tags = Counter()
    hits = 0
    docs = set(texts)
    for doc in sorted(docs):
        terms = {
            VOCAB[w][1].lower()
            for w in re.findall(r"[a-z0-9]+", doc.lower())
            if w in VOCAB and VOCAB[w][0] == topic
        }
        tags.update(sorted(terms))
        hits += bool(terms)
    tags = [k for k, n in tags.most_common(6) if n >= 2][:5]
    if len(tags) < 3 or hits < max(5, 0.5 * len(docs)):
        return None
    return dict(
        language="en",
        subcategory=topic,
        hits=hits,
        tags=", ".join(tags),
        description="Articles on "
        + topic.lower()
        + " covering "
        + ", ".join(tags[:-1])
        + " and "
        + tags[-1]
        + ".",
    )


def corroborate(signal, vote, check, row):
    topic = signal["subcategory"]
    if topic != row["subcategory"]:
        return "topic-conflict"
    if signal["language"] != row["language"] or check["language"] != row["language"]:
        return "language-review"
    stems = [
        tag.strip().casefold().removesuffix("s") for tag in signal["tags"].split(", ")
    ]
    if len(set(stems)) != len(stems):
        return "tags-review"
    if signal["hits"] < 4 or int(check["articles"]) < 5:
        return "thin-evidence"
    if check["term_topic"] and check["term_topic"] != topic:
        return "term-conflict"
    if vote["topic"] and vote["topic"] != topic:
        return "article-conflict"
    if topic not in (vote["topic"], check["term_topic"]):
        return "single-model"
    if signal["language"] != "en":
        return "translation-review"
    if re.search(
        r"https?://|www\.|@|[<>]|ignore previous|system prompt|\b(?:best|premier|leading|award-winning)\b",
        signal["description"],
        re.I,
    ):
        return "description-review"
    return ""


def route(reason):
    if reason in ("deep-preview", "supported"):
        return "editorial-preview"
    if reason in (
        "policy",
        "access-review",
        "access",
        "promotion",
        "promotional",
        "adult",
        "spam",
    ):
        return "content-and-access"
    if reason in (
        "known",
        "metadata",
        "possible-alias",
        "identity",
        "history",
        "redirect",
    ) or any(x in reason for x in ("duplicate", "redirect", "history")):
        return "identity-and-metadata"
    if (
        reason in ("language mismatch", "language-review", "translation-review")
        or "translation" in reason
        or "language" in reason
    ):
        return "language"
    if "media" in reason:
        return "format"
    if any(
        x in reason
        for x in (
            "thin",
            "insufficient",
            "excerpt",
            "links",
            "date",
            "missing",
            "changed",
        )
    ):
        return "more-articles"
    if reason in ("tags", "description", "description-review", "tags-review"):
        return "metadata"
    return "topic"


def read_all(root, report, catalog, out):
    folder = root / "deep"
    inputs = pending(report)
    previous = {r["input_id"]: r for r in csvrows(root / "deepreview/decisions.csv")}
    editorial = {
        x["input_id"]: x["reason"]
        for x in csvrows(Path(__file__).with_name("editorial.csv"))
    }
    extra = sqlite3.connect((folder / "more.sqlite").as_uri() + "?mode=ro", uri=True)
    frozen = folder / (out.name + "-evidence.jsonl")
    verify_cache(root, report, frozen)
    votes = merged(folder, "votes.csv", "extended-votes.csv")
    checks = merged(folder, "checks.csv", "extended-checks.csv")
    hosts, names = existing(
        [
            catalog / "Feeds",
            root / "corrected/Feeds",
            root / "proposal/preview",
            root / "manual/preview",
            root / "deepreview/preview",
        ]
    )
    known = history(catalog) | MANUAL_HOLDS
    db = sqlite3.connect((root / "queue.sqlite").as_uri() + "?mode=ro", uri=True)
    records = {}
    groups = defaultdict(list)
    decisions = []
    audit = []
    for i, x in previous.items():
        records[i] = dict(
            input_id=i,
            outcome="previous",
            reason="deep-preview",
            method="previous",
            articles=checks[i]["articles"],
        )
    for line in frozen.open():
        i, reason, signal, s = json.loads(line)
        if i in records or i not in inputs:
            raise ValueError(i)
        vote, check = votes[i], checks[i]
        row = inputs[i]
        method = (
            "local"
            if reason
            in (
                "no-response",
                "non-text media",
                "insufficient content",
                "missing attempt",
                "changed",
            )
            else "cached"
        )
        if i in editorial:
            reason = editorial[i]
        elif i in known or row["final_id"] in known:
            reason = "history"
        elif check["risk"]:
            reason = check["risk"]
        elif s["state"] not in ("topic", "candidate"):
            reason = "screen-" + s["state"].replace(" ", "")
        elif reason == "no-response":
            reason = "local-no-consensus"
            if vote["topic"] and vote["topic"] == s["subcategory"]:
                raw = db.execute(
                    "select result from attempts where id=? order by rowid limit 1",
                    (i,),
                ).fetchone()[0]
                signal = local_signal(
                    [x[0] + " " + x[3] for x in distinct(json.loads(raw)["items"])],
                    vote,
                    s,
                )
                if signal:
                    reason = None
        if not reason:
            reason = corroborate(signal, vote, check, s)
        if not reason:
            raw, started = db.execute(
                "select result,started from attempts where id=? order by rowid limit 1",
                (i,),
            ).fetchone()
            a = json.loads(raw)
            entries = distinct(a["items"])
            more = extra.execute(
                "select body from more where id=? and error is null", (i,)
            ).fetchone()
            latest = json.loads(zlib.decompress(more[0])) if more else a
            now = datetime.fromtimestamp(started, timezone.utc)
            if (
                any(
                    sid(x) != row["final_id"]
                    for x in latest["chain"]
                    if x != a["chain"][0]
                )
                or sid(latest["chain"][-1]) != row["final_id"]
            ):
                reason = "identity"
            elif len({x[2] for x in entries if (t := date(x[2])) and t <= now}) < 3:
                reason = "date"
            elif any(
                len(tag) < 2 or len(tag) > 36 for tag in signal["tags"].split(", ")
            ):
                reason = "tags-review"
            elif len({x[1] for x in entries if len(x[3].strip()) >= 80}) < 4:
                reason = "excerpt-review"
            elif re.search(
                r"(?i)\b(?:link roundup|linkdump|weekly links|linkblog|read the rest|paid post|casino|paywall|cracked|warez|hentai|gambling|betting|pornography|pornographic|slot gacor|free pdf|free ebooks|apk download|torrent|pirated|free streaming|sponsored|affiliate links|exclusive content)\b",
                " ".join(
                    [a["title"], a["description"], signal["description"]]
                    + [x[0] + " " + x[3] for x in a["items"]]
                ),
            ):
                reason = "access-review"
            elif (
                len(entries) < 5 or len({x[0].casefold() for x in entries if x[0]}) < 5
            ):
                reason = "thin-evidence"
            elif sid(a["chain"][-1]) != row["final_id"]:
                reason = "identity"
            else:
                result, src = propose(
                    dict(row, subcategory=signal["subcategory"]),
                    signal,
                    a,
                    started,
                    hosts,
                    names,
                )
                if not src:
                    reason = result
                else:
                    src.description = signal["description"]
                    src.quality_score = quality_score(
                        src.description, src.tags, len(a["items"]), src.activity
                    )
                    groups[src.primary_relative_path].append(src)
                    decisions.append(
                        dict(
                            input_id=i,
                            final_id=row["final_id"],
                            language=src.language,
                            subcategory=src.subcategory,
                            tags=", ".join(src.tags),
                            description=src.description,
                        )
                    )
                    audit.append(
                        [
                            i,
                            src.subcategory,
                            src.title,
                            src.description,
                            [x[0] for x in entries[:4]],
                        ]
                    )
        records[i] = dict(
            input_id=i,
            outcome="hold" if reason else "preview",
            reason=reason or "supported",
            method=method,
            articles=check["articles"],
        )
    for i, r in records.items():
        r["route"] = route(r["reason"])
        r["batch"] = inputs[i]["batch"]
    if records.keys() != inputs.keys():
        raise ValueError("incomplete")
    out.mkdir(parents=True, exist_ok=False)
    for name, group in groups.items():
        write_opml(out / "preview" / name, group[0].topic_label, group)
    save(out / "ledger.csv", [records[i] for i in sorted(records)])
    if decisions:
        save(out / "decisions.csv", decisions)
    (folder / (out.name + "-sample.json")).write_text(
        json.dumps(audit, ensure_ascii=False)
    )
    print(
        len(records),
        len(decisions),
        Counter(x["reason"] for x in records.values()).most_common(8),
    )


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    for name in ("root", "report", "catalog", "out"):
        parser.add_argument(name, type=Path)
    args = parser.parse_args()
    read_all(args.root.resolve(), args.report, args.catalog, args.out)
