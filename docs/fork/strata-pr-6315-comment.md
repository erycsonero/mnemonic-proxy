# Draft review comment for Strata PR #6315 (not posted)

Thanks — the probe and the tests are good, and repairing the held parameters in `_close_scan` is the right place
for the streamed arguments. One shape is missing for the runs this issue came from: the envelope's **content**.

Probe against the PR's own functions (the helpers stubbed, the schema of `run_commands`):

| arguments the model wrote | PR #6315 |
|---|---|
| `{"command": "ls -la"}` (issue row 1) | `{"commands": ["ls -la"]}` |
| `{"arguments": {"commands": ["ls"]}}` (issue row 2) | `{"commands": ["ls"]}` |
| `{"commands": [{"cmd": "ls"}]}` (issue row 3) | `{"commands": ["ls"]}` |
| `{"arguments": {"command": "ls"}}` | **unchanged** — `all(k in props …)` is false, the inner object is a dialect slip |
| `{"arguments": "docker compose up -d"}` | **unchanged** — `inner` must be a dict |
| `{"arguments": ["ls"]}` | **unchanged** |

On the Cline runs that produced #6285, of the 26 `run_commands` calls refused for a missing `commands`: **17**
carried `{"arguments": {"command": …}}`, **8** carried the shell command as plain text
(`{"arguments": "docker …"}`), and **1** carried a list. The issue's row 2 is the pure envelope; the real data is
mostly these three.

Suggestion: in the envelope branch, when the inner object is not all-declared, try the same dialect repair on it
(the single required array of strings: `command` → `commands`; an array of objects → its strings); when the inner
value is a plain string or a list for a single required array of strings, wrap it. A held/streaming test would
also pin the `_close_scan` path, where our `✖ Invalid input` was 5/5 without the held repair.

The local tree has this as `repair_envelope_content` (0.2.28, branch `local/parser-fixes`); I can send it as a
follow-up PR if you prefer that to folding it into this one.

One more point from porting the local patch to 0.2.29: the held-argument repair in `_close_scan` is necessary
but not sufficient by itself. The local H' also touches `server.py` (`openai_chunks` / `streamed_args`) and
`responses.py` (`Assembler`); without those, a held call streams **no** arguments at all and the client answers
`✖ Invalid input` (5/5 measured). The local suites `test_stream_held_call.py` and `test_stream_live_rewrite.py`
pin both sides; all 78 tests pass on 0.2.29 with the four files (frontend, server, responses, http_api).
