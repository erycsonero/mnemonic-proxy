# Local fork — changes kept outside the upstream

This checkout is a **local fork**. It starts from `8ad41ff` (`feat/switch-latch`) and carries a small set of
changes that `lastreload/mnemonic-proxy` did not take. They are kept here, with the evidence and the tests that
justify each one, so the fork can move on its own.

- remote for this fork: `fork` → `github.com/erycsonero/mnemonic-proxy`
- upstream: `origin` → `github.com/lastreload/mnemonic-proxy`
- branch: `feat/switch-latch`
- base commit: `8ad41ff`

Summary and update procedure: [`FORK.md`](../../FORK.md). Dated history: [`CHANGELOG-local.md`](../../CHANGELOG-local.md).

Nothing below changes the on-disk contract (journal, archive, receipts): a session started with the upstream
build keeps working, and a session started here keeps working after a rebase onto it.

## 1. `recall` with an **output** id answers with the text, not only a pointer

`ctxproxy/recall2.py` (`around`) + `recall_pointer_over_tokens` in `ctxproxy/core.py` (default **3000**).

Before: `{"id": "r…", "mode": "output"}` — an id of an **output** — answered with
`[recall: output id=r… comes from call id=a…] -> recall id=a…`: one line, no text. The model had to ask again
with the call id. Live 09/12/2026: one extra round, **35.8 s** of generation, 50 % of the calls empty.

Now: an output id whose output is inside the budget answers with **the output itself**, exactly like a call id
does; above the budget the pointer stays (spending the window costs more than a round). The test
`test_output_id_with_mode_output_returns_the_text_not_only_a_pointer` fails on the old behaviour.

## 2. A single output is returned **whole**

`ctxproxy/recall2.py` (`around`) — the 700-character cut (`_short(…, 700)`) is for **lists** of outputs. With one
output the `fit()` budget (3500 tokens) is the cap, as it already was for every other path.

Live 09/12/2026: `docker-compose.yml` (2.626 tokens) came back cut at 700 characters; the model paged with
`offset=1/640/1300` across four extra rounds (6 recalls, 12.125 tokens returned, prompt at 85 % of the window).
The test `test_single_output_id_returns_the_whole_text` fails on the old behaviour.

## 3. `edit` with the path in the input header reaches `fileops`

`ctxproxy/core.py` (`call_info`). The oh-my-pi client sends the path in the header of the edit input, not in a
`path` field:

```json
{"input": "[scripts/init-host.sh#4895]\nPUT 14-18:\n+..."}
```

Without the fallback, `path` was empty, `_scan_fileops` skipped the call, and the file history showed «one write,
one read, nothing else». Live 09/12/2026: `scripts/init-host.sh` was edited twice after the read (`PUT 14-18`,
`CUT 20`) and the model, reading that history, concluded the archived read was the current file and transcribed a
two-edits-old snapshot. The test `test_edit_with_path_in_the_input_header_is_a_fileop` fails on the old behaviour.

## 4. The launcher warns loudly when the tokenizer is missing

`run-strata-proxy.sh` — `REQUIRE_TOKENIZER` (variable at the top, default **0**).

Without a tokenizer the proxy counts `chars/3.5`: the estimate drifts ~20 % either way, masking too early (losing
window) or too late (risking `window_guard`). The journal records it as `tool_heads.counting=estimated`. Live
06/12/2026: four hours of a session estimated, worst error **34.8 %**, because a Strata update moved the engine
config to `terminal/`.

- `REQUIRE_TOKENIZER=0` (default, the project contract): a loud block on stderr and the proxy starts estimating.
- `REQUIRE_TOKENIZER=1`: exit 3, the proxy does not start in the dark. The project test suite pins the default to
  0 (`test_without_tokenizer_the_proxy_starts_without_the_flag`), so the flag is meant for the service environment
  (`REQUIRE_TOKENIZER=1 ./run-strata-proxy.sh`), not for the committed default.

## 5. `round-report.sh` — a full round report

The script now reads the journal (and, with `--live`, `data/live/last_request.json`) and prints seven sections:
premissa (virtual window, cache, explicit recall with hit rate/overlap, `auto_recall` with the question target),
compaction and segments, turns/window/limits (clamps with the requested→granted ratio), tool calls and failures,
per conversation, and a traffic-light verdict. `--all` lists every round with `cnt` (the counting mode) and the
`ex→est`/`est→ex` transitions; `--live` adds the actual prompt: cache hit, `est vs engine`, `journal vs dump`, the
number of proxy injections/receipts and whether the question target was in the prompt.

