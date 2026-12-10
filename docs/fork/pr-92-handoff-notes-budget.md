# PR #92 — handoff notes at the window edge, and the Cline receipt guard

Offered upstream as [lastreload/mnemonic-proxy#92](https://github.com/lastreload/mnemonic-proxy/pull/92)
(**still open, not merged**; head `bcd1188`, based on `v0.3.28`; +356/-13 in six files: `ctxproxy/core.py`,
`ctxproxy/paging.py`, `docs/agents.md`, `docs/configuration.md`, `tests/test_args_copy.py`,
`tests/test_notes_budget.py`).

In this fork the patch is commit `bcd1188` ("fix: keep the configured reasoning allowance when the notes fit
(0.3.31 review)"), which includes the follow-ups discussed in the comments below. `notes_retry` was out of scope
there and lives in its own commits (`docs/fork/fork-local.md` §8).

The body and the author's comments are ported here as offered, so the reasoning and the measurements are not
lost with the open PR.

## Body (as offered upstream)

Hi Maurizio,

another one from me. Neither defect is Cline-specific, but Cline 4.1.25 is the only client I run, so that is where
I found them: **Cline 4.1.25 → mnemonic-proxy 0.3.26 → Strata 0.1.45** on one RTX 5060 Ti, over five complete
runs of the same 4-hour task (an OpenLDAP service in Docker built from an empty folder, 11 acceptance tests, TLS
with chain validation, idempotent LDIF import). Both live in code every client reaches: the first is the notes
request at the window edge, the second is the name list the receipt guard checks against. Your journal had the lines
that made them visible, so the same hunt does not have to happen twice. The patch is based on **v0.3.28**; the notes arithmetic is
unchanged since 0.3.3, so the numbers below describe this base too.

## 1. The handoff notes were cut when the segment ended near the window

**Symptom, from a real session** (journal, 11/11 01:56):

```
window_guard  notes_source  kept 324 of 420
window_guard  clamp   where=notes  prompt=129690  max_tokens=1318  was=16384
window_guard  budget_cap where=notes max_tokens=1318  budget=806
notes  tokens=493  finish="length"  usage={prompt_tokens:129690, completion_tokens:1318}
```

Before the fix, 13 handoffs went through that installation: the window guard clamped **three** of them (to 2263, 1164
and 1318 tokens of `max_tokens`), **two** came out cut (`finish=length`, 976 and 493 tokens) and one came back empty;
the other ten produced 957-4739 tokens. The one above produced **493**, and the next segment started from it.

**Cause**: `_switch` asked `notes_source` for `min(notes_max_tokens, 1024)` tokens of room and then sent
`max_tokens = notes_max_tokens` (`core.py:2311` in v0.3.28). The two numbers were unrelated: at the edge the window guard
clamped the request to what was left (1318), and the reasoning budget (`notes_max_tokens // 2`, computed before the
clamp) was re-capped to 806 — 61% of the little there was.

**Fix**: `NOTES_ROOM = 3072` (the instruction asks for "at most ~2500 tokens" of notes) is the room a notes request
must leave free, and `notes_budgets(want, room, thinking_budget)` derives `max_tokens` and
`reasoning_budget_tokens` from the room that actually exists: `0 < max_tokens <= room` (so the guard never has to
lower it), the notes keep `min(NOTES_ROOM, max_tokens)`, and below `NOTES_MIN` (256) not even a readable note fits,
so **the request is not sent at all** (`notes_skipped`, `reason: no_room`) instead of asking for a token the guard
would refuse. With room to spare the values are **identical to the current code**, so nobody's current behaviour changes:

| `notes_max_tokens` | room | before | this PR |
|---|---|---|---|
| 12288 | 13782 | 12288 / ~6144 | 12288 / ~6144 (identical) |
| 12288 | 4096 | 4096 / ~512 | 4096 / ~3072 |
| 12288 | 1318 | 1318 / **493**, `finish=length` | 1318 / **~1317**, `finish=stop` |
| 12288 | 200 | 200 / ~100 (a note of 100 tokens) | **no request** (`notes_skipped`) |

**Why 256 and not 1**: `NOTES_MIN` is a project choice, not a mathematical bound. The instruction asks for six
fixed sections with facts not to lose; at ~30-40 tokens per section a note needs ~200 tokens to say anything,
so below 256 it would be a list of empty headings - worse than the recall fallback that replaces it
(`(notes not available: use recall ...)`). It is deliberately much smaller than `NOTES_ROOM` too: a window with
only 1/12 of that left still gets a real note instead of nothing.

Where the `before` column comes from - the two lines this patch replaces and the guard they talk to:

```python
# _switch, v0.3.28 (the same since 0.3.3)
nbody = {**params, "tools": tools, "max_tokens": cfg.notes_max_tokens, ...}       # 12288 asked
nbody["reasoning_budget_tokens"] = max(1, int(cfg.notes_max_tokens) // 2)          # 6144 of thinking
# WindowGuard.enforce:    max_tokens = min(requested, room)
# WindowGuard.cap_budget: cap = max_tokens - answer_min_tokens if max_tokens - answer_min_tokens >= 32
#                                       else max(1, max_tokens // 2)                # answer_min_tokens = 512
#                        budget = min(budget, cap)
```

So with room to spare the notes had at least `max_tokens - 6144` available (6144 at 12288); at the edge the guard cut
`max_tokens` to the room and the thinking budget to `max_tokens - 512`, which leaves the notes **512 tokens when
the reasoning uses its cap**. The model does not always use it, so the three clamps in the journal gave
`2263 / 1751 / 957`, `1164 / 652 / 976` and `1318 / 806 / 493` (`max_tokens` / budget / notes): the `~512` in the
table is that floor, not a measurement - the measured case is 493, with `finish=length`. In this PR the split is
computed from that same room, so the two numbers can no longer disagree.

**Test**: `tests/test_notes_budget.py`, seven cases - including `test_nothing_is_asked_when_a_useful_note_does_not_fit`
(`room` in `-1000, -1, 0, 1, 2, 33, NOTES_MIN-1` -> `(0, 0)`) and `test_max_tokens_never_exceeds_the_room`
(`0 < max_tokens <= room` for `room` from `NOTES_MIN` to `10**6`). It cannot even import on v0.3.28
(`ImportError: cannot import name 'NOTES_MIN' from 'ctxproxy.core'`), and `test_the_old_arithmetic_is_gone` keeps the previous formula next to the new
one and asserts the exact numbers measured in the journal (`(1318, 806)` → notes ≥ 1024 instead of 512), so a
regression fails there. `TestNotesSkipped` exercises the new branch end to end: no notes request reaches the
engine, `notes_skipped` is logged with `reason: no_room`, the segment is saved with the fallback note, and
`_segment_for` returns that note for the next segment's prompt.


**How this composes with your 0.3.27.** Your recovery of an empty handoff (the reasoning and the call the
model attempted become the notes, `handoff_status: clean/recovered/fallback`) and this patch are
complementary: yours rescues a notes request that produced no text, this one stops the request from being cut
at the window edge in the first place. On this base I kept `handoff_status` intact: a request skipped for lack
of room is logged as `fallback`, and `notes_skipped` says why. Your measurement of `tool_choice: "none"` also
matches mine: dropping the tools costs the cached prefix (13.2 s against 1.5 s in your test), so I did not use
it.

## 2. The receipt guard never ran with Cline

**Symptom, from a Cline session** (one turn, 12/11 01:22): the model answered with **no tool call**, and its
*thinking* carried a fake `editor` call whose argument was the `…` placeholder:

```
<invoke name="editor"><parameter name="new_text">…</parameter> …</invoke>   finish=stop, completion=79
```

Cline stopped there and needed a manual "continue" — with 16K tokens free in the window, so not a context problem.

**Cause**: the `…` is what the proxy itself writes into shortened old arguments (`core.masked_calls`), and `core.py`
already documents that the model imitates it ("i segnaposti negli argomenti venivano imitati dal modello nei suoi
comandi nuovi"). The guard that blocks those copies listed pi, Claude Code and Codex only:

```python
GUARD_NAMES = ("write", "edit", "bash", "multiedit", "notebookedit", "apply_patch", "exec_command", "shell")
```

Cline's tools are called `editor`, `run_commands`, …, so `is_guarded()` answered **False** for every call
(`server.py: "held": cfg.receipt_guard and is_guarded(name)`) and the guard never ran: a call copying the `…` line
would have been written to the file. The list is a **whitelist**, so a client whose names are missing gets no
guard at all - Cline is simply the one I run.

**Fix**: add `editor, write_to_file, replace_in_file, insert_content, apply_diff, search_and_replace, run_commands,
execute_command, terminal` (Roo and Kilo use the same names).

Trade-off I want to name explicitly: that list includes the **shell** tools, so a legitimate command that writes a
line containing only `…` (a heredoc producing documentation, say) would now be blocked for Cline too - exactly as
`bash` / `exec_command` / `shell` already are for the other clients. If you would rather keep the patch to the
writing tools, drop those three names: the call I saw in the field was an `editor` one.

**Test**: the existing loop in `tests/test_args_copy.py` now includes those names. On a clean `v0.3.28` it fails
before the fix, exactly as one wants:

```
FAIL: test_masked_value_is_recognised
tests/test_args_copy.py:46: AssertionError: False is not true : editor
```

And a **proxy-level** test, `TestCopiedArgsProxyCline`, reproduces the call from the field: the fake engine copies
the shortened `new_text` of an old `editor` call into a new one, and the test asserts that the client receives only
the follow-up call and that the model gets the guard message with the `recall` hint. On `v0.3.28` it fails with
`AssertionError: ['editor'] != ['run_commands']` - the malformed call used to reach the client, `…` and all.

**A limit I want to state up front**: a guard can only act on a tool call. The leak I saw was in the *thinking*
channel, with no tool call at all, and no proxy-side guard can intercept that — for that half the mitigation is
configuration (`"mask_tool_args": false`, which is what I run now, and which is why the five runs below show zero
`argomenti` pieces). This PR closes the other half: the call that copies the placeholder *as* an argument.

## Evidence: the same task, five runs after the fix

Before the fixes the task stalled twice in three attempts, both times early, both with plenty of room left:

| prompt / room left | the turn | journal |
|---|---|---|
| 85201 / 29K | "I have all the facts, I'll write the files", no tool call | `finish=stop`, completion 3212 |
| 98193 / 16K | thinking only, the fake `editor` call above | `finish=stop`, completion 79 |

After the fixes, five complete runs, **no intervention in any of them**:

| | run 1 | run 2 | run 3 | run 4 | run 5 |
|---|---|---|---|---|---|
| client window | 131072 | 1310720 | 262144 | 131072 | 262144 |
| wall clock | 4 h 17 | 4 h 54 | 2 h 21 | 3 h 51 | 3 h 39 |
| requests | 404 (note 1) | 483 | 215 | 381 | 361 |
| handoffs (`notes`) | 4/4 `finish=stop` | 6/6 `finish=stop` | 2/2 `finish=stop` | 3/3 `finish=stop` | 3/3 `finish=stop` |
| masked `argomenti` pieces | **0** in 22 rounds | **0** in 21 | **0** in 9 | **0** in 16 | **0** in 16 |
| `finish=length` | 0 | 0 | 1 (client budget, see below) | 0 | 0 |
| turns with no tool call | 1 (final report) | 1 (final report) | 1 (final report) | 1 (final report) | 1 (final report) |
| segment switches | 4 | 6 | 2 | 3 | 3 |
| `window_guard` | 437 checked, 0 refused | 512 checked, **2 refused** (internal, see below) | 226 checked, 0 refused | 401 checked, 0 refused | 380 checked, 0 refused |

*Note 1*: the task's own conversation; the startup window counts 414 requests, the other 10 coming from a second
client (Hermes) probing the proxy during that run, with 4-token answers.

*Note 2*: runs 1-3 predate the final `NOTES_MIN` branch. At every room they saw (3.4K-24K) the arithmetic is
unchanged - the branch only fires below 256 - and runs 4-5, with the final code, logged `notes_skipped` zero times.

The nicest single data point: in run 2 one handoff happened with `prompt 127592` — **3416 tokens of room**. The new
`notes_budgets` gave `max_tokens=3416` (the guard logged no clamp) with 344 left for the reasoning, and the notes
came out with **3209 tokens, `finish=stop`**. The previous
arithmetic would have produced ~500 tokens there.

## 3. docs/agents.md: Cline, and the client's own output budget (a client-side limit I hit)

Not a bug in the proxy, but it made both symptoms look worse and it cost me a run to understand, so I put it in the
agents page (and in the client table): Cline sizes each request's output as
`estimate(history) + max_tokens <= contextWindow - ~15K`, and it holds the conversation **unmasked**, so masking does
not relieve that budget. With its Context value equal to the engine's window the output fell from 32000 to **1272**
tokens in 4 hours, and a tool call needing more is cut mid-arguments. With 10x the engine's window, all 483 requests
of run 2 asked for 32000 (the proxy lowered only what did not fit: 16548-31783). Run 3 (2x) is why the text says **10x, not 2x**: its unmasked history reached 246K in two
hours and the budget fell to **909**, cutting one tool call (the single `finish=length` in the table above — the model
recovered, the run still finished).

## One more thing I saw, and left alone

One of the runs (the second) ended with the guard refusing two *internal* requests, and it is not something this patch introduces:

```
13/11 02:20:50  window_guard  refused  where=anchor  prompt=239701  max_tokens=1
13/11 02:25:28  window_guard  refused  where=seal    prompt=256206  max_tokens=1
13/11 02:25:28  seal_error    upstream HTTP 400 ... the request was not sent
```

Those are the requests that carry the segment's own prompt (`_switch` -> anchor / seal), and at that moment the
requests actually in use counted 108K: they asked for 239K and 256K against a 131072 window, so the guard refused
them. The proxy logged `anchor_error` / `seal_error` / `segment_miss` and carried on - that run finished without
intervention - but the state saved for that segment comes from the notes request instead of the seal.

I did not chase why they count twice as much: that is your ground, not mine, and whatever the cause is it touches the
KV-state mapping and needs its own test. It is not caused by this patch, so I left it out on purpose; tell me if you
want the journal extracts.

## Tests

```
python3 -m unittest -v tests.test_notes_budget tests.test_args_copy        # 14 tests, all pass
python3 -m unittest tests.test_window_guard tests.test_paging tests.test_proxy tests.test_response_limit \
                    tests.test_router tests.test_autosave tests.test_clients tests.test_tool_heads \
                    tests.test_lang tests.test_explicit_window_scaling tests.test_empty_session_runtime
python3 -m unittest tests.test_readme_static                              # docs links, 28 tests
```

"Fails before" on a clean `v0.3.28` worktree:

```
tests.test_args_copy.TestGuardUnit              -> AssertionError: False is not true : editor
tests.test_args_copy.TestCopiedArgsProxyCline   -> AssertionError: ['editor'] != ['run_commands']
tests.test_notes_budget                         -> ImportError: cannot import name 'NOTES_MIN' from 'ctxproxy.core'
```

The patch applies cleanly on `v0.3.28` (`git apply --check`), and the five files are `ctxproxy/core.py`,
`ctxproxy/paging.py`, `tests/test_notes_budget.py` (new), `tests/test_args_copy.py`, `docs/agents.md`.

## A suggested CHANGELOG entry

```markdown
## 0.3.29 — <date>

- **The handoff notes are no longer cut when the segment ends near the window.** `_switch` asked `notes_source` for
  `min(notes_max_tokens, 1024)` tokens of room and then sent `max_tokens = notes_max_tokens`: with the segment's
  frozen prompt (A) at the edge, the window guard clamped the request to what was left (1318 tokens, measured), the
  reasoning budget (`notes_max_tokens // 2`, computed before the clamp) took 61% of it, and the notes came out with
  493 tokens and `finish=length` - so the next segment inherited a poor handoff. `notes_budgets()` now derives
  `max_tokens` and
  `reasoning_budget_tokens` from the room that actually exists, keeping `NOTES_ROOM` (3072, what the instruction asks
  for) for the notes; with room to spare the values are identical to before. Across the five runs: 18 handoffs,
  2479-4392 tokens, `finish=stop`, one of them with only 3416 tokens of room (`prompt 127592`, 3209 tokens of
  notes). Test:
  `tests/test_notes_budget.py` (the previous arithmetic is kept next to the new one and the journal numbers asserted).
- **The receipt guard knows Cline's tool names.** `GUARD_NAMES` listed pi, Claude Code and Codex only, so with Cline
  (`editor`, `write_to_file`, `replace_in_file`, `insert_content`, `apply_diff`, `search_and_replace`, `run_commands`,
  `execute_command`, `terminal`) `is_guarded()` answered False and the guard never ran: a call that copied the `…` of
  a shortened old call would have been written to the file (the list is a whitelist: any client whose names are
  missing is in the same position). Test: `tests/test_args_copy.py` (fails before the fix:
  `AssertionError: False is not true : editor`).
- **docs/agents.md: Cline, and the client's own output budget.** Cline sizes the output so that
  `estimate(history) + max_tokens` stays under the window it knows, and holds the conversation unmasked: with its
  Context value equal to the engine's window the output budget fell from 32000 to 1272 tokens in 4 hours, and a tool
  call needing more is cut mid-arguments. The section says to raise that value (10x the engine, not 2x: measured), and
  warns that a client sending a *window-sized* `max_tokens` would stop the segment switches.
```

## Closing

If you prefer a different shape, I am happy to change it: the constant name, the 3072 value, or moving the Cline
section to another page. And if you have a client of your own you want this measured on,
tell me which and I will run the same task against it — I have the four-hour script ready and it costs me nothing
but a night.

And thanks again for keeping the journal and the CHANGELOG as good as they are: this PR exists because those records
were good enough to reconstruct what happened, six weeks after the fact.


## Comments by the author (erycsonero)

=== 2026-11-17T02:38:31Z ===
## Confirmation on v0.3.28 + this patch

Three sessions on the rebased patch (all with `tools_paging: true`, `mask_tool_args: false`, `notes_max_tokens: 12288`),
one per client window; the two that ended early are left out. The patched path (`notes_budgets`) never had to cut
anything: in all **nine** handoffs the notes request received `min(notes_max_tokens, room)` = **12,288**, with the room
between **22,494 and 24,083** tokens (window − prompt − the guard's 64-token margin) at prompts of 106,925–108,514.

| run | client window | engine | requests | segments | handoffs | answer budget min / median | client-side cuts |
|---|---|---|---|---|---|---|---|
| A | 131,072 | 0.1.45 | 255 | 3 | **2/2 `clean`** | 342 / 16,384 | 3 |
| B | 262,144 | 0.1.60 | 472 | 5 | 3 `clean` + 1 `recovered` | 26 / 16,384 | 2 |
| C | 1,310,720 | 0.1.60 | 267 | 4 | 1 `clean` + 2 `recovered` | 16,445 / **32,000** | **0** |

The squeeze is the client's, and the table shows it: at 1× its budget collapsed to 342 tokens and three `editor` calls
were cut mid-JSON; at 2× it went as low as **26**; at 10× the median stayed 32,000 and nothing was cut. The 10×
recommendation in the docs is right.

The three `recovered` handoffs are your 0.3.27 path doing its work, and they are not the budget: in each one the notes
request had the full 12,288 and the **model** answered with 5 to 93 tokens (`completion` 5, then 9, then 93 — the last
one a tool call instead of the notes). It is the shape of the original report, and it predates 0.1.60: in my older logs
the same events show `completion` 10 / 25 / 2114 / 2230 with empty content on 0.1.45, where they left the segment with
nothing at all.

One switch in the last session was harder than the rest and the patch held it, **on the first attempt with no retry
involved**: the client rewrote fourteen old tool results to `[outdated - see the latest file content]`, the proxy
branched and re-segmented, and the handoff still came out `clean` with a prompt of 127,809 of 131,072 — **3,199 tokens
of room** after the margin, a reasoning budget of 127 (`thinking budget reached (127 tokens)`, as Strata reports it) and
2,521 tokens of notes. With the pre-patch arithmetic the reasoning would have taken 2,687 of those 3,199 and the notes
would have had about 500.

---

**Out of scope for this branch, and nothing of it is in the diff you are reviewing:** on a local branch of mine I have a
`notes_retry` implemented and tested — a config key (default 0, which is today's behaviour) plus eight unit and
integration tests on the fake engine — that asks the notes request again when the reply is not clean. In one session
(1,310,720 window, 6 handoffs, all `clean`) it converted a `recovered(35)` into a 4,444-token `clean`: the first retry
returned 58 tokens in ~2 s, and the second produced the full note. If it holds on more sessions it will come as its own
PR, on its own branch.

=== 2026-11-17T15:50:33Z ===
Thanks — all four, and the branch is rebased onto `main` (4b8bed6, 0.3.31; it was on 0.3.28, and the 0.3.29 / 0.3.30 / 0.3.31 changes merged with the patch without a conflict).

**The small-budget case.** You are right, and it was one line: `keep = min(NOTES_ROOM, mt)` ate the whole request whenever `notes_max_tokens` was below 3,072. The reserve now depends on what shrank the request:

- the **window** (`room < want`): the notes keep `NOTES_ROOM` and the reasoning takes what is left — the 1,318 edge still gives the notes ~1,300 and the reasoning 1 token;
- **nothing** (`room >= want`, so `mt == want`): the notes already have the size they were asked for, so only `NOTES_MIN` is reserved and the reasoning keeps its allowance.

```
notes_budgets(1536, 50000, 768)   -> (1536, 768)      (was (1536, 1))
notes_budgets(3072, 50000, 1536)  -> (3072, 1536)     (was (3072, 1))
notes_budgets(12288, 13000, 6144) -> (12288, 6144)    unchanged
notes_budgets(12288, 1318, 6144)  -> (1318, 1)        unchanged, ~1,300 left for the notes
```

**The boundary.** `notes_budgets(1, 50000, 1)` now returns `(0, 0)`: a handful of tokens is exactly the list of empty headings `NOTES_MIN` exists to prevent, so nothing is asked and the caller's existing skip path (the fallback note) handles the segment. The boundary itself, `(256, 50000, 0)`, is still sent.

**Tests.** Five in `tests/test_notes_budget.py`: your two cases, the two references above, the new boundary, and a sweep over `want` × `room` × `thinking_budget` that pins the invariants (`max_tokens <= room`, `budget >= 1`, at least one token left for the notes). `python3 -m unittest -v tests.test_notes_budget` → 13 tests, all green on 0.3.31.

**The `notes_source` trade-off** is documented where the reserve is decided, and in `docs/configuration.md`: the 1024 → 3,072 reserve does drop a few more of the newest messages from the source the note is written from (your fixture: 246 of 253 messages with 1024, 242 with 3,072). They stay in the tail of the new segment, but as you say, whether that hurts the notes is something to see with the real model rather than assume — the page now says so next to the notes keys, so an installation knows what it is paying.

Force-pushed, so the diff is two commits on top of 4b8bed6. The full suite is running here and CI will run it on the new head. Thanks for catching the small-budget case: it only shows up with a configured `notes_max_tokens` below the reserve, and none of my own runs ever set it below 12,288.

=== 2026-11-19T17:45:43Z ===
Rebased onto `main` = `3ac2d91` (0.3.32) — thanks for catching both the small-budget case and the `notes_source` trade-off; the candidate was still pointing at 0.3.31 and the base has moved since.

The patch applied without a conflict: `git diff main..head` is still the same six files (`core.py`, `paging.py`, `docs/agents.md`, `docs/configuration.md`, `tests/test_args_copy.py`, `tests/test_notes_budget.py`), and nothing of the 0.3.32 stream work had to be touched. `tests.test_notes_budget` + `tests.test_args_copy` are 19 green on 0.3.32 here, and the rest of the suite is green on this box apart from two modules that depend on the environment rather than on the code (a shutdown-timing test that is sensitive to a loaded machine, and the Strata-in-process mock that imports the engine's own venv). CI is running on the new head now.

**The `notes_source` trade-off, with the numbers.** You were right that documenting it is not the same as seeing it. From my journals, patch in place and the real model: `notes_max_tokens` is 12,288 and the six handoffs of the last two runs came at prompts of 107,314–110,183 tokens — room 21k–24k — so `min(want, room)` was 12,288 every single time and `window_guard notes_source` logged no truncation at all. The six such events my archive does hold are older rounds with short histories: kept 134 of 285, 268 of 691, 307 of 693, 324 of 420, 378 of 578, 878 of 891 messages. The notes in those six handoffs came out at 3,426 / 3,818 / 3,500 / 3,502 / 3,901 / 3,572 tokens, five `clean` and one `recovered` — and that one is the model answering with the 5–93 token shape you already know, not the budget. So on this installation 3,072 has not cost a message; 242-vs-246 remains the tighter, measured case, and I would keep your number in the page rather than mine.

The small-budget and boundary cases are covered where you asked: `(1536, 50000, 768) -> (1536, 768)`, `(3072, 50000, 1536) -> (3072, 1536)`, `(1, 50000, 1) -> (0, 0)` (nothing is asked, the fallback note handles the segment), `(256, 50000, 0)` still sent, plus the sweep over `want × room × thinking_budget` that pins `max_tokens <= room`, `budget >= 1` and at least one token left for the notes.

The retry work stays on its own branch, as you suggested — it will come as its own PR once it has more sessions behind it.


## Maintainer's review (maverde73, 2026-11-24)

[Comment on the PR](https://github.com/lastreload/mnemonic-proxy/pull/92#issuecomment-7130879096) — summary:

- re-checked the arithmetic and the tool-name guard independently after the rebase;
- six-pair real-model comparison (PC4070TI, Qwen3.8 Flash Next GSQ-RCO IQ3_XXS, Strata, 131072): with a tight
  handoff all six notes kept the same **23/23** reference facts, final answers gained and lost decisions, and
  **all six continuations hit the 1318-token output limit** (completeness inconclusive);
- five facts available only in the archive: the candidate delivered **5/5 in 3/3 runs** vs 2/3 for the baseline;
- **candidate notes contained 23 unique recall IDs absent from their archive**, across two runs (baseline none),
  and one nonexistent ID was called and returned no result;
- baseline `3ac2d91`, candidate `1bee92d` (this PR's head `bcd1188` + their local `notes_max_tokens: 0` support);
  the maintainer notes that these are not a conclusive attribution of the hallucinations to the patch.

Conclusion of the review: *"The accounting fixes are technically verified, but this does not establish a quality
improvement. I'm leaving the PR open and unmerged rather than presenting larger notes as a demonstrated win."*
The open question is the invented recall IDs; the PR stays open, upstream's call.

## Measurement on a real session (this fork, 2026-12-09)

Only one conversation in the last day has handoffs: the oh-my-pi one (`c-cff1f5409af81dfd`, tools
read/bash/edit/ask/eval/glob/grep). The other conversations of the period (including the Cline one,
`cc905806f8ee0`) have 0-6 requests and zero `notes`/`switch`.

| seg | created | ids | absent | notes tokens | finish | handoff | attempts | ms |
|---|---|---|---|---|---|---|---|---|
| 1 | 12-08 21:31 | 54 | 0 | 4,061 | stop | clean | 1 | 165,544 |
| 2 | 12-08 22:17 | 112 | 0 | 4,822 | stop | clean | 1 | 110,964 |
| 3 | 12-08 22:56 | 115 | 0 | 4,721 | stop | clean | 1 | 199,243 |
| 4 | 12-08 23:28 | 113 | 0 | 3,267 | stop | clean | 1 | 104,161 |
| 5 | 12-09 15:33 | 121 | 0 | 2,709 | stop | clean | 1 | 97,923 |

**5 handoffs, 515 ids, 0 absent**, all `finish=stop`, all `clean`, no retry. The only absent ids in the
whole data folder are the three November notes (8 of 3,114 = 0.26%), all `finish=stop` too; the only cut
note (`finish=length`) had 0. Baseline 0.3.28: 3 of 5,539 (0.05%). No session was at the window edge, so
this measures the normal case; a controlled A/B on a tight fixture is the next step.

```sh
docs/fork/measure-note-ids.py ~/mp-0.3.32-retry/data --conv c-cff1f5409af81dfd
```

## Decision (2026-12-09)

No further comments on the PR. The maintainer's review of 2026-11-24 is the last word: the accounting is
verified, the quality improvement is not demonstrated, and the PR stays **open and unmerged by his choice**.
The draft above is kept for the day it is asked for, or for the day a controlled A/B exists (a tight fixture,
the patch split vs the old one, N runs, counting invented ids) — observational data alone does not settle
that question. The patch lives on in this fork (`local`), rebased on 0.3.38, with the schema/twin adaptations.

## The client matters (Cline vs oh-my-pi)

The evidence above is **Cline-shaped**, and the upstream's own `docs/agents.md` says why: Cline holds its
conversation unmasked and sizes each request's output budget so that `estimate(history) + max_tokens` stays under
the window it knows (about 15K of headroom). With its "Context" equal to the engine's window, the budget collapsed
over a 4-hour task from 32,000 to **1,272** once Cline's estimate passed ~84K (the proxy's physical prompt was
38-66K: masking is invisible to the client). The 1,318-token output limit of the six continuations above is that
budget, not the model. With the value at 10x the same task asked 32,000 at every one of its 483 requests.

oh-my-pi behaves differently: in the end-to-end run of 2026-12-09/10 (this fork, the same task) it asked 32,000
per answer, made 4 handoffs with room to spare and produced no cut notes (0 `notes_skipped`, 0
`engine_truncated`). So the edge this patch fixes is reached by Cline's client-side budget, not by every client:
the omp arm measures the fork's value on the client the upstream author uses, while the Cline arm is the one that
reproduces this PR.

Which patch belongs to which client:

- **Cline**: the receipt-guard tool names (`editor`, `write_to_file`, `replace_in_file`, `insert_content`,
  `apply_diff`, `search_and_replace`, `run_commands`, `execute_command`, `terminal`; Roo/Kilo share them) and the
  text-written call named `edit_file` (toolfix).
- **oh-my-pi**: the `edit` path in the input header reaching `fileops`.
- **client-agnostic**: the notes budget, `notes_retry`, recall output ids, segments/lineage.

## Two ceilings: the proxy's window guard and the client's budget

The output allowance shrinks as the prompt approaches the window, and there are **two layers**:

- **the proxy** (`window_guard`): `max_tokens = window - prompt - reserve - margin - 8`, with a floor of 16,384;
  when even the floor does not fit the answer, `prepare` switches the segment (upstream `docs/agents.md`: from
  `prompt > 106,488`). In the 2026-12-09 omp run: **61 `response_clamped`**, e.g. prompt 99,627 -> 23,245
  (asked 31,370), prompt 100,444 -> 22,428 (30,535), prompt 106,271 -> 16,601. The Strata log lines `max 17232` /
  `max 12288` are this effective value; the reasoning budget is a fraction of it (12,924 of 17,232 = 75%, 6,144
  of 12,288 = 50% in the two turns).
- **the client**: Cline sizes its own output budget on the **unmasked** history and collapses to 1,272 at ~84K
  (`docs/agents.md`); it prunes before the proxy does, which is why its "Context" must be 10x the engine window
  (2x -> 246K unmasked in two hours, budget 909). oh-my-pi asks 32,000 and lets the proxy clamp.

So the omp arm's shrinking ceiling is the proxy's guard (symmetric in both arms); Cline's is client + proxy. The
notes-budget patch fixes the **notes request** at the edge; it does not replace Cline's Context setting.
