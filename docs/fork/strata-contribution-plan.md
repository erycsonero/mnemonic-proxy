# Strata contribution plan (2026-12-10)

What to give back, in which order, and why. **Nothing is sent by this document.**

## What the local patch is

`~/Strata`, branch `local/parser-fixes`: 9 commits on **v0.2.28**; the parser/server part is one commit
(`05ff5d309`, 11 files, **+1639/−42**, with 7 test suites). Upstream is **0.2.29** (2026-12-08); PR #6315 is open
against `58ee32277` (19/11). **#6120 is closed upstream**: drop that part of the local patch.

## The pieces, by value

| piece | local evidence | what to do |
|---|---|---|
| envelope content: `{"arguments":{"command":…}}`, `{"arguments":"docker …"}`, `{"arguments":["ls"]}` | **17/26 + 8/26 + 1/26** of the measured refusals | **P1**, the highest value; #6315 does not cover it |
| strict unwrap (every required + at least one declared) | three shapes left alone (`test_tool_call_unwrap`) | **P1** (same PR) |
| diagnostics (`[strata] tool call suspicious:`, refused-name count) | the 26 refusals were counted | **P3**, or fold into P1 |
| live streaming rewrite (H) + held (H') | `✖ Invalid input` 5/5 without H' | **P2**: ported and **green on 0.2.29** (78/78 tests, needs `frontend.py` + `server.py` + `responses.py`); #6315's frontend-only `_close_scan` repair is not enough for the held path |
| setup V (a variant GGUF keeps the published name) | local product behavior | **P4**, an issue first (it is a policy) |
| #6120 | upstream closed | **drop** |
| empty answer (ask once more) | local fix | **P6**, a small focused issue/PR |

## Order

1. **Review comment on #6315** (no competing PR): the probe (17/26, 8/26, 1/26) plus a minimal suggestion — open
   the envelope when the inner object is a dialect slip, accept a plain string or a list under it, and add a
   held/streaming test. **Posted on 2026-12-10:**
   [comment](https://github.com/Niko1221/Strata/pull/6315#issuecomment-7586784936),
   [issue link](https://github.com/Niko1221/Strata/issues/6285#issuecomment-7586790407). Wait for the author; if
   the PR stalls, go to P1.
2. **P1** on a clean 0.2.29 tree: the envelope content + the strict unwrap + tests. Open only if #6315 stalls; if
   it merges first, rebase on it and reduce P1 to the missing shapes.
3. **P3/P6**, then **P2** only with a failing streaming test, then **P4** as an issue.

## Rules

- One concern per PR, a reproduction probe, the measured numbers, tests; the style of #6315 (which is the style
  the maintainer acknowledged).
- No personal paths, no `RUNBOOK`/design docs, no engine/setup config from this machine in the PRs.
- Base on the current main (0.2.29+); the local 0.2.28 is the reference, not the base.
- The upstream has thousands of issues/PRs (#6315 from 19/11 is still open); the local tree stays the operative
  version. This is give-back, not a dependency.
