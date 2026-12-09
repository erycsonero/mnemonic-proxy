# This is a local fork

Fork of [`lastreload/mnemonic-proxy`](https://github.com/lastreload/mnemonic-proxy) that carries a few changes kept
**outside the upstream**. The upstream's `README.md` is never edited; `CHANGELOG.md` carries **only the entry of
our own fix**, which is the project's convention for a patch that goes upstream — so rebasing stays predictable.
Everything local lives in this file, in [`CHANGELOG-local.md`](CHANGELOG-local.md) (history) and in
[`docs/dev-notes/fork-local.md`](docs/dev-notes/fork-local.md) (evidence and tests).

## What changes here

The full list is the patch set itself — `git log --oneline main..local` (19 commits). The main ones:

- **`recall` with an output id answers with the text**, not only a pointer to the call id; above
  `recall_pointer_over_tokens` (3000) the pointer stays, because spending the window costs more than a round.
- **A single output is returned whole** — the 700-character cut is for lists of outputs.
- **`edit` with the path in the input header reaches `fileops`**, so the file history shows the edits the
  oh-my-pi client makes (before, they were invisible and the model trusted an old read).
- **`toolfix`**: a tool call written as **text** (the model prints the call instead of emitting it) is put back
  where the client can run it — the hold is bounded by `tool_call_hold_max_chars` (4096) and a block the engine
  refused is reported as `strata_rejected_tool_calls`. 16 tests.
- **`notes_retry`**: ask for the handoff notes **again** when the reply is not clean — only for the degenerate
  note (`notes_retry_min_tokens`, default 1024), at most 5 attempts, and `notes_retry_tool_choice` forbids a call
  only when an earlier attempt answered with one. 11 tests.
- **Handoff notes near the window**: the notes budget is preserved at the context limits, the configured reasoning
  allowance is kept when the notes fit, the source is found by binary search, a segment is never sealed over the
  window (nor a slot saved that the seal did not leave on A), and one handoff is done at a time per conversation;
  Cline tool names are recognised in the receipt guard.
- **The conversation (and its segments) survives a change of the `tools` array** — the client changing its tool
  set no longer starts a new conversation.
- **The launcher warns — or stops, with `REQUIRE_TOKENIZER=1` — when the tokenizer is missing**, instead of
  silently estimating chars/3.5.
- **`round-report.sh`**, the round report: premise/recall, compaction, clamps, tool calls, per conversation and a
  traffic light, with `--all` (counting mode and its transitions) and `--live` (the actual prompt).
- **`run-ollama-proxy.sh`**, the launcher for a local Ollama: it probes `/api/version` + `/api/ps` (Ollama has no
  `/v1/status`), passes no config (the window comes from the engine) and stops, with the `systemctl` fix, when the
  model runs below the 16384-token minimum that Ollama's default (4096) produces.

## Branches and remotes

| ref | what |
|---|---|
| `main` | mirror of `upstream/main` (the canonical repo). Never commit here; it only fast-forwards. |
| `local` | the patch set: our commits on top of `main`. This is the branch published to the fork. |
| `origin` | this fork (`erycsonero/mnemonic-proxy`) — where `local` and `main` are pushed |
| `upstream` | `lastreload/mnemonic-proxy` — read-only |

## How to update from the upstream

```sh
./sync-upstream.sh             # fetch, rebase local onto main, run the suite, push
./sync-upstream.sh --no-push   # the same without publishing
```

or by hand:

```sh
git fetch upstream main:main     # main = the upstream tip, fast-forward only
git checkout local && git rebase main
.venv/bin/python -m unittest discover -s tests -t .
git push --force-with-lease origin local
```

`main` is never rewritten (no force-push); only `local` is rebased. `--force-with-lease` aborts if the fork
changed meanwhile. `git diff main...local` (three dots: since the merge-base) is exactly the patch set. The
upstream's `README.md` is never edited; `CHANGELOG.md` carries **only the entry of our own fix**, which is the
project's convention for a patch that goes upstream (expect a small conflict there at rebase time). To send a
patch upstream, branch from the mirror: `git checkout -b fix/x main`, cherry-pick it, push `origin fix/x`, open
the PR.

## Where things are

| file | what |
|---|---|
| [`CHANGELOG-local.md`](CHANGELOG-local.md) | dated history of the local changes |
| [`sync-upstream.sh`](sync-upstream.sh) | fetch upstream → rebase `local` → test → push |
| [`docs/dev-notes/fork-local.md`](docs/dev-notes/fork-local.md) | per change: what, why, the live case, the test that pins it |
| `README.md`, `CHANGELOG.md` | the upstream's, unchanged |
