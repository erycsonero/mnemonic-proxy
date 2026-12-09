#!/bin/sh
# Sync this fork's patch set onto the upstream tip and publish it to the fork.
#
#   ./sync-upstream.sh              fetch upstream, rebase local onto main,
#                                   run the test suite, push local to origin
#   ./sync-upstream.sh --no-push    same without the push
#
# `main` is a mirror of upstream/main and only fast-forwards: the rebase happens
# on `local`, so `main` is never rewritten. `git diff main..local` is the patch set.
# `git diff main..local -- README.md CHANGELOG.md` must stay empty: the upstream
# documentation is never edited here.
set -eu
cd "$(dirname "$0")" || exit 1

PUSH=1
[ "${1:-}" = "--no-push" ] && PUSH=0

# main = upstream tip; fails instead of creating a merge if it is not a fast-forward
git fetch upstream main:main --prune
git checkout local
git rebase main
.venv/bin/python -m unittest discover -s tests -t .
if [ "$PUSH" = 1 ]; then
  git push --force-with-lease origin local
fi
