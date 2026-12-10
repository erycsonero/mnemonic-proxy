# Fork documentation

This folder holds **this fork's own documentation**. The upstream's `docs/` pages are edited only by the patches
themselves (to document the option they add), never for fork housekeeping; the fork's entry points stay at the
repository root.

| file | what |
|---|---|
| [`../../FORK.md`](../../FORK.md) | what this fork changes, the branch model, how to update |
| [`../../CHANGELOG-local.md`](../../CHANGELOG-local.md) | dated history of the local changes |
| [`fork-local.md`](fork-local.md) | per change: what, why, the live case, the test that pins it |
| [`pr-92-handoff-notes-budget.md`](pr-92-handoff-notes-budget.md) | PR #92 dossier: body, the author's comments and the maintainer's review |
| [`measure-note-ids.py`](measure-note-ids.py) | counts the recall ids in the handoff notes that are absent from the archive |
| [`measure-tool-shapes.py`](measure-tool-shapes.py) | counts the tool-call shapes and the client's refusals in the Cline history (the census the #6285 review quotes) |

Why not `docs/dev-notes/`: that is the upstream's raw experiment log (partly in Italian). `docs/fork/` is ours,
and it stays outside the tested documentation set — `tools/readme_blocks.doc_files()` reads `README.md` +
`docs/*.md` only (non-recursive), so a subdirectory here cannot break the README tests.
