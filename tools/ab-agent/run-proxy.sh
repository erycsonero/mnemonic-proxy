#!/bin/sh
# Start one arm of the A/B in front of a running Strata.
#
#   ./run-proxy.sh old [port]    upstream main, worktree /home/dredd/ab-old, data-ab-old
#   ./run-proxy.sh new [port]    this fork (local), data-ab-new
#
# The proxy runs from the arm's checkout with the repository venv, so `ctxproxy` is the arm's own code
# (cwd is first on sys.path). The Strata pack tokenizer is passed to both arms, so counting is exact.
set -eu

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
TOKENIZER="${TOKENIZER:-$HOME/Strata-data/packs/iq3_xxs/tokenizer}"
arm="${1:-}"
case "$arm" in
  old) dir=/home/dredd/ab-old; port="${2:-8095}" ;;
  new) dir="$ROOT";            port="${2:-8096}" ;;
  *) echo "usage: $0 old|new [port]" >&2; exit 2 ;;
esac

data="$ROOT/data-ab-$arm"
mkdir -p "$data"
cd "$dir"
exec "$ROOT/.venv/bin/python" -m ctxproxy.server \
  --upstream "${STRATA_URL:-http://127.0.0.1:8080}" \
  --host 127.0.0.1 --port "$port" \
  --data "$data" \
  ${TOKENIZER:+--tokenizer "$TOKENIZER"}
