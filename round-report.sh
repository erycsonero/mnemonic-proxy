#!/bin/sh
# Round report for mnemonic-proxy, from the journal (append-only).
#
#   ./round-report.sh                    # last round (events after the last "startup")
#   ./round-report.sh path.jsonl         # another journal
#   ./round-report.sh --all              # every round, one line each (compare versions)
#   ./round-report.sh --live             # + the real last request (data/live/last_request.json)
#   ./round-report.sh --no-color         # no colors (NO_COLOR is honoured too)
#
# Read-only: opens the journal and prints. It writes nothing and never calls the proxy.
#
# The "premise" section measures what the proxy exists for: keeping the history
# outside the window and bringing it back when the model asks (recall) or when the
# proxy thinks it will need it (auto_recall). There are the recall hit rate,
# the overlap, and how many tokens of context already went through the session.
#
# --live does not print the prompt (it holds secrets): labels only, the
# injection/receipt counts, the engine cache and whether the question target
# was in the prompt the model actually saw.
J=""
MODE="last"
COLOR=0
LIVE=0
for a in "$@"; do
  case "$a" in
    --all)      MODE="all" ;;
    --live)     LIVE=1 ;;
    --no-color) COLOR=0 ;;
    -*)         echo "unknown option: $a" >&2; exit 2 ;;
    *)          J="$a" ;;
  esac
done
J="${J:-./data/journal.jsonl}"
if [ ! -f "$J" ]; then
  echo "journal not found: $J" >&2
  exit 1
fi
[ -t 1 ] && [ -z "${NO_COLOR:-}" ] && COLOR=1
exec python3 - "$J" "$MODE" "$COLOR" "$LIVE" <<'PY'
import collections
import datetime
import json
import os
import re
import sqlite3
import sys

path, mode, color = sys.argv[1], sys.argv[2], sys.argv[3] == "1"
want_live = len(sys.argv) > 4 and sys.argv[4] == "1"

rows = []
for line in open(path, encoding="utf-8"):
    try:
        rows.append(json.loads(line))
    except ValueError:
        continue
if not rows:
    sys.exit("empty journal: %s" % path)

C = {"g": "\033[32m", "y": "\033[33m", "r": "\033[31m", "c": "\033[36m",
     "b": "\033[1m", "d": "\033[2m", "0": "\033[0m"}


def c(t, k):
    return (C[k] + str(t) + C["0"]) if color else str(t)


W = 80


def rule(ch="-"):
    print(ch * W)


def title(t):
    print()
    print(c(t.upper(), "b"))
    rule("=")


def sub(t):
    print()
    print(c(t, "c"))
    rule("-")


def kv(k, v, w=24):
    print("  %-*s %s" % (w, k, v))


def pct(a, b):
    return "n/a" if not b else "%.1f%%" % (100.0 * a / b)


def avg(xs):
    return (sum(xs) / len(xs)) if xs else 0.0


def med(xs):
    xs = sorted(x for x in xs if x is not None)
    if not xs:
        return 0.0
    m = len(xs) // 2
    return xs[m] if len(xs) % 2 else (xs[m - 1] + xs[m]) / 2.0


def dur(sec):
    sec = int(sec)
    h, r = divmod(sec, 3600)
    m, s = divmod(r, 60)
    return "%dh%02dm" % (h, m) if h else "%dm%02ds" % (m, s)


def ts(e):
    return datetime.datetime.fromtimestamp(e["ts"]).strftime("%d/%m %H:%M:%S")


def hm(e):
    return datetime.datetime.fromtimestamp(e["ts"]).strftime("%H:%M:%S")


def num(d, k):
    return int(d.get(k) or 0)


def ev(rs, name):
    return [r for r in rs if r.get("event") == name]


def rounds(all_rows):
    """[(startup, [round events])]"""
    idx = [i for i, r in enumerate(all_rows) if r.get("event") == "startup"]
    out = []
    for k, i in enumerate(idx):
        end = idx[k + 1] if k + 1 < len(idx) else len(all_rows)
        out.append((all_rows[i], all_rows[i:end]))
    return out


def counting_of(rs):
    """Counting mode of the round: ex | est | cN | mix | - (no tool_heads)."""
    cnts = collections.Counter(str(h.get("counting")) for h in ev(rs, "tool_heads") if h.get("counting"))
    if not cnts:
        return "-"
    if all(k.startswith("exact") for k in cnts):
        return "ex"
    if len(cnts) == 1:
        k = list(cnts)[0]
        if k == "estimated":
            return "est"
        if k.startswith("chars/"):
            return "c" + k.split("/", 1)[1]
        return k[:5]
    return "mix"


STOP = set("""a o e de da do das dos em no na nos nas um uma uns umas para por com sem que se
como qual quais era eram foi ser seu sua dele dela isso isto aquilo voce pode diga dizer
the an and or of to in on for with without this that these those what which who how why
from your you it is are was were be been do does did say tell me my""".split())


