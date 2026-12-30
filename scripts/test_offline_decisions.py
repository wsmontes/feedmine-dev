from scripts.expansion.offline.decide import corroborate, local_signal


def test_topic_gate():
    signal = {
        "subcategory": "Music",
        "language": "en",
        "hits": 5,
        "tags": "concerts, albums, artists",
        "description": "Albums and tours.",
    }
    row = {"subcategory": "Music", "language": "en"}
    check = {"language": "en", "articles": 8, "term_topic": ""}
    assert corroborate(signal, {"topic": ""}, check, row) == "single-model"
    assert corroborate(signal, {"topic": "Music"}, check, row) == ""
    assert (
        corroborate(
            signal, {"topic": "Music"}, dict(check, term_topic="Education"), row
        )
        == "term-conflict"
    )


def test_local():
    texts = ["Music jazz albums piano " + str(i) for i in range(8)]
    screen = {"subcategory": "Music", "language": "en"}
    v = {"topic": "Music", "votes": "6"}
    assert local_signal(texts, v, screen)["hits"] == 8
    assert not local_signal(texts[:1] * 8, v, screen)
    assert not local_signal(texts, dict(v, topic="Education"), screen)


def test_plural_tags_and_routing():
    from scripts.expansion.offline.decide import route

    s = dict(subcategory="Music", language="en", tags="album, albums, jazz, recordings")
    assert corroborate(s, {}, dict(language="en"), s) == "tags-review"
    assert route("screen-translation+topic") == "language"
    assert route("access-review") == "content-and-access"
    assert route("screen-redirect+topic") == "identity-and-metadata"
