#!/bin/sh
# Start mnemonic-proxy in front of the local Ollama server.
#
# Ollama must ALREADY be running (sudo systemctl start ollama, or `ollama serve`).
# Then point the client (OpenAI base URL) at http://127.0.0.1:8096/v1
#
# Port: 8096, the SAME port run-strata-proxy.sh uses, on purpose - the agent keeps one base URL and nothing has
# to be changed when the engine changes. One proxy at a time: this station's RAM/VRAM does not hold a Strata model
# and an Ollama model together, so stop the other one first (the launcher checks the port and says so).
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
#   OLLAMA_URL=http://127.0.0.1:11434 ./run-ollama-proxy.sh
#   PORT=8098 ./run-ollama-proxy.sh                        # only to have both proxies up at once
#   CONFIG=./config-ollama.json ./run-ollama-proxy.sh      # optional, window as upper bound
#   TOKENIZER=/path/to/tokenizer ./run-ollama-proxy.sh     # exact count (needs `tokenizers`)
#
# Tokenizer: it is found, not guessed. Ollama publishes no tokenizer (there is no /tokenize and /api/show does
# not carry one), but the GGUF it runs IS on this host whenever the engine is: the blob file of the loaded model,
# whose header carries the whole vocabulary, the merges, the token types and the pre-tokenizer name. That is the
# model's OWN tokenizer, so it is used to VERIFY a candidate instead of trusting a name. Candidates are the
# tokenizers of the Strata packs ($PACKS/*/tokenizer, the folder of the pack's vocab.json + merges.txt +
# token_type.json + descriptor); one is accepted only when every one of those lists is identical to the GGUF's.
# No pack matches -> nothing is passed and the count stays estimated (chars/3.5): a tokenizer of another family
# would be worse than the estimate, silently under-counting. Overrides: TOKENIZER (used as given),
# OLLAMA_MODELS (where the local store is), PACKS (where the candidate packs are).
#
# The data folder is separate from Strata's on purpose: sessions and the journal of
# two engines in one ./data would mix in the round report. For the report:
#   J=./data-ollama/journal.jsonl ./round-report.sh
OLLAMA_URL="${OLLAMA_URL:-http://127.0.0.1:11434}"
HOST="${HOST:-127.0.0.1}"
PORT="${PORT:-8096}"
DATA="${DATA:-./data-ollama}"
CONFIG="${CONFIG:-}"            # empty: the engine reports the window (recommended)
TOKENIZER="${TOKENIZER:-}"      # empty: verified against the model's own GGUF, then a Strata pack tokenizer
OLLAMA_MODELS="${OLLAMA_MODELS:-$HOME/.ollama/models}"   # local store: the model's GGUF is read from here
PACKS="${PACKS:-$HOME/Strata-data/packs}"                # candidate pack tokenizers (verified, never assumed)
PROBE_TIMEOUT="${PROBE_TIMEOUT:-3}"
ALLOW_SMALL_WINDOW="${ALLOW_SMALL_WINDOW:-0}"   # 1: let a context < 16384 through (testing only)
MIN_WINDOW=16384                # ctxproxy/engines.py MIN_WINDOW
# Suggested context, shown only when Ollama runs below the minimum. Upstream suggests 32768; 65536 here, measured
# on this station (16 GB of VRAM: a dense model up to ~10 GB and a MoE up to ~23 GB with some RAM offload still
# run well at 65536). It never overrides the engine: the proxy reads the real context from Ollama.
RECOMMENDED_WINDOW=65536
# a number: the python probe does float(), and a non-numeric value would become an
# empty timeout
case "$PROBE_TIMEOUT" in ''|*[!0-9]*) PROBE_TIMEOUT=3 ;; esac

cd "$(dirname "$0")" || exit 1

# ---- helpers -------------------------------------------------------------
venv_has() { [ -x "$1/bin/mnemonic-proxy" ]; }
venv_zstd() { [ -x "$1/bin/python" ] && "$1/bin/python" -c 'import compression.zstd' >/dev/null 2>&1; }

# Is something already listening on $HOST:$PORT? run-strata-proxy.sh listens on 8096 too, on purpose (the agent
# keeps one base URL), and the two engines do not fit in this station's RAM/VRAM together: starting one while the
# other is up is the likely mistake, and it deserves a line instead of a socket traceback.
port_busy()
{
  "$VENV/bin/python" - "$HOST" "$PORT" <<'PY' 2>/dev/null
import socket, sys
host = sys.argv[1]
if host in ("", "0.0.0.0", "::"):
    host = "127.0.0.1"
s = socket.socket()
s.settimeout(1.0)
try:
    print("BUSY" if s.connect_ex((host, int(sys.argv[2]))) == 0 else "FREE")
finally:
    s.close()
PY
}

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

