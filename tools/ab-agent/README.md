# A/B: upstream vs this fork, end to end

Two arms, one Strata engine, one model (`qwen3.8-flash-next-iq3_xxs`, 131072, kv int8), one task.

| arm | code | port | data |
|---|---|---|---|
| `old` | upstream `main` (`3d34ec6`), worktree `/home/dredd/ab-old` | 8095 | `data-ab-old` |
| `new` | this fork, `local` (the repository root) | 8096 | `data-ab-new` |

## Protocol

1. Strata is up with the `iq3_xxs` pack (131072, kv int8). One arm at a time: the 125B MoE takes the
   GPU and most of the RAM.
2. `./run-proxy.sh old` (or `new`), point oh-my-pi at `http://127.0.0.1:8095/v1` (or `:8096/v1`), start a
   fresh conversation in an empty folder, run the task.
3. After the run: `./measure.py --data <repo>/data-ab-old` and keep the task result (acceptance tests,
   time, rework seen in the transcript).
4. Alternate the order between pairs (new-first, then old-first) so warm-up and cache stay out of the
   comparison.

## Phases

- **pilot**: one pair, to see a gross difference and validate the harness;
- **if there is a difference**: three pairs, alternating the order;
- **for PR #92 alone**: a focused arm (`main` + the notes-budget commit, adapted to 0.3.34) on a tight
  fixture, so the comparison isolates the budget and not the whole patch set.

`docs/fork/measure-note-ids.py` answers the id question per conversation; `measure.py` adds the journal
counters for one arm.
