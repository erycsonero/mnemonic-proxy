# Local fork changelog

Changes made in this fork and not in
[`lastreload/mnemonic-proxy`](https://github.com/lastreload/mnemonic-proxy). Newest first.
The evidence and the test behind each one: [`docs/fork/fork-local.md`](docs/fork/fork-local.md).

## 2026-12-10

- **One port for both launchers: 8096.** `run-ollama-proxy.sh` defaulted to 8097 while `run-strata-proxy.sh`
  uses 8096, so the agent needed two base URLs; the header, the examples and the RUNBOOK still said 8097 after
  the local change. Now both listen on **8096 on purpose** (one base URL in the agent, nothing to change when the
  engine changes) and the launcher **checks the port first**: if something is already listening it stops with one
  line ("another proxy is probably running … ONE AT A TIME") instead of the proxy's socket traceback — this
  station does not hold a Strata model and an Ollama model in RAM/VRAM together. `PORT=8098` remains for the
  exception. `tests/test_setup_scripts.py::OllamaScriptTests::test_a_busy_port_says_the_other_proxy_is_running`.
- **`RECOMMENDED_WINDOW` 65536, with the reason written down.** It is the value only suggested in the small-context
  message (never an override: the proxy reads the real context from Ollama). Upstream suggests 32768; on this
  station (16 GB of VRAM, dense models up to ~10 GB and MoE up to ~23 GB with some RAM offload) 65536 fits, and
  the commented-out upstream value was replaced by that explanation.
- **`run-ollama-proxy.sh` discovers the tokenizer and VERIFIES it.** Ollama publishes none (no `/tokenize`,
  nothing in `/api/show`), so the launcher reads the model's own GGUF from the local store (the blob of the
  loaded model, both the `manifests/` and the 0.4x `manifests-v2/` layouts) and accepts a Strata pack tokenizer
  only when its vocabulary, merges, token types and pre-tokenizer are the **same lists** — a match of the family
  or of the size is not enough. No match: nothing is passed and the count stays estimated, with the reason on
  screen. Live 10/12/2026, `ornith-clean:9b`: it picked `packs/iq3_xxs/tokenizer` (248320 tokens, 247587 merges,
  pre qwen35), the same pack that had to be typed by hand before. New: `OLLAMA_MODELS`, `PACKS`.
  `tests/test_setup_scripts.py::OllamaScriptTests` (13, four new).
- **The window read from the engine is a note, not a `warning`.** `engines.apply` logged
  `warning: window from engine n_ctx: 65536 (was 131072); thresholds scaled x0.500` when nothing was configured:
  it read like a conflict with a window the operator never wrote (live 10/12/2026, Ollama at 65536, no config).
  The scaling is the normal path; the line now says so and `warn` (what `check` reports) is left to real
  problems, while the journal keeps `engine_window` with `was`/`scaled`.
  `tests/test_engines.py::TestApply::test_window_from_the_engine_is_a_note_not_a_warning`.

## 2026-11-15 — 2026-11-21 (documented 2026-12-09)

- **`notes_retry`**: extra attempts at the handoff notes when the reply is not clean. Flags
  `notes_retry` (0 = off), `notes_retry_tool_choice` (a call is forbidden only when an earlier attempt answered
  with one) and `notes_retry_min_tokens` (default 1024: the retry is for the degenerate note, not for a small
  one); attempts capped at 5. Live: a `recovered(35)` became a **4,444-token `clean`** — 58 tokens in ~2 s, then
  the full note. `tests/test_notes_retry.py` (11).
- **`toolfix`**: a tool call written as **text** is put back where the client can run it. The hold is bounded by
  `tool_call_hold_max_chars` (4096), a block the engine refused is surfaced as `strata_rejected_tool_calls`, and
  `looks_like_call_start` decides what may still become a call. Measured 19/11/2026: one round of **2 h 26**
  lost. `tests/test_tool_call_recovery.py` (16).
- **Handoff notes near the window**: the notes budget survives the context limits, the configured reasoning
  allowance is kept when the notes fit (0.3.31 review), the source is found by binary search instead of one count
  per group, a segment is never sealed over the window nor a slot saved that the seal did not leave on A, and one
  handoff is done at a time per conversation. Cline tool names are recognised in the receipt guard. PR #92
  (offered upstream, still open): 13 handoffs — **3 clamped, 2 cut, 1 empty**; after the fix, nine handoffs with
  22.5–24.1K of room and a **2,521-token note** at a 3,199-token edge. Dossier:
  [`docs/fork/pr-92-handoff-notes-budget.md`](docs/fork/pr-92-handoff-notes-budget.md).
- **A change of the `tools` array keeps the conversation and its segments** — the client changing its tool set no
  longer starts a new conversation.

## 2026-12-09

- **`recall` with an output id answers with the text.** `{"id":"r…","mode":"output"}` returned only
  `[recall: output id=r… comes from call id=a…]`, so the model had to ask again with the call id (live: one extra
  round, 35.8 s). New key `recall_pointer_over_tokens` (3000): inside it the output itself, above it the pointer.
- **A single output is returned whole.** The 700-character cut in `around` is for lists of outputs; with one
  output the `fit()` budget is the cap. Live: `docker-compose.yml` (2.626 tokens) came back cut and the model
  paged with four `offset` calls.
- **`edit` with the path in the input header reaches `fileops`.** The oh-my-pi client sends
  `{"input":"[scripts/init-host.sh#4895]\nPUT 14-18: …"}`; without the header fallback the edits never entered
  the file history, and the model believed an archived read was the current file.
- **The launcher warns when the tokenizer is missing**, and stops with `REQUIRE_TOKENIZER=1` (default 0, the
  project contract). Live 06/12/2026: four hours of a session estimated, worst drift 34.8 %.
- **`round-report.sh`**: the full round report (premise/recall, compaction, clamps, tool calls, per conversation,
  traffic light; `--all` with the counting mode and its transitions; `--live` with the actual prompt). The
  Portuguese `verifica-rodada.sh` stays on the author's machine only (gitignored).
- **`run-ollama-proxy.sh`**: the same launcher as `run-strata-proxy.sh`, for a local Ollama. It probes
  `/api/version` + `/api/ps` (the proxy recognises Ollama by those; there is no `/v1/status`), passes **no config**
  (the window is read from the engine before every request) and keeps its own `./data-ollama`. Live 09/12/2026:
  with the service's default context (4096) every request would be refused (HTTP 400), so the script reads the
  loaded context and stops with the `OLLAMA_CONTEXT_LENGTH` fix; with 32768 it starts with `window=32768`. Without
  a tokenizer chars/3.5 estimated 290 tokens for a 466-token prompt (38 % short); the qwen35 pack tokenizer
  (`Strata-data/packs/iq3_xxs/tokenizer`) counted 495 (6 % over, safe).