# ---- the model's own tokenizer: read from its GGUF, used to VERIFY a candidate pack --------------
# Prints on the first line: OK / NOBLOB / NOPACKS <dir> / NOMATCH <why> / BAD <why>.
# OK is followed by the tokenizer directory and by the evidence (what matched, line 3).
# The comparison is on the WHOLE vocabulary, the WHOLE merge list and the token types, so "OK" means the
# files are the same tokenizer the engine is running - not merely the same family or the same size.
discover_tokenizer()
{
  "$VENV/bin/python" - "$MODEL" "$OLLAMA_MODELS" "$PACKS" <<'PY' 2>/dev/null
import glob, json, os, struct, sys

model, modelsdir, packs = sys.argv[1], sys.argv[2], sys.argv[3]

# GGUF metadata types -> size in bytes; the integer ones also map to their struct code
FIXED = {0: 1, 1: 1, 2: 2, 3: 2, 4: 4, 5: 4, 6: 4, 7: 1, 10: 8, 11: 8, 12: 8}
INT = {0: "<B", 1: "<b", 2: "<H", 3: "<h", 4: "<I", 5: "<i", 10: "<Q", 11: "<q"}
WANT = {"tokenizer.ggml.tokens": "tokens", "tokenizer.ggml.merges": "merges",
        "tokenizer.ggml.token_type": "types", "tokenizer.ggml.pre": "pre",
        "tokenizer.ggml.model": "model", "tokenizer.ggml.eos_token_id": "eos",
        "tokenizer.ggml.bos_token_id": "bos", "tokenizer.ggml.padding_token_id": "pad"}


def gguf(path):
    """-> the tokenizer keys of a GGUF header (tokens, merges, types, pre, eos, bos, pad), None if not a GGUF.

    Only the metadata section is read (tensors never are): the arrays of strings are the only big ones and they
    are streamed, so a 5 GB blob costs the ~11 MB of its tokenizer, about a quarter of a second."""
    out = {}
    with open(path, "rb", buffering=1 << 20) as f:
        if f.read(4) != b"GGUF":
            return None
        struct.unpack("<I", f.read(4))[0]          # version
        struct.unpack("<Q", f.read(8))[0]          # tensor count
        n_kv, = struct.unpack("<Q", f.read(8))

        def string():
            n, = struct.unpack("<Q", f.read(8))
            return f.read(n)

        def skip(ty):
            if ty in FIXED:
                f.seek(FIXED[ty], 1)
            elif ty == 8:                          # a string: length-prefixed, seek over the bytes
                n, = struct.unpack("<Q", f.read(8))
                f.seek(n, 1)
            elif ty == 9:                          # an array: element type, count, then the elements
                et, = struct.unpack("<I", f.read(4))
                n, = struct.unpack("<Q", f.read(8))
                if et in FIXED:
                    f.seek(FIXED[et] * n, 1)
                elif et == 8:
                    for _ in range(n):
                        nn, = struct.unpack("<Q", f.read(8))
                        f.seek(nn, 1)
                else:
                    raise ValueError("array of type %d" % et)
            else:
                raise ValueError("value type %d" % ty)

        for _ in range(n_kv):
            key = string().decode("utf-8", "replace")
            ty, = struct.unpack("<I", f.read(4))
            what = WANT.get(key)
            if what in ("tokens", "merges"):
                et, = struct.unpack("<I", f.read(4))
                n, = struct.unpack("<Q", f.read(8))
                if et != 8:
                    raise ValueError("%s is not an array of strings" % key)
                out[what] = [string().decode("utf-8", "replace") for _ in range(n)]
            elif what == "types":
                et, = struct.unpack("<I", f.read(4))
                n, = struct.unpack("<Q", f.read(8))
                if et not in INT:
                    raise ValueError("token_type element type %d" % et)
                out[what] = list(struct.unpack("<%d%s" % (n, INT[et][1]), f.read(n * FIXED[et])))
            elif what in ("eos", "bos", "pad"):
                out[what] = struct.unpack(INT[ty], f.read(FIXED[ty]))[0] if ty in INT else None
                if ty not in INT:
                    skip(ty)
            elif what:
                out[what] = string().decode("utf-8", "replace")
            else:
                skip(ty)
    return out


def repo_tag(name):
    """'a/b/c:tag' -> ('a/b/c', 'tag'); a bare name gets Ollama's 'latest'."""
    head, _, last = name.rpartition("/")
    if ":" in last:
        repo, tag = last.rsplit(":", 1)
        return (head + "/" + repo if head else repo), tag
    return name, "latest"


def blob_of(name):
    """-> the GGUF blob of `name` in the local store, or None (remote engine, blob pruned).

    Both layouts are read: `manifests/` (up to Ollama 0.3x) and `manifests-v2/` (0.4x, which stores the same
    JSON under manifests-v2/<registry>/<namespace>/<model>/<tag> and the layer facts under metadata/)."""
    repo, tag = repo_tag(name)
    for root in ("manifests-v2", "manifests"):
        pattern = os.path.join(glob.escape(modelsdir), root, "**", glob.escape(repo), glob.escape(tag))
        for man in sorted(glob.glob(pattern, recursive=True)):
            try:
                with open(man, encoding="utf-8") as fh:
                    layers = json.load(fh).get("layers") or []
            except Exception:
                continue
            for lay in layers:
                if str(lay.get("mediaType", "")).endswith("image.model"):     # not the projector
                    blob = os.path.join(modelsdir, "blobs",
                                        "sha256-" + str(lay.get("digest", "")).split(":")[-1])
                    if os.path.isfile(blob):
                        return blob
    return None


def pack(d, n_tokens=0, n_merges=0):
    """-> a candidate tokenizer directory as lists, {"error": ...} if a file is missing, None if it cannot match.

    The descriptor is read first: its `vocab_size`/`n_merges` skip the big files of a pack that cannot match,
    which is most of them (one vocabulary of 248k tokens is 5.7 MB of JSON)."""
    try:
        with open(os.path.join(d, "tokenizer.json"), encoding="utf-8") as fh:
            desc = json.load(fh)
    except Exception as e:
        return {"error": str(e)}
    if n_tokens and int(desc.get("vocab_size") or 0) not in (0, n_tokens):
        return None
    if n_merges and int(desc.get("n_merges") or 0) not in (0, n_merges):
        return None
    try:
        with open(os.path.join(d, "vocab.json"), encoding="utf-8") as fh:
            vocab = json.load(fh)
        with open(os.path.join(d, "token_type.json"), encoding="utf-8") as fh:
            types = json.load(fh)
        with open(os.path.join(d, "merges.txt"), encoding="utf-8") as fh:
            merges = [m for m in fh.read().split("\n") if m]
    except Exception as e:
        return {"error": str(e)}
    inv = [None] * len(vocab)
    for tok, i in vocab.items():
        inv[int(i)] = tok
    ids = desc.get("special_ids") or {}
    return {"tokens": inv, "merges": merges, "types": types, "pre": desc.get("pre"),
            "eos": ids.get("tokenizer.ggml.eos_token_id"), "bos": ids.get("tokenizer.ggml.bos_token_id"),
            "pad": ids.get("tokenizer.ggml.padding_token_id")}


blob = blob_of(model)
if not blob:
    print("NOBLOB")
    sys.exit(0)
try:
    ref = gguf(blob)
except Exception as e:
    print("BAD %s (%s)" % (blob, e))
    sys.exit(0)
if not ref or "tokens" not in ref:
    print("BAD %s carries no tokenizer" % blob)
    sys.exit(0)
dirs = sorted(glob.glob(os.path.join(glob.escape(packs), "*", "tokenizer")))
if not dirs:
    print("NOPACKS %s" % packs)
    sys.exit(0)
hits, same, errors = [], set(), []
for d in dirs:
    c = pack(d, len(ref["tokens"]), len(ref.get("merges") or ()))
    if c is None:                                        # the descriptor already ruled it out
        continue
    if "error" in c:
        errors.append("%s (%s)" % (d, c["error"]))
        continue
    if (c["tokens"] != ref["tokens"] or c["merges"] != (ref.get("merges") or ())
            or (ref.get("types") and c["types"] != ref["types"])
            or (c["pre"] and ref.get("pre") and c["pre"] != ref["pre"])):
        continue
    if any(ref.get(k) is not None and c[k] is not None and c[k] != ref[k] for k in ("eos", "bos", "pad")):
        continue
    key = (len(c["tokens"]), len(c["merges"]), tuple(c["tokens"][:8]))
    if key not in same:              # two packs with the same files are one answer: iq3_xxs and swift-iq3_xxs
        same.add(key)
        hits.append(d)
if not hits:
    print("NOMATCH the GGUF of %s has %d tokens, %d merges, pre %s; %d pack tokenizer(s) under %s, none equal%s"
          % (model, len(ref["tokens"]), len(ref.get("merges") or []), ref.get("pre") or "-", len(dirs), packs,
             " (" + "; ".join(errors) + ")" if errors else ""))
    sys.exit(0)
print("OK")
print(hits[0])
print("vocab %d tokens, %d merges, %d token types, pre %s - the same lists as the GGUF of %s (blob %s)%s"
      % (len(ref["tokens"]), len(ref.get("merges") or []), len(ref.get("types") or []), ref.get("pre") or "-",
         model, os.path.basename(blob), "; %d packs share it" % len(hits) if len(hits) > 1 else ""))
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


# ---- the port: one proxy at a time ---------------------------------------------
if [ "$(port_busy)" = BUSY ]; then
  echo "[run-ollama-proxy] $HOST:$PORT is already in use: another proxy is probably running (run-strata-proxy.sh?)." >&2
  echo "  The two launchers share 8096 on purpose (the agent keeps one base URL) and run ONE AT A TIME: this" >&2
  echo "  station does not hold a Strata model and an Ollama model in RAM/VRAM together." >&2
  echo "  Stop the other one, or bring this one up on another port: PORT=8098 $0" >&2
  exit 1
fi

# ---- config (optional) ---------------------------------------------------------
if [ -n "$CONFIG" ] && [ ! -f "$CONFIG" ]; then
  echo "config file not found: $CONFIG (omit CONFIG to let the engine report the window)" >&2
  exit 1
fi

# ---- tokenizer: given, or discovered and VERIFIED -------------------------------
# Not a guess: the model's own GGUF (the blob of the loaded model in $OLLAMA_MODELS) is read and a pack
# tokenizer is accepted only when its vocabulary, merges, token types and pre-tokenizer are the same lists.
# Otherwise nothing is passed: an approximate tokenizer of another family under-counts in silence, which is
# exactly the failure the exact count exists to prevent.
if [ -n "$TOKENIZER" ] && [ ! -e "$TOKENIZER" ]; then
  echo "[run-ollama-proxy] WARNING: tokenizer not found: $TOKENIZER" >&2
  echo "  counting will be ESTIMATED (chars/3.5); check the path or unset TOKENIZER." >&2
  TOKENIZER=""
fi
TOK_WHY=""
if [ -z "$TOKENIZER" ]; then
  if [ -n "$MODEL" ]; then
    DISC=$(discover_tokenizer)
    [ -n "$DISC" ] || DISC="the GGUF probe failed (run the python block of discover_tokenizer by hand)"
    case "$DISC" in
      OK*)
        TOKENIZER=$(printf '%s\n' "$DISC" | sed -n '2p')
        echo "[run-ollama-proxy] tokenizer: $TOKENIZER"
        echo "[run-ollama-proxy]   $(printf '%s\n' "$DISC" | sed -n '3p')"
        ;;
      NOBLOB)
        TOK_WHY="the GGUF of $MODEL is not in $OLLAMA_MODELS (a remote Ollama, or a store not readable here)"
        ;;
      NOPACKS*)
        TOK_WHY="no Strata pack under ${DISC#NOPACKS } (PACKS=... points at them)"
        ;;
      NOMATCH*)
        TOK_WHY="${DISC#NOMATCH }"
        ;;
      *)
        TOK_WHY="$DISC"
        ;;
    esac
  else
    TOK_WHY="no model loaded yet: the tokenizer is discovered on the next start"
  fi
fi
if [ -z "$TOKENIZER" ]; then
  echo "[run-ollama-proxy] token counts are ESTIMATED (chars/3.5, +15% slack on generic engines), no verified" >&2
  echo "  tokenizer: $TOK_WHY." >&2
  echo "  Pass TOKENIZER=<tokenizer.json or a Strata pack tokenizer dir> to use one without verification" >&2
  echo "  (needs 'tokenizers'); on a dense vocabulary chars/3.5 fell ~40% short and Ollama cut the prompt." >&2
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

