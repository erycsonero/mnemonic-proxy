#!/bin/sh
# Start mnemonic-proxy in front of the local Ollama server.
#
# Ollama must ALREADY be running (sudo systemctl start ollama, or `ollama serve`).
# Then point the client (OpenAI base URL) at http://127.0.0.1:8097/v1
#
# Differences from run-strata-proxy.sh, all on purpose:
#  * probe: Ollama has no /v1/status. It is recognised by GET /api/version plus a
#    coherent GET /api/ps (ctxproxy/enginectx.py:detect_flavor), so that is what is
#    checked here; a 200 on /api/version alone is not enough (gateways answer it).
#  * no config by default: Ollama reports the context it really runs with
#    (models[].context_length in /api/ps) and the proxy reads it before EVERY
#    request. A config `window` is only an upper bound, and one bigger than the
#    engine context refuses the start (engines.window_mismatch). Passing the
#    Strata config.json here would also carry its slot_dir/kv_archive, which do
#    not apply to Ollama's base mode (no saved state, no slots).
#  * context: Ollama cuts an over-long prompt IN SILENCE (it drops the oldest
#    messages) and its default is 4096, below the proxy minimum of 16384: every
#    request would be refused with HTTP 400. This script reads the loaded context
#    and stops with the fix (set OLLAMA_CONTEXT_LENGTH on the service); after a
#    model load the proxy picks the new context up by itself.
#
# Everything is overridable by environment variable, e.g.:
#   OLLAMA_URL=http://127.0.0.1:11434 PORT=8097 ./run-ollama-proxy.sh
#   CONFIG=./config-ollama.json ./run-ollama-proxy.sh      # optional, window as upper bound
#   TOKENIZER=/path/to/tokenizer ./run-ollama-proxy.sh     # exact count (needs `tokenizers`)
#
# The data folder is separate from Strata's on purpose: sessions and the journal of
# two engines in one ./data would mix in the round report. For the report:
#   J=./data-ollama/journal.jsonl ./round-report.sh
OLLAMA_URL="${OLLAMA_URL:-http://127.0.0.1:11434}"
HOST="${HOST:-127.0.0.1}"
PORT="${PORT:-8097}"
DATA="${DATA:-./data-ollama}"
CONFIG="${CONFIG:-}"            # empty: the engine reports the window (recommended)
TOKENIZER="${TOKENIZER:-}"      # empty: chars/3.5 estimate with the +15% generic slack
PROBE_TIMEOUT="${PROBE_TIMEOUT:-3}"
ALLOW_SMALL_WINDOW="${ALLOW_SMALL_WINDOW:-0}"   # 1: let a context < 16384 through (testing only)
MIN_WINDOW=16384                # ctxproxy/engines.py MIN_WINDOW
RECOMMENDED_WINDOW=32768        # ctxproxy/engines.py RECOMMENDED_WINDOW
# a number: the python probe does float(), and a non-numeric value would become an
# empty timeout
case "$PROBE_TIMEOUT" in ''|*[!0-9]*) PROBE_TIMEOUT=3 ;; esac

cd "$(dirname "$0")" || exit 1

# ---- helpers -------------------------------------------------------------
venv_has() { [ -x "$1/bin/mnemonic-proxy" ]; }
venv_zstd() { [ -x "$1/bin/python" ] && "$1/bin/python" -c 'import compression.zstd' >/dev/null 2>&1; }

# Environment: the same philosophy as run-strata-proxy.sh — setup.sh prepares what
# is missing. SKIP_SETUP=1 skips the check.
if [ "${SKIP_SETUP:-0}" != 1 ] && [ -x ./setup.sh ]; then
  if ! ./setup.sh --check >/dev/null 2>&1; then
    echo "[run-ollama-proxy] incomplete environment: running ./setup.sh ..."
    ./setup.sh || exit 1
  fi
fi

if [ -z "$VENV" ]; then
  if venv_has .venv314 && venv_zstd .venv314; then VENV=.venv314
  elif venv_has .venv && venv_zstd .venv; then VENV=.venv
  elif venv_has .venv314; then VENV=.venv314
  else VENV=.venv; fi
