# Showcase

Sources chosen by hand, per language, for what a reader sees before saying anything about themselves.
Each was picked for original work, care, general interest and trust, not for its technical grade.

- `theme`: used to keep neighbouring cards on different subjects.
- `kind`: `gem` marks a little-known source worth discovering; about one card in six comes from these.

After an edit: `python3 scripts/apply_showcase.py` writes the picks into the lists of feeds as a tag, and
`python3 scripts/build_catalog.py --manifest-output feedmine/Resources/FeedEngine/catalog-manifest.json` rebuilds the
catalogue. Then sign and publish it as usual. How often each theme comes is in `Showcase` (`PresetScorer.swift`).

A feed that refuses the app, or answers with nothing, is not picked, however good it is. A source outside these
lists stays in the catalogue and in search.
