#!/bin/sh
# Relatorio da ULTIMA rodada do mnemonic-proxy: considera apenas os eventos posteriores
# ao ultimo "startup" no journal (o arquivo e append-only e guarda todo o historico).
#
#   ./verifica-rodada.sh                     # usa ./data/journal.jsonl
#   ./verifica-rodada.sh /caminho/journal.jsonl
#
J="${1:-./data/journal.jsonl}"
if [ ! -f "$J" ]; then
  echo "journal nao encontrado: $J" >&2
  exit 1
fi
exec python3 - "$J" <<'PY'
import collections
import datetime
import json
import sys

path = sys.argv[1]
rows = []
for line in open(path, encoding="utf-8"):
    try:
        rows.append(json.loads(line))
    except ValueError:
        continue
starts = [e for e in rows if e.get("event") == "startup"]
if not starts:
    sys.exit("nenhum evento 'startup' no journal")
start = starts[-1]
new = [e for e in rows if e.get("ts", 0) >= start["ts"]]
ts = lambda e: datetime.datetime.fromtimestamp(e["ts"]).strftime("%d/%m %H:%M:%S")

print("=" * 78)
print("startup %s  versao %s  window %s  margin %s  template %s"
      % (ts(start), start.get("version"), start.get("window"), start.get("margin"), start.get("template")))
print("eventos na rodada: %d  %s" % (len(new), dict(collections.Counter(e.get("event") for e in new))))
if len(new) <= 1:
    print("\nnenhuma atividade ainda: o proxy subiu e nao recebeu requisicao.")
    sys.exit(0)

print("=" * 78)
req = [e for e in new if e.get("event") == "request"]
if req:
    prompts = [e.get("prompt_tokens") or 0 for e in req]
    print("requisicoes: %d   prompt max %d   finishes %s"
          % (len(req), max(prompts), dict(collections.Counter(e.get("finish") for e in req))))
    print("segmentos usados: %s"
          % dict(collections.Counter(e.get("seg") for e in req)))

print("-" * 78)
stops = [e for e in req if e.get("finish") == "stop"]
print("turnos encerrados sem tool call (finish=stop): %d" % len(stops))
print("   cada um destes e um ponto em que o Cline pode ter parado esperando voce")
for e in stops:
    c = e.get("completion_tokens") or 0
    flag = "   <-- suspeito: resposta curta/vazia" if c < 512 else ""
    print("   %s conv=%s seg=%s prompt=%s completion=%d%s"
          % (ts(e), e.get("conv"), e.get("seg"), e.get("prompt_tokens"), c, flag))

# 0.3.29: uma chamada escrita como TEXTO. `recovered`/`retry` sao turnos salvos; `unread` e a chamada que o cliente
# vai ler como resposta final (o turno perdido medido em 19/11/2026: 1 em 262 requisicoes, 2 h 26 de trabalho).
print("-" * 78)
tf = [e for e in new if e.get("event") in ("tool_call_recovered", "tool_call_retry", "tool_call_unread")]
rec = [e for e in tf if e["event"] == "tool_call_recovered"]
ret = [e for e in tf if e["event"] == "tool_call_retry"]
unr = [e for e in tf if e["event"] == "tool_call_unread"]
print("chamadas escritas como texto: recuperadas %d   retry %d   nao lidas %d%s"
      % (len(rec), len(ret), len(unr),
         "   <-- PROBLEMA: o cliente le isso como resposta final" if unr else " ok"))
for e in rec:
    print("   %s conv=%s %s -> %s (%s)" % (ts(e), e.get("conv"), e.get("was"), e.get("to"), e.get("method")))
for e in ret:
    print("   %s conv=%s retry de %s -> %s   %s ms"
          % (ts(e), e.get("conv"), e.get("name"), e.get("after"), e.get("ms")))