It is read-only: it opens the journal and, when present, `archive.sqlite` with `mode=ro`. It never writes.

## 6. `run-ollama-proxy.sh` — the launcher for Ollama

`run-ollama-proxy.sh`. The same shape as `run-strata-proxy.sh`, for an Ollama server that is already running
(`/api/version`). Five deliberate differences:

* **Probe.** Ollama has no `/v1/status`; `ctxproxy/enginectx.py:detect_flavor` recognises it by `/api/version`
  plus a coherent `/api/ps`. The script probes exactly that, so a plain `/v1` forwarder is rejected.
* **No config by default.** Ollama reports the context it really runs with (`models[].context_length` in
  `/api/ps`) and the proxy reads it before every request; a config `window` is only an upper bound and a bigger
  one refuses the start (`engines.window_mismatch`). The Strata `config.json` (`slot_dir`, `kv_archive`) does not
  apply to Ollama's base mode.
* **Context diagnosis.** Ollama cuts an over-long prompt in silence and its default is 4096, below the proxy
  minimum of 16384: the script reads the loaded context and stops with the fix (`OLLAMA_CONTEXT_LENGTH=32768` on
  the service); `ALLOW_SMALL_WINDOW=1` gets through for testing.
* **Port 8096, the same as `run-strata-proxy.sh`, and one proxy at a time (10/12/2026).** The two launchers listen
  on the same port on purpose: the agent keeps a single base URL and nothing changes when the engine changes. They
  run one after the other — this station's RAM/VRAM does not hold a Strata model and an Ollama model together — so
  the launcher probes the port before starting and stops with one line ("is already in use: another proxy is
  probably running … ONE AT A TIME") instead of the socket traceback the proxy would print; `PORT=8098` is there
  for the exception. `RECOMMENDED_WINDOW` is 65536 here (upstream: 32768) and the comment says why: 16 GB of VRAM,
  dense models up to ~10 GB and MoE up to ~23 GB with some RAM offload. It is only the number suggested when Ollama
  runs below the minimum; the window itself always comes from the engine.
* **The tokenizer is found and verified (10/12/2026).** Ollama publishes no tokenizer — there is no `/tokenize`
  and `/api/show` carries none — but the GGUF it is running is on the host: the blob of the loaded model (the
  `application/vnd.ollama.image.model` layer of the manifest, under both the old `manifests/` layout and the 0.4x
  `manifests-v2/`). Its header holds the whole vocabulary, the merges, the token types and the pre-tokenizer name,
  so it is the reference, not a guess: a pack tokenizer (`$PACKS/*/tokenizer`) is passed to `--tokenizer` only
  when **every one of those lists is equal** — same family or same size proves nothing. No match (or a remote
  engine, or a pruned blob) and nothing is passed: the count stays estimated and the reason is printed, because an
  approximate tokenizer of another family under-counts in silence — exactly what the exact count exists to stop.
  `TOKENIZER=…` given by the caller still wins (used as given, no verification). Cost: ~1.5 s at start (only the
  metadata section of the blob is read: 11 MB of a 5.6 GB file). Tests:
  `test_tokenizer_is_verified_against_the_model_own_gguf`, `test_a_pack_of_another_vocabulary_is_not_used`,
  `test_a_store_without_the_model_falls_back_to_the_estimate`, `test_a_given_tokenizer_is_used_without_discovery`
  (the tests write a GGUF header and a pack themselves, so they do not depend on the host).

Live 09/12/2026, `ornith-clean:9b` (qwen35, Q4_K_M, 100 % GPU): the service had no `OLLAMA_CONTEXT_LENGTH`, the
model ran at **4096** and the script refused to start with the `systemctl` fix; a second `ollama serve` with
`OLLAMA_CONTEXT_LENGTH=32768` made it start with `window=32768 (read from ollama before each request)` and a real
`/v1/chat/completions` returned 200 (`prompt_tokens` 466, `window_guard window=32768`). Token counting: without
`--tokenizer` chars/3.5 estimated **290** tokens for a 466-token prompt (38 % short — the engine would cut); the
qwen35 pack tokenizer (`Strata-data/packs/iq3_xxs/tokenizer`, same family) loaded as `exact:tokenizer` and
estimated **495** (6 % over, safe). Since 10/12/2026 that path is not typed by hand: the launcher reads the
model's GGUF and picks the pack only when the lists are identical (same model, `ornith-clean:9b`, at a 65536
context), printing `tokenizer: …/packs/iq3_xxs/tokenizer` and the evidence.