def _is_literal(x):
    """Valor que da para procurar literalmente: hash/hex, numero longo, caminho."""
    if re.fullmatch(r"[0-9a-fA-F]{12,}", x):
        return True
    if re.fullmatch(r"\d{5,}", x):
        return True
    return "/" in x and len(x) >= 8


def alvos(text):
    """(literals, terms with a digit, long terms) — in this order of specificity."""
    toks = [x.strip(".,:;") for x in re.findall(r"[0-9A-Za-z_.:/-]{3,}", (text or "").lower())]
    lit, dig, rar = [], [], []
    for x in toks:
        if x in STOP:
            continue
        if _is_literal(x):
            lit.append(x)
        elif len(x) >= 5 and re.search(r"\d", x):
            dig.append(x)
        elif len(x) >= 5:
            rar.append(x)
    lit = list(dict.fromkeys(lit))[:3]
    dig = list(dict.fromkeys(dig))[:3]
    rar = sorted({x for x in rar}, key=len, reverse=True)[:3]
    return lit, dig, rar


def archive_path(journal):
    p = os.path.join(os.path.dirname(os.path.abspath(journal)), "archive.sqlite")
    return p if os.path.exists(p) else None


def archive_contents(apath, rids):
    """Content of the pieces by rid. Read-only (mode=ro); {} on failure."""
    if not apath or not rids:
        return {}
    try:
        db = sqlite3.connect("file:%s?mode=ro" % apath, uri=True)
        q = "SELECT rid, content FROM archive WHERE rid IN (%s)" % ",".join("?" * len(rids))
        out = {r: (c or "") for r, c in db.execute(q, list(rids))}
        db.close()
        return out
    except Exception:
        return {}


def target_hits(sweep, apath):
    """-> (target, k, n, lit_ok, lit_n, terms). Target = most specific term with a hit."""
    text = sweep.get("last_user") or ""
    if not text:
        args = sweep.get("args") or ""
        try:
            text = (json.loads(args) or {}).get("query") or ""
        except ValueError:
            text = ""
    lit, dig, rar = alvos(text)
    ordem = lit + dig + rar
    pieces = [p.get("rid") for p in (sweep.get("pieces") or []) if p.get("rid")]
    if not pieces:
        return None, 0, 0, 0, len(lit), ordem
    cont = archive_contents(apath, pieces)
    matched = {}
    for p in (sweep.get("pieces") or []):
        for m in (p.get("matched") or []):
            matched[m] = matched.get(m, 0) + 1

    def hits(termo):
        if cont:
            return sum(1 for c in cont.values() if termo in c.lower())
        return matched.get(termo, 0)

    alvo, k = (ordem[0] if ordem else None), 0
    for termo in ordem:
        n = hits(termo)
        if n:
            alvo, k = termo, n
            break
    lit_ok = sum(1 for termo in lit if hits(termo))
    return alvo, k, len(pieces), lit_ok, len(lit), ordem
LIVE_SKIP = ("[context manager:", "<system-reminder>", "<recap>", "<job>", "<user>")


def live_dump_path(journal):
    return os.path.join(os.path.dirname(os.path.abspath(journal)), "live", "last_request.json")


def _text_of(m):
    c = m.get("content")
    if isinstance(c, list):
        return " ".join(x.get("text") or "" for x in c if isinstance(x, dict))
    return c if isinstance(c, str) else ""


def last_real_user(msgs):
    """Last user message that is neither a proxy injection nor a client reminder."""
    for m in reversed(msgs):
        if m.get("role") != "user":
            continue
        t = _text_of(m).lstrip()
        if not t or t.startswith(LIVE_SKIP):
            continue
        return _text_of(m)
    return ""


def _perm(p):
    try:
        import stat as _st
        m = _st.S_IMODE(os.stat(p).st_mode)
    except OSError:
        return "?"
    return "".join(ch if m & bit else "-" for ch, bit in
                   (("r", 0o400), ("w", 0o200), ("x", 0o100), ("r", 0o040), ("w", 0o020),
                    ("x", 0o010), ("r", 0o004), ("w", 0o002), ("x", 0o001)))