fi
venv_has "$VENV" || { echo "mnemonic-proxy not installed in $VENV (./setup.sh installs it)" >&2; exit 1; }

# ---- the engine: probe /api/version + /api/ps, then the context it really runs --
# Prints: OK / NOOLLAMA / CONN, then (OK only) version, context, model.
# context 0 = no model loaded (the proxy loads it on the first request and reads
# the context again); several loaded models -> the smallest context (the safe one).
probe_ollama()
{
  "$VENV/bin/python" - "$OLLAMA_URL" "$PROBE_TIMEOUT" <<'PY' 2>/dev/null
import json, sys, urllib.error, urllib.request
base, to = sys.argv[1].rstrip("/"), float(sys.argv[2])

def get(path):
    try:
        with urllib.request.urlopen(base + path, timeout=to) as r:
            return r.status, json.loads(r.read().decode("utf-8", "replace"))
    except urllib.error.HTTPError as e:
        return e.code, None
    except Exception:
        return 0, None

st, ver = get("/api/version")
if st == 0:
    print("CONN"); sys.exit(0)
if st != 200 or not isinstance(ver, dict) or not isinstance(ver.get("version"), str):
    print("NOOLLAMA"); sys.exit(0)
st, ps = get("/api/ps")
if st != 200 or not isinstance(ps, dict) or not isinstance(ps.get("models"), list):
    print("NOOLLAMA"); sys.exit(0)
ctx, model = 0, ""
for m in ps["models"]:
    if not isinstance(m, dict):
        continue
    try:
        n = int(m.get("context_length") or m.get("num_ctx") or 0)
    except (TypeError, ValueError):
        n = 0
    name = m.get("name") or m.get("model") or ""
    if not model and name:
        model = name
    if n and (not ctx or n < ctx):
        ctx = n
print("OK"); print(ver["version"]); print(ctx); print(model)
PY
}

PROBE=$(probe_ollama)
STATUS=$(printf '%s\n' "$PROBE" | sed -n '1p')
case "$STATUS" in
  OK)
    OLLAMA_VERSION=$(printf '%s\n' "$PROBE" | sed -n '2p')
    CTX=$(printf '%s\n' "$PROBE" | sed -n '3p')
    MODEL=$(printf '%s\n' "$PROBE" | sed -n '4p')
    ;;
  CONN)
    echo "Ollama does not answer at $OLLAMA_URL/api/version (connection failed or timeout) - start it first:" >&2
    echo "  sudo systemctl start ollama        (or: ollama serve)" >&2
    exit 1 ;;
  *)
    echo "the address $OLLAMA_URL answers, but it does not look like Ollama: /api/version must return" >&2
    echo '{"version": "..."} and /api/ps a valid {"models": [...]} (ctxproxy/enginectx.py:detect_flavor).' >&2
    echo "A plain /v1 forwarder or another server: pass the real Ollama URL in OLLAMA_URL." >&2
    exit 1 ;;
esac

case "$CTX" in ''|*[!0-9]*) CTX=0 ;; esac

# ---- context: Ollama's default 4096 is below the proxy minimum ----------------
if [ "$CTX" -gt 0 ] && [ "$CTX" -lt "$MIN_WINDOW" ]; then
  if [ "$ALLOW_SMALL_WINDOW" = 1 ]; then
    echo "=============================================================================" >&2
    echo "[run-ollama-proxy] WARNING: $MODEL runs with a context of $CTX tokens, below the" >&2
    echo "  minimum $MIN_WINDOW (recommended $RECOMMENDED_WINDOW). ALLOW_SMALL_WINDOW=1:" >&2
    echo "  requests will be short and the engine may cut long prompts in silence." >&2
    echo "=============================================================================" >&2
    MNEMONIC_PROXY_ALLOW_SMALL_WINDOW=1
    export MNEMONIC_PROXY_ALLOW_SMALL_WINDOW
  else
    echo "Ollama runs $MODEL with a context of $CTX tokens: the proxy minimum is $MIN_WINDOW" >&2
    echo "(recommended $RECOMMENDED_WINDOW). Every request would be refused with HTTP 400." >&2
    echo "  Fix the service and restart it:" >&2
    echo "    sudo systemctl edit ollama" >&2
    echo "      [Service]" >&2
    echo "      Environment=\"OLLAMA_CONTEXT_LENGTH=$RECOMMENDED_WINDOW\"" >&2
    echo "    sudo systemctl restart ollama" >&2
    echo "  (raise it as far as the VRAM allows; to test with a small context anyway:" >&2
    echo "   ALLOW_SMALL_WINDOW=1 $0)" >&2
    exit 1
  fi
