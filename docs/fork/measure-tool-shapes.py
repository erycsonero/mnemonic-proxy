#!/usr/bin/env python3
"""As formas das tool calls e as recusas do cliente, no corpus Cline -> Strata.

    python3 measure-tool-shapes.py [--sessions DIR]

Fonte: o histórico do próprio Cline (`~/.cline/data/sessions/*/ *.messages.json`), que guarda a chamada como o
CLIENTE a recebeu — é o que o parser do Strata entregou, sem o proxy no meio (o arquivo do proxy guarda a chamada
já parseada por ele, então não serve para medir o que o Strata escreveu).

Só entram as sessões que falaram com um modelo servido nesta máquina pelo Strata (`qwen3.8-flash-next-iq3_xxs`,
`swift-1.5-iq3_xxs`); cline-pass, gpt-4o e ollama ficam de fora.

Recusa = o resultado da ferramenta é exatamente `{"error":"✖ Invalid input"}`. Não use "contém a frase": ela
também aparece na SAÍDA de comandos (um grep no código do Cline, um diff nosso) e inflou uma contagem em
2026-12-10 (469 em vez de 388).

Medido 2026-12-10 (~/.cline, 2026-10-31..12-10): 132 sessões, 12.627 chamadas `run_commands`; 368 envelopes —
235 objeto, 129 texto plano, 2 lista, 2 outro — e **nenhum** com texto JSON dentro. 388 recusas reais em 39
sessões: 224 objeto, 129 texto plano, 31 sem envelope (`{"commands": null}`), 2 lista, 2 outro.
"""
import argparse
import ast
import collections
import glob
import json
import os

STRATA_MODELS = {"qwen3.8-flash-next-iq3_xxs", "swift-1.5-iq3_xxs"}
REFUSAL = '{"error":"✖ Invalid input"}'


def blocks(message):
    """Cline guarda o conteúdo como o repr de uma lista de blocos."""
    content = message.get("content")
    if isinstance(content, list):
        return content
    if isinstance(content, str):
        try:
            out = ast.literal_eval(content)
            return out if isinstance(out, list) else []
        except (ValueError, SyntaxError):
            return []
    return []


def shape(args):
    if not isinstance(args, dict) or "arguments" not in args:
        return "no envelope"
    inner = args["arguments"]
    if isinstance(inner, dict):
        return "envelope: object"
    if isinstance(inner, list):
        return "envelope: list"
    if isinstance(inner, str):
        try:
            parsed = json.loads(inner)
        except ValueError:
            return "envelope: plain text"
        return "envelope: JSON text (%s)" % type(parsed).__name__
    return "envelope: other"


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--sessions", default="~/.cline/data/sessions")
    a = ap.parse_args()

    sessions = calls = 0
    shapes, refused = collections.Counter(), collections.Counter()
    sessions_with_refusal = set()
    for path in sorted(glob.glob(os.path.expanduser(a.sessions) + "/*/*.messages.json")):
        try:
            doc = json.load(open(path, encoding="utf-8", errors="replace"))
        except (OSError, ValueError):
            continue
        messages = doc.get("messages") or []
        models = {(m.get("modelInfo") or {}).get("id") for m in messages} & STRATA_MODELS
        if not models:
            continue
        sessions += 1
        pending = {}
        for message in messages:
            for block in blocks(message):
                if not isinstance(block, dict):
                    continue
                if block.get("type") == "tool_use":
                    pending[block.get("id")] = (block.get("name"), block.get("input"))
                    if block.get("name") == "run_commands":
                        calls += 1
                        shapes[shape(block.get("input"))] += 1
                elif block.get("type") == "tool_result":
                    text = block.get("content")
                    text = text if isinstance(text, str) else json.dumps(text)
                    if text.strip() != REFUSAL:      # exactly the client's refusal, not the phrase anywhere
                        continue
                    name, args = pending.get(block.get("tool_use_id"), (None, None))
                    if name == "run_commands":
                        refused[shape(args)] += 1
                        sessions_with_refusal.add(path.rsplit("/", 2)[-2])

    print("sessões Strata: %d | run_commands: %d" % (sessions, calls))
    print("formas:")
    for name, n in shapes.most_common():
        print("   %-26s %d" % (name, n))
    print("recusas reais: %d em %d sessões" % (sum(refused.values()), len(sessions_with_refusal)))
    for name, n in refused.most_common():
        print("   %-26s %d" % (name, n))


if __name__ == "__main__":
    main()