The data folder is `./data-ollama` on purpose: two engines in one `./data` would mix in the round report
(`J=./data-ollama/journal.jsonl ./round-report.sh`).

## 7. `toolfix` — a tool call written as text is put back where the client can run it

`ctxproxy/toolfix.py` + `ctxproxy/server.py` (`_toolfix`, `_toolfix_emit/apply/give_back/ask`).

A turn closed with `stop` and no call, whose text **is** a call (some models print the call instead of emitting
it), is not a final answer: the client would read it as "task completed" and run nothing. `toolfix` recognises the
block (`looks_like_call_start`, `find_call(s)`, declared names), puts it back in the tool-call channel and lets
the client run it. The hold is bounded by `tool_call_hold_max_chars` (default 4096, so a long prose answer is
never held), and a block the engine refused is surfaced as `strata_rejected_tool_calls` (journal, not log).
Live 19/11/2026: one turn closed with `stop` and no call, the call written as text — **one round of 2 h 26 lost**.
Tests: `tests/test_tool_call_recovery.py` (16).

## 8. `notes_retry` — ask for the handoff notes again when the reply is not clean

`ctxproxy/core.py`: `notes_retry` (0 = off), `notes_retry_tool_choice` (default `none`), `notes_retry_min_tokens`
(default 1024).

The model sometimes answers the notes request with something that is not the notes. `notes_retry` asks again, up
to 5 attempts; `notes_retry_tool_choice` forbids a call on the retry only when an earlier attempt answered with
one, and `notes_retry_min_tokens` keeps the retry for the **degenerate** note (a small-but-valid note is not
retried). Live: in one session a `recovered(35)` became a **4,444-token `clean`** — 58 tokens in ~2 s on the first
retry, the full note on the second. Tests: `tests/test_notes_retry.py` (11).

## 9. Handoff notes near the window, segments and the `tools` array

- the notes budget is preserved at the context limits (and the configured reasoning allowance is kept when the
  notes fit — 0.3.31 review);
- the handoff source is found by **binary search** instead of one count per group;
- a segment is **never sealed over the window**, and a slot is never saved that the seal did not leave on A;
- **one handoff at a time** per conversation, and the cut is sized so A and B both fit the window;
- **Cline tool names** are recognised in the receipt guard;
- a change of the **`tools` array** keeps the conversation and its segments (no new conversation).

**Live evidence (PR #92, five runs of the same 4-hour OpenLDAP task):** 13 handoffs — **3 clamped** by the window
guard (2,263 / 1,164 / 1,318 `max_tokens`), **2 cut** (`finish=length`, 976 and 493 tokens), **1 empty**; after the
fix, nine handoffs with **22,494–24,083 tokens of room**, and a **2,521-token note** at a 3,199-token edge where
the old arithmetic would have left ~500. The whole dossier (body and the author's comments of the open PR):
[`pr-92-handoff-notes-budget.md`](pr-92-handoff-notes-budget.md).

Tests: the relevant cases live in the suite (`tests/`), run in CI on every push.

## Tests

```sh
.venv/bin/python -m unittest discover -s tests -t .
```

Last full run: **green in CI** (1303 tests, Ubuntu and Windows, Python 3.10 and 3.14) at `949b0a8`. Locally the
known timing test `test_forget.TestForgetHTTP.test_sigint_exits_promptly_with_idle_keepalive_connection` can fail
under the load of the whole suite and passes 3/3 alone (pre-existing, unrelated to these changes).

## What is deliberately **not** here

- **Shell writes** (`sed -i`, `cat > file`, `tee`) still do not enter `fileops`: only file tools do. There is no
  live case yet where that hid an edit, so nothing was added speculatively.
- **The exact current state of a file** stays a `read` away: the proxy keeps snapshots, not a mirror. The receipt
  already says «For the CURRENT state re-read the file». The edits are now visible (change 3); the byte count of
  the current file is not.

## Working with both remotes

```sh
git fetch upstream main:main       # main = upstream tip (fast-forward only)
git rebase main                    # on `local`
git push --force-with-lease origin local
```

See [`FORK.md`](../../FORK.md) for the branch model (`main` mirror, `local` patch set) and
[`sync-upstream.sh`](../../sync-upstream.sh) for the one-command version.
