#!/usr/bin/env python3
"""Count the recall ids cited in the handoff notes that do not exist in the archive.

    ./measure-note-ids.py DATA_DIR [...] [--conv ID] [--since YYYY-MM-DD[THH:MM]]

DATA_DIR is a proxy --data folder (archive.sqlite + journal.jsonl). An id is <r|t>
+ 12 hex characters (rid_for/tid_for). `--conv` and `--since` restrict the notes to
one conversation / a moment in time, which matters: one data folder can hold many
sessions.
"""
import argparse
import collections
import datetime
import os
import re
import sqlite3

ID = re.compile(r"\b([rt][0-9a-f]{12})\b")


def measure(data_dir, conv=None, since=None):
    db = sqlite3.connect(os.path.join(data_dir, "archive.sqlite"))
    known = {r for (r,) in db.execute("select rid from archive")}
    rows = list(db.execute("select conv, seg, created, notes_msg from segments "
                           "where notes_msg is not null and notes_msg <> '' order by created"))
    cut = datetime.datetime.fromisoformat(since).timestamp() if since else None
    cited = absent = notes = notes_with = 0
    uniq = collections.Counter()
    for c, seg, created, text in rows:
        if (conv and c != conv) or (cut and created < cut):
            continue
        notes += 1
        ids = ID.findall(text or "")
        cited += len(ids)
        bad = [i for i in ids if i not in known]
        if bad:
            notes_with += 1
            uniq.update(bad)
            print("  %s %s seg %s: %d ids, absent %s"
                  % (datetime.datetime.fromtimestamp(created).strftime("%Y-%m-%d %H:%M"), c, seg, len(ids), bad))
        absent += len(bad)
    print("%s: %d notes, %d ids cited, %d absent (%.3f%%), %d notes with an absent id, %d unique"
          % (data_dir, notes, cited, absent, 100.0 * absent / max(1, cited), notes_with, len(uniq)))


if __name__ == "__main__":
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("data_dir", nargs="+")
    ap.add_argument("--conv", default=None, help="only this conversation id")
    ap.add_argument("--since", default=None, help="only notes created at/after this local time")
    a = ap.parse_args()
    for d in a.data_dir:
        measure(d, a.conv, a.since)
