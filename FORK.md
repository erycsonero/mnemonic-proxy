# This is a local fork

Fork of [`lastreload/mnemonic-proxy`](https://github.com/lastreload/mnemonic-proxy) that carries a few changes kept
**outside the upstream**. The upstream's `README.md` and `CHANGELOG.md` are left **untouched on purpose**, so that
rebasing onto it stays clean: everything local lives in this file, in [`CHANGELOG-local.md`](CHANGELOG-local.md)
(history) and in [`docs/dev-notes/fork-local.md`](docs/dev-notes/fork-local.md) (evidence and tests).

## What changes here

- **`recall` with an output id answers with the text**, not only a pointer to the call id; above
  `recall_pointer_over_tokens` (3000) the pointer stays, because spending the window costs more than a round.
- **A single output is returned whole** — the 700-character cut is for lists of outputs.
- **`edit` with the path in the input header reaches `fileops`**, so the file history shows the edits the
  oh-my-pi client makes (before, they were invisible and the model trusted an old read).
- **The launcher warns — or stops, with `REQUIRE_TOKENIZER=1` — when the tokenizer is missing**, instead of
  silently estimating chars/3.5.
- **`round-report.sh`**, the round report: premise/recall, compaction, clamps, tool calls, per conversation and a
  traffic light, with `--all` (counting mode and its transitions) and `--live` (the actual prompt).
- **`run-ollama-proxy.sh`**, the launcher for a local Ollama: it probes `/api/version` + `/api/ps` (Ollama has no
  `/v1/status`), passes no config (the window comes from the engine) and stops, with the `systemctl` fix, when the
  model runs below the 16384-token minimum that Ollama's default (4096) produces.

## How to update from the upstream

```sh
git fetch origin
git rebase origin/main
git push --force-with-lease fork local/main:main
```

`--force-with-lease` is required because the rebase rewrites the local commit ids; the lease aborts if someone
else pushed meanwhile. Remotes: `origin` = upstream, `fork` = this fork.

## Where things are

| file | what |
|---|---|
| [`CHANGELOG-local.md`](CHANGELOG-local.md) | dated history of the local changes |
| [`docs/dev-notes/fork-local.md`](docs/dev-notes/fork-local.md) | per change: what, why, the live case, the test that pins it |
| `README.md`, `CHANGELOG.md` | the upstream's, unchanged |
