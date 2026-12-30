# Offline editorial decisions

From the expansion worktree run the following against a fresh destination.

    .venv/bin/python -m scripts.expansion.offline.decide build/expansion/run1 ../feed-expansion-waves/reviews/2026-12-29-expansion ../feed-repository-review build/expansion/run1/deep/final4

The private inputs are the original run1 queue, screening Parquets, pilot
and expansion previews, deep checks and article votes, more.sqlite, the
deepreview decisions and a saved version 3 replies table. For the latter,
the local reader uses id, version, evidence and response. A missing reply
goes to the local rules. A different evidence digest always blocks reuse.
No network client or API key is needed. The frozen evidence file may
contain descriptions and stays inside the ignored run directory.

The CSV ledger assigns one decision per original pending ID. Previous
decisions are carried by reference. Held IDs get a primary reason and
a route for any future evidence. A hold applies to this snapshot only.
Preview files belong in reviews/ and must pass the catalog compiler.
The sample JSON in the local deep directory includes raw headlines.
Only IDs and editorial dispositions belong in the public audit sample.
