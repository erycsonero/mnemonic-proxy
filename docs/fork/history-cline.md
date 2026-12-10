# The Cline history behind this fork (2026-10-31 .. 2026-11-19)

Before the end-to-end A/B with oh-my-pi, the same OpenLDAP task was run 15+ times with Cline (about 50 h of
GPU), first through the proxy and then directly against Strata. That history produced the patches and exposed a
Strata parser bug.

## Three different failures, three different fixes

| failure | what the logs showed | fix |
|---|---|---|
| **silent stop** (through the proxy) | the model wrote the call as text (`<function=editor>` with `path/new_text/old_text`); the engine named it `edit_file` in `strata_rejected_tool_calls` (the request declared `editor`); Cline had no call to run and its system prompt treats "no tool call" as completed, so the turn ended with 2 h 26 of work behind it | **toolfix** (`5f5de68`): a call written as text is put back where the client can run it; and the **Cline tool names** in the receipt guard (`a785328`, 0.3.27: `editor`, `write_to_file`, `replace_in_file`, `insert_content`, `apply_diff`, `search_and_replace`, `run_commands`, `execute_command`, `terminal`) |
| **loop detection** (direct to Strata) | malformed tool arguments reached the client unchanged (four shapes: `command` for `commands`, an `arguments` envelope, objects where the schema wants strings, `queries` objects); the client dropped every call, the model repeated the same answer, Cline's loop detector stopped the run | **Strata parser**, issue [#6285](https://github.com/Niko1221/Strata/issues/6285) (measured 7/270, 9/330 and 28/457 requests, ~6 %); local branch `local/parser-fixes` in `~/Strata` (`LOCAL-FIXES.md`: A/F, B, D/G, diag, H, H', V, #6120, empty answer; seven test suites) |
| **shrinking output budget** | with Cline's Context at 1x the engine window, its own output budget collapsed from 32,000 to 1,272 tokens at ~84K of unmasked history; a call was cut mid-arguments (`finish=length`) | **Cline Context at 10x** (upstream `docs/agents.md`: 2x grew the unmasked history to 246K in two hours and the budget fell to 909) |

## The data recovered from the runs

`~/backups/mnemonic-proxy/v0.3.28-worktree-2026-12-09.tar.gz` holds the proxy data of the Cline period
(`mnemonic-proxy-v0.3.28/data`, extracted to `data-cline/`): **18 conversations, 2026-10-31 .. 11-19, 54
handoffs, 5,539 recall ids cited, 3 absent (0.054 %) in 2 notes, 3 notes cut (`finish=length`), 1 empty, 609
`response_clamped`**. The cut and empty notes — not the ids — are the damage the notes budget fixes.

The task folders are `~/Documentos/ORGANIZACOES/openldap-125b{1..16}` (through the proxy) and
`openldap-noproxy-*` (direct to Strata, where the parser bug surfaced). `openldap-125b/RELATORIO.md` and the
READMEs of `125b`, `125b3`, `125b4`, `125b6` carry the acceptance results; the folders whose `README.md` is 0
bytes stopped before writing anything.

Related: [PR #92](https://github.com/lastreload/mnemonic-proxy/pull/92), `~/Strata/LOCAL-FIXES.md`, and
[`pr-92-handoff-notes-budget.md`](pr-92-handoff-notes-budget.md) (the measurements and the client analysis).
