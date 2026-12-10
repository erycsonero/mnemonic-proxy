# Strata PR #6315 vs the local parser patch (review, 2026-12-10)

PR: [Niko1221/Strata#6315](https://github.com/Niko1221/Strata/pull/6315) (MegaRushX, open, +152/-1):
`terminal/serve/frontend.py` + `test_tool_corpus.py`. It adds `repair_arguments` (an `arguments` envelope, the
plural `s`, an array of objects) at the end of `parse_tool_call` and on the held parameters in `_close_scan`.

Probe: the PR's own functions (module helpers stubbed) against the shapes the local Cline runs measured
(`~/Strata/terminal/serve/frontend.py:repair_envelope_content`, docstring: 17 slip-inside + 8 plain text + 1
list = 26 refusals):

| shape | PR #6315 | local patch |
|---|---|---|
| `{"command": "ls -la"}` (issue row 1) | `{"commands": ["ls -la"]}` | same |
| `{"arguments": {"commands": ["ls"]}}` (issue row 2) | `{"commands": ["ls"]}` | same |
| `{"commands": [{"cmd": "ls"}]}` (issue row 3) | `{"commands": ["ls"]}` | same |
| `{"arguments": {"command": "ls"}}` (**17/26 local**) | **unchanged** — `all(k in props ...)` requires every inner key to be declared | repaired (`repair_envelope_content`) |
| `{"arguments": "docker ..."}` (**8/26 local**) | **unchanged** — `inner` must be a dict | wrapped as `{"commands": ["docker ..."]}` |
| `{"arguments": ["ls"]}` (**1/26 local**) | **unchanged** | `{"commands": ["ls"]}` |

## What it does well

Small pure helpers, conservative rules ("only when the schema settles it"), negative tests (two required
parameters, a tool that really declares `arguments`, an ambiguous object), and it repairs the held parameters in
`_close_scan`, so the streamed arguments equal the final call (the local H' hole).

## What it lacks, against the local patch

- the three dominant real shapes above (25 of the 26 measured refusals);
- the wider envelope names (`function`, `parameters`, `payload`, `input`, `argument`, `args`);
- the strict envelope rule (every required + at least one declared);
- the live streaming rewrite (H): the PR repairs at close, it does not rewrite while streaming;
- the diagnostics (`[strata] tool call suspicious:` and the refused-name count);
- `#6120`, the empty-answer retry, the setup.py V fix (separate issues, but the local patch has them);
- a held/streaming test: its `_close_scan` change is untested.

The PR is based on `58ee32277` (main of 19/11); the local tree is 0.2.28 (05/12), so it will need a rebase.

## Ported to 0.2.29 (2026-12-10)

The local patch applies to 0.2.29 with `git apply --3way` (frontend 619 insertions, server 63, responses 6,
http_api 16; zero conflicts). The 7 suites are **78 passed + 47 subtests** once `server.py` and `responses.py` are
in: the held-call test failed with the frontend alone, because the held arguments reach the client through
`openai_chunks`/`streamed_args` and `responses.Assembler`, not through `_close_scan`. That is the piece #6315's
frontend-only `_close_scan` repair does not carry: the held call streams nothing and the client answers
`✖ Invalid input` (5/5 measured). The slim P1 branch (envelope + strict unwrap + dialect/array, final call) is
**53 passed + 3 subtests**.

## Verdict

A good fix for the issue **as filed**, partial for the Cline data. If it lands, keep the local patch and rebase it
on top, dropping the overlapping helpers; or contribute the two missing shapes and the held test.
