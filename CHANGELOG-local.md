# Local fork changelog

Changes made in this fork and not in
[`lastreload/mnemonic-proxy`](https://github.com/lastreload/mnemonic-proxy). Newest first.
The evidence and the test behind each one: [`docs/dev-notes/fork-local.md`](docs/dev-notes/fork-local.md).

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
