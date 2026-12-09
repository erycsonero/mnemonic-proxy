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
(`/api/version`). Three deliberate differences:

* **Probe.** Ollama has no `/v1/status`; `ctxproxy/enginectx.py:detect_flavor` recognises it by `/api/version`
  plus a coherent `/api/ps`. The script probes exactly that, so a plain `/v1` forwarder is rejected.
* **No config by default.** Ollama reports the context it really runs with (`models[].context_length` in
  `/api/ps`) and the proxy reads it before every request; a config `window` is only an upper bound and a bigger
  one refuses the start (`engines.window_mismatch`). The Strata `config.json` (`slot_dir`, `kv_archive`) does not
  apply to Ollama's base mode.
* **Context diagnosis.** Ollama cuts an over-long prompt in silence and its default is 4096, below the proxy
  minimum of 16384: the script reads the loaded context and stops with the fix (`OLLAMA_CONTEXT_LENGTH=32768` on
  the service); `ALLOW_SMALL_WINDOW=1` gets through for testing.

Live 09/12/2026, `ornith-clean:9b` (qwen35, Q4_K_M, 100 % GPU): the service had no `OLLAMA_CONTEXT_LENGTH`, the
model ran at **4096** and the script refused to start with the `systemctl` fix; a second `ollama serve` with
`OLLAMA_CONTEXT_LENGTH=32768` made it start with `window=32768 (read from ollama before each request)` and a real
`/v1/chat/completions` returned 200 (`prompt_tokens` 466, `window_guard window=32768`). Token counting: without
`--tokenizer` chars/3.5 estimated **290** tokens for a 466-token prompt (38 % short — the engine would cut); the
qwen35 pack tokenizer (`Strata-data/packs/iq3_xxs/tokenizer`, same family) loaded as `exact:tokenizer` and
estimated **495** (6 % over, safe).

The data folder is `./data-ollama` on purpose: two engines in one `./data` would mix in the round report
(`J=./data-ollama/journal.jsonl ./round-report.sh`).

## Tests

```sh
.venv/bin/python -m unittest discover -s tests -t .
```

Last run: **1294 tests, 1 failure, 25 skipped**. The failure is `test_forget.TestForgetHTTP.
test_sigint_exits_promptly_with_idle_keepalive_connection`, a timing test that passes 3/3 when run alone: it fails
under the load of the whole suite on this machine, before and independently of these changes.

## What is deliberately **not** here

- **Shell writes** (`sed -i`, `cat > file`, `tee`) still do not enter `fileops`: only file tools do. There is no
  live case yet where that hid an edit, so nothing was added speculatively.
- **The exact current state of a file** stays a `read` away: the proxy keeps snapshots, not a mirror. The receipt
  already says «For the CURRENT state re-read the file». The edits are now visible (change 3); the byte count of
  the current file is not.

## Working with both remotes

```sh
git fetch origin            # upstream
git rebase origin/main      # or merge, when the upstream moves
git push fork feat/switch-latch
```
