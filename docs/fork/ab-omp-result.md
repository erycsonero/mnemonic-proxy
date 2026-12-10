# omp A/B result: upstream vs this fork (2026-12-09/10)

Same task (the OpenLDAP delivery), same engine (Strata 0.2.28 + the local parser patches,
`qwen3.8-flash-next-iq3_xxs`, 131072), same client (oh-my-pi), one run per arm. The only difference is the proxy
code: `old` = upstream `3d34ec6` (0.3.38), `new` = this fork (`local`, 0.3.38 + the patch set).

| | old (upstream) | new (this fork) |
|---|---|---|
| duration | **3h11** (21:09 → 00:20) | **2h55** (07:32 → 10:27) |
| proxy requests (journal) | 326 | **202** |
| handoffs | 4 | 4 |
| notes tokens | 3,319–3,624 | 2,500–4,350 |
| `finish` | 4 × `stop` | 3 × `stop`, 1 × `tool_calls` (`handoff_status=recovered`) |
| ids cited / absent | **213 / 0** | **213 / 0** |
| `response_clamped` | 61 | 42 |
| `notes_skipped` / `engine_truncated` | 0 / 0 | 0 / 0 |
| switches | 4 | 4 |
| acceptance | 11/11 (the run's own suite) | 43 PASS, 0 FAIL (10 groups covering the 11 checks) |
| outcome | container healthy | container healthy |

Evidence: `data-ab-old/` and `data-ab-new/` (`journal.jsonl`, `archive.sqlite`, `task-result.log`,
`task-meta.txt`); `measure.py` and `docs/fork/measure-note-ids.py` reproduce the numbers.

## What it says, and what it does not

- **No regression**: both arms completed the task and passed the acceptance checks; the notes were not cut in
  either (`notes_skipped`/`engine_truncated` 0), and the invented ids are 0 in both (213 cited each — a
  coincidence of this task; the same model produced similar notes).
- **Suggestive, not conclusive**: the fork's run used 202 requests and 2h55 against 326 and 3h11, but the two
  agents built the project with different layouts and test harnesses (11 groups vs 10 groups/43 checks) and the
  task is stochastic. One pair cannot attribute the difference to the patches.
- **The one difference in the notes**: the fork's third handoff came back as a tool call and was recovered
  (`handoff_status=recovered`); the upstream arm had four `stop`s. That is the model's variation, handled by the
  0.3.27 recovery path in both; `notes_retry` is off (default 0) in both.