elif [ "$CTX" = 0 ]; then
  # no model loaded: the proxy loads it on the first request and reads the context
  # again. Warn now if the service does not set the context at all (Ollama's
  # default 4096 would make the first request fail).
  echo "[run-ollama-proxy] no model loaded yet: the context is read on the first request." >&2
  if command -v systemctl >/dev/null 2>&1; then
    UNIT_ENV=$(systemctl show ollama -p Environment 2>/dev/null || true)
    case "$UNIT_ENV" in
      *OLLAMA_CONTEXT_LENGTH*) : ;;
      *)
        if [ -n "$UNIT_ENV" ]; then
          echo "[run-ollama-proxy] the ollama.service sets no OLLAMA_CONTEXT_LENGTH: its default (4096) is" >&2
          echo "  below the proxy minimum $MIN_WINDOW and the first request would be refused (HTTP 400)." >&2
          echo "  Set it before using the proxy:" >&2
          echo "    sudo systemctl edit ollama    # [Service] Environment=\"OLLAMA_CONTEXT_LENGTH=$RECOMMENDED_WINDOW\"" >&2
          echo "    sudo systemctl restart ollama" >&2
        fi ;;
    esac
  fi
fi


# ---- config (optional) and tokenizer ------------------------------------------
if [ -n "$CONFIG" ] && [ ! -f "$CONFIG" ]; then
  echo "config file not found: $CONFIG (omit CONFIG to let the engine report the window)" >&2
  exit 1
fi
if [ -n "$TOKENIZER" ] && [ ! -e "$TOKENIZER" ]; then
  echo "[run-ollama-proxy] WARNING: tokenizer not found: $TOKENIZER" >&2
  echo "  counting will be ESTIMATED (chars/3.5); check the path or unset TOKENIZER." >&2
  TOKENIZER=""
fi
if [ -z "$TOKENIZER" ]; then
  echo "[run-ollama-proxy] token counts are ESTIMATED (chars/3.5, +15% slack on generic engines): pass" >&2
  echo "  TOKENIZER=<tokenizer.json or a Strata pack tokenizer dir> for an exact count (needs 'tokenizers')." >&2
  echo "  On a dense vocabulary (qwen35 measured) chars/3.5 fell ~40% short and Ollama cut the prompt in silence." >&2
fi

if [ "$CTX" -gt 0 ]; then CTX_TXT="$CTX"; else CTX_TXT="read on first request"; fi
echo "[run-ollama-proxy] venv=$VENV upstream=$OLLAMA_URL ($OLLAMA_VERSION) listen=$HOST:$PORT data=$DATA config=$([ -n "$CONFIG" ] && echo "$CONFIG" || echo none) tokenizer=$([ -n "$TOKENIZER" ] && echo "$TOKENIZER" || echo 'chars/3.5') ctx=$CTX_TXT model=$([ -n "$MODEL" ] && echo "$MODEL" || echo 'sent by the agent')"
echo "[run-ollama-proxy] point the agent at http://$HOST:$PORT/v1 (model as in Ollama) and turn its own compaction off."
set --
[ -n "$CONFIG" ] && set -- --config "$CONFIG"
[ -n "$TOKENIZER" ] && set -- "$@" --tokenizer "$TOKENIZER"
exec "$VENV/bin/mnemonic-proxy" \
  --upstream "$OLLAMA_URL" \
  --host "$HOST" --port "$PORT" \
  --data "$DATA" "$@"

