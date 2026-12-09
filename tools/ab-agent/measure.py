#!/usr/bin/env python3
"""Summarise one A/B arm from its proxy data folder (journal.jsonl + archive.sqlite).

    ./measure.py --data /home/dredd/mnemonic-proxy/data-ab-old

Prints the handoff count and note sizes, the finish/handoff_status distribution, the recall ids cited
in the notes against the archive (the PR #92 question) and the journal counters that tell whether the
notes were cut or skipped.
"""
import argparse
import collections
import json
import os
import re
import sqlite3

ID = re.compile(r"\b([rt][0-9a-f]{12})\b")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--data", required=True, help="proxy --data folder")
    a = ap.parse_args()

    ev = collections.Counter()
    notes, wg_notes = [], 0
    with open(os.path.join(a.data, "journal.jsonl"), encoding="utf-8") as fh:
        for line in fh:
            try:
                e = json.loads(line)
            except Exception:
                continue
            ev[e.get("event")] += 1
            if e.get("event") == "notes":
                notes.append(e)
            if e.get("event") == "window_guard" and e.get("where") == "notes":
                wg_notes += 1

    db = sqlite3.connect(os.path.join(a.data, "archive.sqlite"))
    known = {r for (r,) in db.execute("select rid from archive")}
    segs = list(db.execute("select conv, seg, notes_msg from segments "
                           "where notes_msg is not null and notes_msg <> '' order by created"))
    cited = absent = notes_with_bad = 0
    for _conv, _seg, txt in segs:
        ids = ID.findall(txt or "")
        bad = [i for i in ids if i not in known]
        cited += len(ids)
        absent += len(bad)
        notes_with_bad += 1 if bad else 0

    toks = sorted(n.get("tokens") or 0 for n in notes)
    print("data:", a.data)
    print("handoffs with notes: %d | notes events: %d" % (len(segs), len(notes)))
    print("notes tokens min/med/max: %s" % ((toks[0], toks[len(toks) // 2], toks[-1]) if toks else (0, 0, 0)))
    print("finish:", dict(collections.Counter(n.get("finish") for n in notes)))
    print("handoff_status:", dict(collections.Counter(n.get("handoff_status") for n in notes)))
    print("ids cited: %d | absent: %d | notes with an absent id: %d" % (cited, absent, notes_with_bad))
    print("journal: notes_skipped=%d engine_truncated=%d response_clamped=%d switch=%d window_guard(where=notes)=%d"
          % (ev.get("notes_skipped", 0), ev.get("engine_truncated", 0), ev.get("response_clamped", 0),
             ev.get("switch", 0), wg_notes))


if __name__ == "__main__":
    main()
