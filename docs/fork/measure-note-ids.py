#!/usr/bin/env python3
"""Count the recall ids cited in the handoff notes that do not exist in the archive.

    ./measure-note-ids.py ~/mp-0.3.32-retry/data [...]   # a proxy --data folder

Reads archive.sqlite (archive.rid and segments.notes_msg). An id is <r|t> + 12 hex
characters, the format of rid_for/tid_for. For each folder it prints the totals and
the absent ids (with the conversation and segment they came from).
"""
import collections
import os
import re
import sqlite3
import sys

ID = re.compile(r"\b([rt][0-9a-f]{12})\b")


def measure(data_dir):
    db = sqlite3.connect(os.path.join(data_dir, "archive.sqlite"))
    known = {r for (r,) in db.execute("select rid from archive")}
    rows = list(db.execute("select conv, seg, notes_msg from segments "
                           "where notes_msg is not null and notes_msg <> ''"))
    cited = absent = notes_with = 0
    uniq = collections.Counter()
    for conv, seg, text in rows:
        ids = ID.findall(text or "")
        cited += len(ids)
        bad = [i for i in ids if i not in known]
        if bad:
            notes_with += 1
            uniq.update(bad)
            print("  %s seg %s: %d ids, absent %s" % (conv, seg, len(ids), bad))
        absent += len(bad)
    print("%s: %d notes, %d ids cited, %d absent (%.3f%%), %d notes with an absent id, %d unique"
          % (data_dir, len(rows), cited, absent, 100.0 * absent / max(1, cited), notes_with, len(uniq)))
    return cited, absent


if __name__ == "__main__":
    if len(sys.argv) < 2:
        sys.exit("usage: measure-note-ids.py DATA_DIR [DATA_DIR...]")
    for d in sys.argv[1:]:
        measure(d)
