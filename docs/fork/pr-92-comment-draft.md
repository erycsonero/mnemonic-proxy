# Draft comment for PR #92

Data, not assertion. Method: `docs/fork/measure-note-ids.py` reads `archive.sqlite`, takes every id of
the form `<r|t>` + 12 hex from `segments.notes_msg`, and checks it against `archive.rid`. An id absent
from that table cannot be recalled; "near-miss" = edit distance <= 2 to a valid id.

The client conversations of the last day were split first: only one has handoffs (the oh-my-pi one, tools
`read`/`bash`/`edit`/`ask`/`eval`/`glob`/`grep`); the others, including the Cline one, have 0-6 requests
and **zero** `notes`/`switch`, so they cannot contribute ids.

**oh-my-pi, conversation `c-cff1f5409af81dfd`, 2026-12-08 19:26 -> 09/12** (the patches in place):

| seg | created | ids | absent | notes tokens | finish | handoff | attempts | ms |
|---|---|---|---|---|---|---|---|---|
| 1 | 12-08 21:31 | 54 | 0 | 4,061 | stop | clean | 1 | 165,544 |
| 2 | 12-08 22:17 | 112 | 0 | 4,822 | stop | clean | 1 | 110,964 |
| 3 | 12-08 22:56 | 115 | 0 | 4,721 | stop | clean | 1 | 199,243 |
| 4 | 12-08 23:28 | 113 | 0 | 3,267 | stop | clean | 1 | 104,161 |
| 5 | 12-09 15:33 | 121 | 0 | 2,709 | stop | clean | 1 | 97,923 |

**5 handoffs, 515 ids cited, 0 absent**; every note ended with `finish=stop`, all `clean`, no retry.

The only absent ids in the whole data folder (**31 handoffs, 3,114 ids, 8 absent = 0.26%**) are three
notes of 20-21/11:

| conv | seg | created | ids | absent | notes tokens | finish | handoff_status |
|---|---|---|---|---|---|---|---|
| `ca20f51e9d4a5` | 1 | 11-20 14:47 | 98 | 3 | 2,939 | `stop` | clean |
| `ca20f51e9d4a5` | 2 | 11-20 15:24 | 102 | 3 | 3,996 | `stop` | clean |
| `cb0a7a7db9d2f` | 1 | 11-21 23:42 | 131 | 2 | 1,456 | `stop` | clean |

The other 28 handoffs have 0. The **only** handoff whose notes were cut (`finish=length`, 96 ids) had **0**
absent. No absent id is a near-miss (no edit distance <= 2): they are invented, not mistyped. Journal of
the whole folder: **0 `notes_skipped`, 0 `engine_truncated`**.

Baseline, another data folder without the patches (0.3.28): 54 handoffs, 5,539 ids, 3 absent (0.05%),
2 notes.

None of the measured sessions was at the window edge (the notes request had room to spare every time), so
this measures the normal case; the 23 ids in your comparison came from a tight fixture, which is why a
controlled A/B would settle it.

What this supports: invented ids are rare (0.05-0.26%), appear in notes that were **not** cut, are not
concentrated in short or `recovered` notes, and the rate with the patches is the same order as without
them (8 events vs 3). What it does not support: a controlled attribution - the sessions differ. If useful,
I can run a controlled A/B on the same fixture (the notes request with the patch split vs the old one, N
runs, same model, counting invented ids).