for e in unr:
    print("   %s conv=%s nome(s)=%s motivo=%s declaradas=%s"
          % (ts(e), e.get("conv"), e.get("names"), e.get("reason"), e.get("declared")))

# O orcamento de resposta que o CLIENTE pediu (max_tokens chega no corpo da requisicao; o proxy nao aumenta,
# "Never raise a client's ceiling"). Quando ele colapsa, uma tool call grande e cortada no meio (finish=length).
print("-" * 78)
chk = [e for e in new if e.get("event") == "window_guard" and e.get("action") == "checked"]


def sent_mt(e):
    prev = [c for c in chk if c["ts"] <= e["ts"] + 0.5]
    return prev[-1].get("max_tokens") if prev else None


mt = [sent_mt(e) for e in req]
mt = [m for m in mt if isinstance(m, int)]
if mt:
    print("orcamento de resposta pedido pelo cliente: min %d  max %d  (o proxy nao eleva: min(requested, room))"
          % (min(mt), max(mt)))
    low = [(e, sent_mt(e)) for e in req if isinstance(sent_mt(e), int) and sent_mt(e) < 2048]
    print("requisicoes com menos de 2048 tokens de resposta: %d%s"
          % (len(low), "   <-- risco de tool call cortada" if low else ""))
trunc = [e for e in req if e.get("finish") == "length"]
print("turnos cortados pelo limite de resposta (finish=length): %d%s"
      % (len(trunc), "   <-- PROBLEMA (argumentos truncados)" if trunc else " ok"))
print("   (so requests de cliente: os probes internos de ancora/selo pedem max_tokens=1 e o engine os registra")
print("    como 'length' - nao entram nesta conta)")
for e in trunc:
    print("   %s conv=%s seg=%s prompt=%s maxtok=%s completion=%s"
          % (ts(e), e.get("conv"), e.get("seg"), e.get("prompt_tokens"), sent_mt(e), e.get("completion_tokens")))

print("-" * 78)
notes = [e for e in new if e.get("event") == "notes"]
# A notes request at the window edge is capped on purpose (NOTES_ROOM), so finish=length is fine as long as the
# notes say something: only a note too short to be read is a problem.
SHORT = 1024
bad = [e for e in notes if (e.get("tokens") or 0) < SHORT]
print("handoffs (notes): %d   curtos (<%d tokens): %d %s"
      % (len(notes), SHORT, len(bad), "<-- PROBLEMA" if bad else "ok"))
for e in notes:
    u = e.get("usage") or {}
    mark = "  <-- curto" if (e.get("tokens") or 0) < SHORT else ("  (limitado pelo espaco, ok)"
                                                               if e.get("finish") != "stop" else "")
    print("   %s seg=%s finish=%-6s notas=%s tokens  completion=%s  prompt=%s  status=%s  tentativas=%s%s"
          % (ts(e), e.get("seg"), e.get("finish"), e.get("tokens"),
             u.get("completion_tokens"), u.get("prompt_tokens"), e.get("handoff_status", "-"),
             e.get("attempts", 1), mark))
# 0.3.27+: handoff_status says whether the notes came clean, were rebuilt from reasoning/a call, or fell back
hs = collections.Counter(e.get("handoff_status") for e in notes if e.get("handoff_status"))
if hs:
    print("   handoff_status: %s" % dict(hs))
retries = [e for e in new if e.get("event") == "notes_retry"]
if retries:
    conv = len([e for e in retries if e.get("status_after") == "clean"])
    custo = sum(e.get("ms") or 0 for e in retries)
    print("   notes_retry: %d tentativa(s) extra · viraram clean: %d · custo %.1f s"
          % (len(retries), conv, custo / 1000.0))
    for e in retries:
        print("      %s #%s  %s(%s) -> %s(%s)  tool_choice=%s  %s ms"
              % (ts(e), e.get("attempt"), e.get("status_before"), e.get("tokens_before"),
                 e.get("status_after"), e.get("tokens_after"), e.get("tool_choice") or "-", e.get("ms")))
