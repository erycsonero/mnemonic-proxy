# Posted on Strata PR #6315 (2026-12-10)

Posted comment: https://github.com/Niko1221/Strata/pull/6315#issuecomment-7586784936
Short link on the issue: https://github.com/Niko1221/Strata/issues/6285#issuecomment-7586790407

The text below is the body that was posted (the header above is local).

Thanks — the probe, the three shapes and the conservative "only when the schema settles it" rules are exactly
what this needed, and repairing the held parameters in `_close_scan` is the right direction. Two things are
missing for the runs that produced #6285.

### 1. The envelope's content

The issue's row 2 is the envelope with a **declared** object inside. The real data is mostly the envelope with
something the schema does not declare inside it. Probe with the PR's own functions (helpers stubbed, the
`run_commands` schema):

| arguments the model wrote | PR #6315 |
|---|---|
| `{"command": "ls -la"}` (issue row 1) | `{"commands": ["ls -la"]}` |
| `{"arguments": {"commands": ["ls"]}}` (issue row 2) | `{"commands": ["ls"]}` |
| `{"commands": [{"cmd": "ls"}]}` (issue row 3) | `{"commands": ["ls"]}` |
| `{"arguments": {"command": "ls"}}` | **unchanged** — `all(k in props …)` is false; the inner object is a dialect slip |
| `{"arguments": "docker compose up -d"}` | **unchanged** — `inner` must be a dict |
| `{"arguments": ["ls"]}` | **unchanged** |

Of the 26 `run_commands` calls refused for a missing `commands` in the Cline runs behind #6285: **17** carried
`{"arguments": {"command": …}}`, **8** carried the shell command as plain text, **1** carried a list. Suggestion:
in the envelope branch, when the inner object is not all-declared, try the same dialect repair on it (`command` →
`commands`, arrays of objects → their strings); when the inner value is a plain string or a list for a single
required array of strings, wrap it.

### 2. The held call: `_close_scan` is necessary but not sufficient

This one cost us a failing test and is easy to miss. `_close_scan` is where the **frontend** decides not to emit
the held call's arguments (by design, a held call streams no JSON). The arguments the client validates, however,
are produced by the **server**: `server.py` (`openai_chunks` / `streamed_args`) and `responses.py` (`Assembler`).
With the frontend repair alone, the held call streams **no** arguments and the client answers `✖ Invalid input`
— 5 of 5 measured. With the four files (frontend, server, responses, http_api) the local seven suites pass on
0.2.29 (78 tests). `test_stream_held_call.py` and `test_stream_live_rewrite.py` pin both sides.

### What I can bring

The local tree has the envelope rule as `repair_envelope_content` and the held flush as the H' patch (0.2.28,
branch `local/parser-fixes`); I ported both to 0.2.29 (78 tests green). Happy to send the envelope rule as a small
patch here, or a follow-up PR for either piece — whichever is easier for you.