def show_live(journal, convs, req=None, counting=None):
    p = live_dump_path(journal)
    sub("7. LIVE — the last request the model actually saw")
    if not os.path.exists(p):
        kv("file", "absent (live_dump off or no request yet)")
        kv("", p)
        return
    try:
        d = json.load(open(p, encoding="utf-8"))
    except (ValueError, OSError) as e:
        kv("file", "unreadable: %s" % e)
        return
    msgs = d.get("messages") or []
    blob = json.dumps(msgs, ensure_ascii=False)
    low = blob.lower()
    inj = sum(1 for m in msgs if "[context manager:" in _text_of(m).lower())
    receipts = low.count("ctx-archive")
    roles = collections.Counter(m.get("role") for m in msgs)
    size = os.path.getsize(p)
    human = ("%d B" % size) if size < 1024 else ("%s KB" % format(size // 1024, ","))
    kv("file", "%s  (%s, %s)" % (p, human,
       datetime.datetime.fromtimestamp(os.path.getmtime(p)).strftime("%d/%m %H:%M")))
    same = d.get("conv") in convs
    kv("conversation", "%s  seg %s round %s  %s" %
       (d.get("conv"), d.get("seg"), d.get("round"),
        c("matches the round", "g") if same else c("NOT from this round", "y")))
    kv("messages", "%d  (system %d · user %d · assistant %d · tool %d)" %
       (len(msgs), roles.get("system", 0), roles.get("user", 0),
        roles.get("assistant", 0), roles.get("tool", 0)))
    pt = num(d, "prompt_tokens")
    kv("prompt", "%s tokens  ·  virtual %s  ·  max_out %s" %
       (format(pt, ","), format(num(d, "virtual_tokens"), ","), format(num(d, "max_tokens"), ",")))
    r = d.get("response") or {}
    kv("answer", "finish=%s  ·  completion %s  ·  tool_calls %s" %
       (r.get("finish_reason"), format(num(r, "completion_tokens"), ","),
        len(r.get("tool_calls") or [])))
    if pt:
        kv("cache in the engine", "cached %s (%s)  ·  prompt_read %s" %
           (format(num(r, "cached_tokens"), ","), pct(num(r, "cached_tokens"), pt),
            format(num(r, "prompt_read"), ",")))
    # --- calibration: what the proxy estimated x what the engine counted x the journal
    est = num(d, "est_tokens") or pt
    real = num(r, "prompt_tokens") or pt
    if real:
        err = 100.0 * (est - real) / real
        modo = ("  ·  tokenizer %s" % counting) if counting else ""
        estado = "ok" if abs(err) <= 0.5 else ("atencao" if abs(err) <= 2 else "PROBLEMA")
        kv("estimativa x engine", "est %s  vs  real %s  →  %+.2f%%  (%s)%s" %
           (format(est, ","), format(real, ","), err, estado, modo))
    if req:
        ult = req[-1]
        difs = []
        for label, a, b in (("prompt", pt, num(ult, "prompt_tokens")),
                            ("cached/reused", num(r, "cached_tokens"), num(ult, "reused")),
                            ("prompt_read", num(r, "prompt_read"), num(ult, "prompt_read"))):
            if a and b and a != b:
                difs.append("%s %s≠%s" % (label, format(a, ","), format(b, ",")))
        if difs:
            kv("journal x dump", c("divergencia: " + " · ".join(difs), "y"))
        else:
            kv("journal x dump", c("match (prompt, cache and prompt_read)", "g"))
    kv("proxy injections", "%d \"[context manager: ...]\" messages" % inj)
    kv("receipts in the prompt", "%d  (⟪ctx-archive⟫)" % receipts)
    q = last_real_user(msgs)
    if q:
        lit, dig, rar = alvos(q)
        ordem = lit + dig + rar
        if ordem:
            alvo = ordem[0]
            n = low.count(alvo.lower())
            kv("question target", '"%s" → %d occurrence(s) in the prompt  %s' %
               (alvo, n, c("the model saw it", "g") if n else c("NOT in the prompt", "y")))
        kv("question", (q.strip().splitlines() or [""])[0][:70])
    perm = _perm(p)
    if perm[3:6] != "---" or perm[6:9] != "---":
        kv("WARNING (privacy)", "permissions %s — the prompt holds secrets; use chmod 600" % perm)
    else:
        kv("permissions", "%s  (ok)" % perm)



ROUNDS = rounds(rows)
if not ROUNDS:
    sys.exit("no 'startup' event in the journal: nothing to report")
# requests per conversation in the WHOLE journal (not only this round): long vs disposable session
CONV_REQS = collections.Counter(r.get("conv") for r in rows if r.get("event") == "request")

# ---------------------------------------------------------------- --all
if mode == "all":
    print()
    print(c("MNEMONIC-PROXY  ·  ALL ROUNDS IN THE JOURNAL", "b"))
    rule("=")
    kv("journal", path)
    kv("rounds", "%d  (%s .. %s)" % (len(ROUNDS), ts(ROUNDS[0][0]), ts(ROUNDS[-1][0])))
    print()
    hdr = ("%-12s %-7s %8s %5s %5s %6s %9s %7s %6s %5s %5s %-5s" %
           ("start", "version", "dur", "reqs", "conv", "unread", "notes c/r/f",
            "refused", "clamp", "stops", "rcl", "cnt"))
    print(c(hdr, "b"))
    rule("-")
    aprox = []
    for st, rs in ROUNDS:
        req = ev(rs, "request")
        if not req:
            continue
        span = req[-1]["ts"] - req[0]["ts"]
        convs = {r.get("conv") for r in req if r.get("conv")}
        notes = [n.get("handoff_status") for n in ev(rs, "notes")]
        unread = len(ev(rs, "tool_call_unread"))
        refused = len([w for w in ev(rs, "window_guard") if w.get("action") == "refused"])
        clamp = len(ev(rs, "response_clamped"))
        stops = len([r for r in req if r.get("finish") == "stop"])
        rec = len(ev(rs, "recall"))
        hit = len([u for u in ev(rs, "recall_use") if u.get("results")])
        cnt = counting_of(rs)
        pior_aprox = None
        if cnt not in ("ex", "-"):
            errs_ = [abs(100.0 * (e - p) / p) for e, p in
                     ((num(x, "est_tokens"), num(x, "prompt_tokens")) for x in req) if e and p]
            pior_aprox = max(errs_) if errs_ else None
            aprox.append((st, cnt, pior_aprox))
        mark = ""
        if unread:
            mark = c("  <-- unread", "r")
        elif refused or len([x for x in notes if x == "fallback"]):
            mark = c("  <-- warning", "y")
        print("%-12s %-7s %8s %5d %5d %6d %9s %7d %6d %5d %5d %-5s%s" % (
            datetime.datetime.fromtimestamp(st["ts"]).strftime("%d/%m %H:%M"),
            str(st.get("version")), dur(span),
            len(req), len(convs), unread,
            "%d/%d/%d" % (notes.count("clean"), notes.count("recovered"), notes.count("fallback")),
            refused, clamp, stops, rec,
            cnt if cnt == "ex" else c(cnt, "y"), mark))
    rule("-")
    print("  rcl = explicit recalls · notes c/r/f = clean/recovered/fallback")
    print("  dur = activity (first..last request) · unread/refused/fallback are the alerts.")
    print("  cnt = counting mode: ex = exact tokenizer · est = estimated · cN = chars/N")
    if aprox:
        piores = [a[2] for a in aprox if a[2] is not None]
        extra = ("  ·  worst est x engine error: %.1f%%" % max(piores)) if piores else ""
        print("  " + c("%d round(s) with an approximate count; the first: %s (%s)%s" %
                       (len(aprox), ts(aprox[0][0]), aprox[0][1], extra), "y"))
    seminfo = len([1 for st, rs in ROUNDS
                   if ev(rs, "request") and not [h for h in ev(rs, "tool_heads") if h.get("counting")]])
    if seminfo:
        print("  %d round(s) without tool_heads (cnt = -): counting unknown" % seminfo)
    trans, prev = [], None
    for st, rs in ROUNDS:
        if not ev(rs, "request"):
            continue
        k = counting_of(rs)
        if prev and k != prev:
            trans.append((st, prev, k))
        prev = k
    if trans:
        print("  counting transitions:")
        for st, a, b in trans:
            print("    %s  %s -> %s%s" % (ts(st), a, b,
                                         "   (back to exact)" if b == "ex" else ""))
    if not aprox and not seminfo:
        print("  exact counting in every round of the journal")
    print()
    sys.exit(0)

# -------------------------------------------------------------- last round
start, R = ROUNDS[-1]
req = ev(R, "request")
if len(R) <= 1 or not req:
    print()
    print(c("MNEMONIC-PROXY  ·  EMPTY ROUND", "b"))
    rule("=")
    kv("startup", "%s  version %s" % (ts(start), start.get("version")))
    kv("events", len(R))
    print("\nno request since the last startup: the proxy came up and was not used.")
    print()
    sys.exit(0)

fin = collections.Counter(r.get("finish") for r in req)
convs = sorted({r.get("conv") for r in req if r.get("conv")})
per_conv_all = CONV_REQS
segs = sorted({r.get("seg") for r in req if r.get("seg") is not None})
prompts = [num(r, "prompt_tokens") for r in req]
pmax = max(prompts or [0])
win = num(start, "window") or 0
elapsed = R[-1]["ts"] - start["ts"]

# recall / the premise
rec = ev(R, "recall")
use = ev(R, "recall_use")
hit = [u for u in use if u.get("results")]
miss = [u for u in use if not u.get("results")]
ovl = [num(u, "overlap") for u in hit]
tok_rec = sum(num(r, "tokens") for r in rec)
auto = ev(R, "auto_recall")
auto_inj = [a for a in auto if num(a, "injected")]
tok_auto = sum(num(a, "tokens") for a in auto_inj)
dropped = ev(R, "recall_dropped")
masks = ev(R, "mask")
saved = sum(num(m, "tokens_saved") for m in masks)
masked = sum(num(m, "tokens_masked") for m in masks)
hist = saved + pmax

# ------------------------------------------------------------------- header
print()
print(c("MNEMONIC-PROXY  ·  ROUND REPORT", "b"))
rule("=")
kv("startup", "%s   version %s   template %s" %
   (ts(start), start.get("version"), start.get("template")))
kv("duration", "%s   (%s .. %s)" % (dur(elapsed), hm(start), hm(R[-1])))
kv("window", "%s tokens  ·  margin %s  ·  image %s" %
   (format(win, ","), start.get("margin"), start.get("image_tokens")))
kv("requests", "%d  ·  conversations %d  ·  segments %s" %
   (len(req), len(convs), ("0..%d" % segs[-1]) if segs else "-"))
kv("events", "%d  ·  kinds %d" % (len(R), len({r.get("event") for r in R})))
if win:
    kv("prompt", "max %s (%s of the window)  ·  min %s" %
       (format(pmax, ","), pct(pmax, win), format(min(prompts), ",")))

# ---------------------------------------------------------- 1. the premise
sub("1. THE PREMISE — how much context went through the session")
virts = [num(r, "virtual_tokens") for r in req if r.get("virtual_tokens") is not None]
if virts:
    kv("virtual window", "%s tokens of history  ·  %.1fx the model window" %
       (format(max(virts), ","), (max(virts) / float(win)) if win else 0))
    kv("  in the last request", "%s tokens  (prompt %s + %s outside the window)" %
       (format(virts[-1], ","), format(prompts[-1], ","),
        format(max(0, virts[-1] - prompts[-1]), ",")))
reus = [num(r, "reused") for r in req if r.get("reused") is not None]
if reus:
    kv("cache reused", "%s tokens  ·  average %s per request (%s of the prompt)" %
       (format(sum(reus), ","), format(int(avg(reus)), ","),
        pct(avg(reus), avg(prompts))))
kv("history loaded", "~%s tokens  (masked %s + prompt max %s)" %
   (format(hist, ","), format(saved, ","), format(pmax, ",")))
if win:
    kv("  expansion (round)", "%.1fx the model window (%s)" %
       (hist / float(win), format(win, ",")))
if rec or use:
    kv("explicit recall", "%d calls  ·  %d with a result (%s)" %
       (len(rec), len(hit), pct(len(hit), len(rec) or len(use))))
    if hit:
        kv("", "average overlap %.1f  ·  max %d  ·  %s tokens returned (%s of the prompt max)" %
           (avg(ovl), max(ovl), format(tok_rec, ","), pct(tok_rec, pmax)))
    if miss:
        kv("empty recall", "%d (%s of the calls)  ·  dropped for room: %d" %
           (len(miss), pct(len(miss), len(rec) or len(use)), len(dropped)))
    elif dropped:
        kv("recall dropped", "%d (no room to inject)" % len(dropped))
    longas = {k_ for k_, v_ in per_conv_all.items() if v_ > 20}
    ul = [u for u in use if u.get("conv") in longas]
    uc = [u for u in use if u.get("conv") not in longas]
    if ul or uc:
        hl = len([u for u in ul if u.get("results")])
        hc = len([u for u in uc if u.get("results")])
        kv("recall long (>20 reqs)", "%d/%d with a result (%s)" % (hl, len(ul), pct(hl, len(ul))))
        kv("recall short", "%d/%d with a result (%s)" % (hc, len(uc), pct(hc, len(uc))))
else:
    kv("explicit recall", "no call in this round")
if auto:
    kv("auto_recall", "%d sweeps  ·  %d injected  ·  %s tokens" %
       (len(auto), len(auto_inj), format(tok_auto, ",")))
    if auto_inj:
        kv("", "average %.0f tokens per injection  ·  %s of the prompt max" %
           (tok_auto / float(len(auto_inj)), pct(tok_auto, pmax)))
        apath = archive_path(path)
        achou = valor = 0
        for sw in auto_inj[-5:]:
            alvo, k, n, lit_ok, lit_n, termos = target_hits(sw, apath)
            if alvo and k:
                achou += 1
            if lit_n and lit_ok:
                valor += 1
            lit = ("value %d/%d" % (lit_ok, lit_n)) if lit_n else "no value"
            origem = "system" if (sw.get("last_user") or "").startswith("<") else "user"
            kv("  %s %s" % (hm(sw), origem), "target %-14s %d/%d pieces  ·  %s  ·  %s tok" %
               (('"%s"' % alvo) if alvo else "-", k, n, lit, format(num(sw, "tokens"), ",")))
            if termos:
                kv("", "terms: %s" % ", ".join(termos[:6]))
        kv("  summary", "%d/%d sweeps with the target present  ·  %s" %
           (achou, len(auto_inj[-5:]),
            ("literal value in %d/%d" % (valor, len([s for s in auto_inj[-5:] if (s.get("pieces") or [])])))
            if apath else "no archive.sqlite (check by terms only)"))
if masks:
    kv("masks", "%d rounds  ·  %s tokens out of the prompt (average %s)" %
       (len(masks), format(saved, ","), format(int(saved / len(masks)), ",")))
    pieces = collections.Counter()
    for m in masks:
        for p in (m.get("pieces") or []):
            pieces[p.get("tipo")] += 1
    if pieces:
        argom = pieces.get("argomenti", 0)
        kv("masked pieces", "  ".join("%s=%d" % (k, v) for k, v in pieces.most_common()),
           )
        if argom:
            kv("WARNING", c("mask_tool_args still on (%d 'argomenti' pieces)" % argom, "y"))

# ------------------------------------------------------- 2. compaction
sub("2. COMPACTION AND SEGMENTS")
if masks:
    reuse = len(ev(R, "mask_reuse"))
    first = masks[0]
    kv("mask (first)", "%s -> %s tokens  (%d pieces)" %
       (format(num(first, "est_before"), ","), format(num(first, "est_after"), ","),
        num(first, "count")))
    kv("mask (reuse)", "%d rounds reused the prefix" % reuse)
anch_s, anch_r, anch_k = ev(R, "anchor_save"), ev(R, "anchor_restore"), ev(R, "anchor_skip")
if anch_s or anch_r or anch_k:
    kv("anchors", "save %d  ·  restore %d  ·  skip %d" %
       (len(anch_s), len(anch_r), len(anch_k)))
    if anch_r:
        ms = [num(a, "ms") for a in anch_r if a.get("ms")]
        if ms:
            kv("", "average restore %.1f s  ·  max %.1f s" % (avg(ms) / 1000.0, max(ms) / 1000.0))
    if anch_k:
        est = [num(a, "est_tokens") for a in anch_k]
        kv("", "skips (below anchor_min_tokens): %s tokens" %
           ", ".join(format(x, ",") for x in est[:4]))
notes = ev(R, "notes")
if notes:
    stt = collections.Counter(x.get("handoff_status") for x in notes)
    toks = [num(x, "tokens") for x in notes]
    kv("handoffs", "%d  ·  clean %d / recovered %d / fallback %d" %
       (len(notes), stt.get("clean", 0), stt.get("recovered", 0), stt.get("fallback", 0)))
    kv("", "notes per handoff: median %s  ·  min %s  ·  max %s tokens" %
       (format(int(med(toks)), ","), format(min(toks), ","), format(max(toks), ",")))
    for x in notes[:6]:
        kv("", "%s  seg=%s  %-9s %s tokens" %
           (hm(x), x.get("seg"), x.get("handoff_status"),
            format(num(x, "tokens"), ",")))
retr = ev(R, "notes_retry")
if retr:
    ok = len([x for x in retr if x.get("status_after") == "clean"])
    kv("notes_retry", "%d extra attempts  ·  turned clean: %d  ·  cost %.1f s" %
       (len(retr), ok, sum(num(x, "ms") for x in retr) / 1000.0))
skipn = ev(R, "notes_skipped") + ev(R, "notes_retry_skipped")
if skipn:
    kv("notes_skipped", "%d  ·  %s" % (len(skipn),
       ", ".join(str(x.get("reason")) for x in skipn[:4])))
for name, label in (("seal", "seal"), ("switch", "switch"), ("save", "save"), ("freeze", "freeze")):
    xs = ev(R, name)
    if xs:
        ms = [num(x, "ms") for x in xs if x.get("ms")]
        extra = ("  ·  average %.1f s" % (avg(ms) / 1000.0)) if ms else ""
        kv(label, "%d%s" % (len(xs), extra))

# ------------------------------------------------ 3. turns and limits
sub("3. TURNS, WINDOW AND LIMITS")
kv("finishes", "  ".join("%s=%d" % (k, v) for k, v in fin.most_common()))
heads = ev(R, "tool_heads")
if heads:
    h = max(heads, key=lambda x: num(x, "head_tokens"))
    kv("header (largest)", "%s tokens  ·  defs %s  ·  system %s  ·  %s tools" %
       (format(num(h, "head_tokens"), ","), format(num(h, "defs_tokens"), ","),
        format(num(h, "system_tokens"), ","), h.get("tools")))
cal_modes = collections.Counter(str(x.get("counting")) for x in heads if x.get("counting"))
if cal_modes:
    exato = all(k.startswith("exact") for k in cal_modes)
    kv("token counting", "  ".join("%s (%d)" % (k, v) for k, v in cal_modes.most_common()) +
       ("   calibrated estimate" if exato else c("   APPROXIMATE ESTIMATE", "y")))
# round 0 only: in later rounds `est_tokens` is not recomputed (it stays round 0's) and
# comparing it with the real round-1 prompt invents an error that does not exist (live 09/12/2026: -2.77%)
cal_pairs = [(num(r, "est_tokens"), num(r, "prompt_tokens")) for r in req
             if num(r, "est_tokens") and num(r, "prompt_tokens") and r.get("round") in (0, None)]
if cal_pairs:
    cal_errs = [100.0 * (e - p) / p for e, p in cal_pairs]
    cal_pior = max(cal_errs, key=abs)
    ruins = len([x for x in cal_errs if abs(x) > 2])
    estado = "ok" if abs(cal_pior) <= 0.5 else ("attention" if abs(cal_pior) <= 2 else "PROBLEM")
    kv("calibration (round)", "est x engine: mean %+.2f%%  ·  worst %+.2f%%  ·  |error|>2%% in %d/%d  (%s)" %
       (avg(cal_errs), cal_pior, ruins, len(cal_errs), estado))
per_conv = collections.Counter(r.get("conv") for r in req)   # conversations OF THIS round (section 5 table)
stops = [r for r in req if r.get("finish") == "stop"]
curtos = [r for r in stops if num(r, "completion_tokens") < 512]
em_curta = [r for r in stops if CONV_REQS.get(r.get("conv"), 0) <= 2]
kv("stops", "%d  ·  with <512 tokens: %d  ·  in conversations of <=2 reqs: %d" %
   (len(stops), len(curtos), len(em_curta)))
for r in curtos[:5]:
    kv("", "%s  %-18s completion=%s" %
       (hm(r), (r.get("conv") or "")[-18:], num(r, "completion_tokens")))
if len(curtos) > 5:
    kv("", "... and %d more short stops" % (len(curtos) - 5))
trunc = [r for r in req if r.get("finish") == "length"]
kv("finish=length", c("%d  (truncation)" % len(trunc), "r") if trunc
   else c("0  (no truncation)", "g"))
wg = ev(R, "window_guard")
act = collections.Counter(w.get("action") for w in wg)
if wg:
    kv("window_guard", "checked %d  ·  refused %d  ·  budget_cap %d" %
       (act.get("checked", 0), act.get("refused", 0), act.get("budget_cap", 0)))
    caps = [w for w in wg if w.get("action") == "budget_cap"]
    if caps:
        was = [num(x, "was") for x in caps]
        now = [num(x, "max_tokens") for x in caps]
        kv("budget_cap", "%s  ·  max_tokens %s..%s (was %s..%s)" %
           (caps[0].get("where") or "-", format(min(now), ","), format(max(now), ","),
            format(min(was), ","), format(max(was), ",")))
    ref = [w for w in wg if w.get("action") == "refused"]
    for w in ref[-3:]:
        kv("", "%s  where=%s  prompt=%s" % (hm(w), w.get("where"), w.get("prompt")))
clamp = ev(R, "response_clamped")
if clamp:
    rq = [num(x, "requested") for x in clamp]
    mx = [num(x, "max_tokens") for x in clamp]
    rat = [m / float(r) for r, m in zip(rq, mx) if r]
    apert = [x for x in rat if x < 0.6]
    kv("clamp", "%d  ·  requested %s..%s  →  granted %s..%s" %
       (len(clamp), format(min(rq), ","), format(max(rq), ","),
        format(min(mx), ","), format(max(mx), ",")))
    kv("", "median squeeze %.2f  ·  below 60%% of the request: %d (%s)" %
       (med(rat), len(apert), pct(len(apert), len(rat))))

# ---------------------------------------------- 4. tool calls and failures
sub("4. TOOL CALLS AND FAILURES")
unread = ev(R, "tool_call_unread")
if unread:
    reasons = collections.Counter(u.get("reason") for u in unread)
    kv("unread", "%d  ·  %s" % (len(unread), "  ".join("%s=%d" % kv_ for kv_ in reasons.most_common())))
    for u in unread[-4:]:
        decl = u.get("declared")
        kv("", "%s  %s  %s  declared=%s" %
           (hm(u), str(u.get("names"))[:34], u.get("reason"), decl))
else:
    kv("unread", c("0  (no call lost)", "g"))
recov, retry = ev(R, "tool_call_recovered"), ev(R, "tool_call_retry")
if recov or retry:
    kv("rebuilt", "recovered %d  ·  retry %d" % (len(recov), len(retry)))
disc = ev(R, "client_disconnect")
if disc:
    ms = [num(d, "ms") for d in disc]
    kv("disconnects", "%d  ·  longest %s  ·  short (<1s): %d" %
       (len(disc), ("%.1f s" % (max(ms) / 1000.0)) if ms else "-",
        len([x for x in ms if x < 1000])))
lost = ev(R, "strata_state_lost")
if lost:
    kv("state_lost", "  ".join("%s %s (%s tokens)" %
                               (hm(x), x.get("reason"), format(num(x, "tokens"), ","))
                               for x in lost[:3]))
reread = ev(R, "reread")
if reread:
    paths = collections.Counter(str(x.get("path")).split("/")[-1] for x in reread)
    kv("reread", "%d  ·  %s" % (len(reread), ", ".join("%s(%d)" % p for p in paths.most_common(4))))
errs = collections.Counter()
for name in ("upstream_error", "seal_error", "notes_error", "autosave_error",
             "autorestore_error", "edit_failed"):
    k = len(ev(R, name))
    if k:
        errs[name] = k
kv("errors", "  ".join("%s=%d" % e for e in errs.most_common()) if errs
   else c("0", "g"))
branch = ev(R, "branch")
if branch:
    kv("branch", "%d  ·  last: known=%s messages=%s" %
       (len(branch), branch[-1].get("known"), branch[-1].get("messages")))

# --------------------------------------------------- 5. by conversation
sub("5. BY CONVERSATION  (ordered by requests)")
hdr = "%-19s %5s %4s %8s %6s %6s %9s %5s %5s %7s"
print(c(hdr % ("conversation", "req", "seg", "pr.max", "notes", "clamp", "recall", "mask", "stop", "dur"), "b"))
rule("-")
linhas = sorted(per_conv.items(), key=lambda x: -x[1])
for conv, total in linhas[:12]:
    rs = [r for r in R if r.get("conv") == conv]
    rq = [r for r in rs if r.get("event") == "request"]
    if not rq:
        continue
    sg = len({r.get("seg") for r in rq if r.get("seg") is not None})
    nt = len([r for r in rs if r.get("event") == "notes"])
    cl = len([r for r in rs if r.get("event") == "response_clamped"])
    rc = len([r for r in rs if r.get("event") == "recall_use" and r.get("results")])
    rt = len([r for r in rs if r.get("event") == "recall"])
    mk = len([r for r in rs if r.get("event") == "mask"])
    st = len([r for r in rq if r.get("finish") == "stop"])
    d = dur(rq[-1]["ts"] - rq[0]["ts"])
    print("%-19s %5d %4d %8s %6d %6d %9s %5d %5d %7s" %
          (conv[-19:], total, sg, format(max(num(x, "prompt_tokens") for x in rq), ","),
           nt, cl, "%d/%d" % (rc, rt) if rt else "-", mk, st, d))
if len(linhas) > 12:
    resto = linhas[12:]
    print("%-19s %5d   (%d conversations with <=%d reqs each)" %
          ("others %d" % len(resto), sum(t for _, t in resto), len(resto),
           max(t for _, t in resto)))

# ------------------------------------------------------- 6. traffic light
sub("6. TRAFFIC LIGHT")
problemas = []
avisos = []


def flag(label, value, state, detail=""):
    icon = {"ok": c(" OK ", "g"), "warn": c("ATENCAO", "y"),
            "bad": c("PROBLEMA", "r"), "info": c("  -  ", "d")}[state]
    print(("  [%s] %-24s %-32s %s" % (icon, label, value, detail)).rstrip())
    if state == "bad":
        problemas.append(label)
    elif state == "warn":
        avisos.append(label)


u = len(unread)
ur = 100.0 * u / len(req)
flag("lost calls", "%d  (%.3f%% of %d reqs)" % (u, ur, len(req)),
     "ok" if u == 0 else ("warn" if ur <= 0.5 else "bad"),
     "" if u == 0 else "text delivered to the client unchanged")
flag("truncation (length)", str(len(trunc)), "ok" if not trunc else "bad")
nb = len([x for x in notes if x.get("handoff_status") == "fallback"]) if notes else 0
flag("handoff fallback", str(nb), "ok" if nb == 0 else "bad",
     "%d handoffs in the round" % len(notes) if notes else "")
nr = len([x for x in notes if x.get("handoff_status") == "recovered"]) if notes else 0
if notes:
    flag("handoff recovered", str(nr), "info", "rebuilt by the proxy (normal)")
flag("refused window", str(act.get("refused", 0)) if wg else "0",
     "ok" if (not wg or act.get("refused", 0) == 0) else "warn")
if cal_pairs:
    est_ = "ok" if abs(cal_pior) <= 0.5 else ("warn" if abs(cal_pior) <= 2 else "bad")
    flag("counter calibration", "%+.2f%% (worst of %d reqs)" % (cal_pior, len(cal_errs)), est_,
         "counting: %s" % ", ".join(cal_modes.keys()) if cal_modes else "")
if cal_modes and not all(k.startswith("exact") for k in cal_modes):
    flag("tokenizer", "no exact counting (%s)" % ", ".join(cal_modes.keys()), "warn",
         "check the tokenizer path in the launcher")
if clamp:
    a = len([x for x in rat if x < 0.6])
    pa = 100.0 * a / len(rat)
    flag("tight clamp", "%d of %d  (%.1f%%)" % (a, len(rat), pa),
         "ok" if a == 0 else ("warn" if pa <= 5 else "bad"),
         "median squeeze %.2f" % med(rat))
if reread:
    pr = 100.0 * len(reread) / len(req)
    # minimum sample: 6 rereads in 7 requests is not "85% a problem", it is a short round
    estado_rr = ("info" if len(reread) < 10 else
                 ("ok" if pr <= 2 else ("warn" if pr <= 5 else "bad")))
    flag("file re-read", "%d  (%.2f%%)" % (len(reread), pr), estado_rr,
         "small sample (fewer than 10)" if len(reread) < 10 else "")
if disc:
    flag("disconnects", "%d" % len(disc), "info",
         "maior %s" % (("%.1f s" % (max(ms) / 1000.0)) if ms else "-"))
if lost:
    flag("engine state lost", "%d" % len(lost), "info",
         str(lost[-1].get("reason")))
rule("-")
if problemas:
    print("  " + c("VERDICT: %d problem(s) — %s" % (len(problemas), ", ".join(problemas)), "r"))
elif avisos:
    print("  " + c("VERDICT: usable round, with %d warning(s)" % len(avisos), "y"))
else:
    print("  " + c("VERDICT: round without problems", "g"))

if want_live:
    show_live(path, convs, req, (heads[-1].get("counting") if heads else None))
print()
PY