skip = [e for e in new if e.get("event") == "notes_skipped"]
if skip:
    print("   notes_skipped: %d %s" % (len(skip), [(ts(e), e.get("reason"), e.get("room")) for e in skip]))
# notes_retry_min_tokens (branch feat/notes-retry): a first reply that is already a note is not asked again.
skipr = [e for e in new if e.get("event") == "notes_retry_skipped"]
if skipr:
    print("   notes_retry_skipped: %d %s" % (len(skipr), [(ts(e), e.get("reason"), e.get("tokens"), e.get("floor"))
                                                         for e in skipr]))

print("-" * 78)
masks = [e for e in new if e.get("event") == "mask"]
pieces = collections.Counter()
for e in masks:
    for p in e.get("pieces") or []:
        pieces[p.get("tipo")] += 1
print("mascaramentos: %d rodadas   pecas por tipo: %s" % (len(masks), dict(pieces)))
print("   'argomenti' (o marcador \"...\" nos argumentos): %d %s"
      % (pieces.get("argomenti", 0),
         "<-- mask_tool_args ainda ligado" if pieces.get("argomenti") else "ok (mask_tool_args=false)"))

print("-" * 78)
wg = [e for e in new if e.get("event") == "window_guard"]
acts = collections.Counter(e.get("action") for e in wg)
print("window_guard: %s" % dict(acts))
for e in wg:
    if e.get("action") in ("refused", "clamp", "budget_cap"):
        print("   %s %-10s where=%-8s prompt=%s max_tokens=%s was=%s"
              % (ts(e), e.get("action"), e.get("where"), e.get("prompt"),
                 e.get("max_tokens"), e.get("was")))
guar = collections.Counter(e.get("guarantee") for e in wg if e.get("action") == "checked")
print("   contagem do prompt: %s" % dict(guar))

print("-" * 78)
for kind in ("switch", "seal_error", "notes_error", "upstream_error", "response_clamped",
             "client_disconnect", "strata_state_lost"):
    n = [e for e in new if e.get("event") == kind]
    if n:
        print("%-20s %d" % (kind, len(n)))
        for e in n[-3:]:
            detail = e.get("error") or e.get("reason") or e.get("file") or ""
            print("   %s %s" % (ts(e), str(detail)[:110]))

print("-" * 78)
print("por conversa:")
convs = []
for e in new:
    c = e.get("conv")
    if c and c not in convs:
        convs.append(c)
print("   %-14s %6s %9s %14s %5s %6s %10s %9s %8s %7s"
      % ("conversa", "req", "promptmax", "notas(trunc)", "stops", "masks", "argomenti", "switches", "refused",
         "unread"))
for c in convs:
    rq = [e for e in new if e.get("conv") == c and e.get("event") == "request"]
    nt = [e for e in new if e.get("conv") == c and e.get("event") == "notes"]
    mk = [e for e in new if e.get("conv") == c and e.get("event") == "mask"]
    ar = sum(1 for e in mk for p in (e.get("pieces") or []) if p.get("tipo") == "argomenti")
    sw = sum(1 for e in new if e.get("conv") == c and e.get("event") == "switch")
    rf = sum(1 for e in new if e.get("conv") == c and e.get("event") == "window_guard"
             and e.get("action") == "refused")
    st = sum(1 for e in rq if e.get("finish") == "stop")
    pmax = max([e.get("prompt_tokens") or 0 for e in rq] or [0])
    ur = sum(1 for e in new if e.get("conv") == c and e.get("event") == "tool_call_unread")
    print("   %-14s %6d %9d %14s %5d %6d %10d %9d %8d %7d"
          % (c, len(rq), pmax, "%d (%d)" % (len(nt), sum(1 for e in nt if e.get("finish") != "stop")),
             st, len(mk), ar, sw, rf, ur))
print("=" * 78)
PY
