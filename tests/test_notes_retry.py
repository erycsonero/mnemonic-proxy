"""notesretry - the handoff-notes request asked again when the reply is not clean.

Story (journal, 15/11-16/11, engines 0.1.45 and 0.1.60): in a long session the notes request sometimes comes back
with a handful of tokens and nothing else (`completion_tokens` 5, 9, 10, 25 with empty content - four such events on
the old engine too), and the segment inherits either an empty handoff (before 0.3.27) or the short one rebuilt from
the reasoning. With the engine's prefix cache warm the ask costs a few seconds (383-1398 tokens read of a 108k
prompt, measured), so `notes_retry` asks again before falling back to the recovery.

    python3 -m unittest -v tests.test_notes_retry
"""
from __future__ import annotations

import os
import sys
import unittest

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

from ctxproxy.core import NOTES_MARK_EN  # noqa: E402
from tests.test_proxy import Base, history, tool_round  # noqa: E402

NOTE = "## Goal\nfazer o importador\n## Current state\nnada escrito ainda\n## Open problems\nnenhum"
CALL = {"role": "assistant", "content": "", "tool_calls": [{"id": "call_z", "type": "function",
        "function": {"name": "bash", "arguments": "{\"command\": \"wc -l scripts/import.sh\"}"}}]}


class RetryBase(Base):
    # a mesma configuração de tests.test_proxy.TestSegments: janela pequena e sem máscara, para o switch disparar
    cfg_over = {"window": 40000, "mask_enabled": False, "tail_max": 12000, "reserve": 2000,
                "default_response": 2000, "slot_save": True, "seal_experimental": True}

    def drive_switch(self, replies: list) -> int:
        """Roda a sessão até o primeiro switch; as notas são respondidas com `replies`, uma por tentativa."""
        seen = {"n": 0}

        def policy(body):
            msgs = body.get("messages") or []
            last = msgs[-1].get("content") if msgs else ""
            if isinstance(last, str) and last.startswith(NOTES_MARK_EN):
                msg = replies[min(seen["n"], len(replies) - 1)]
                seen["n"] += 1
                return msg
            return {"role": "assistant", "content": "ok"}

        self.eng.policy = policy
        h = history(1) + [{"role": "assistant", "content": "primo passo fatto"},
                          {"role": "user", "content": "continua"}]
        for k in range(1, 14):
            h += tool_round(k, 12000)
            self.send(h, max_tokens=1000)
            if self.events("switch"):
                return seen["n"]
        self.fail("o switch nao disparou")

    def notes_requests(self) -> list:
        return [r for r in self.eng.requests
                if (r.get("messages") or [{}])[-1].get("content", "").startswith(NOTES_MARK_EN)]


class TestNotesRetry(RetryBase):
    cfg_over = {**RetryBase.cfg_over, "notes_retry": 2}

    def test_a_degenerate_reply_is_asked_again(self):
        n = self.drive_switch([{"role": "assistant", "content": ""},
                               {"role": "assistant", "content": NOTE}])
        self.assertEqual(n, 2)                                  # duas tentativas
        ev = self.events("notes_retry")
        self.assertEqual(len(ev), 1)
        self.assertEqual(ev[0]["attempt"], 2)
        self.assertEqual(ev[0]["status_before"], "fallback")    # resposta de 0 tokens: nada a recuperar
        self.assertEqual(ev[0]["status_after"], "clean")
        self.assertIsNone(ev[0]["tool_choice"])                 # nenhuma chamada: cache quente, sem tool_choice
        nt = self.events("notes")[0]
        self.assertEqual(nt["handoff_status"], "clean")
        self.assertEqual(nt["attempts"], 2)
        # a nota que o segmento B herdou é a da segunda tentativa
        self.assertTrue(any(NOTE in (r["messages"][1].get("content") or "") for r in self.eng.requests
                            if len(r.get("messages") or []) > 1))

    def test_a_call_is_forbidden_only_on_the_last_attempt(self):
        n = self.drive_switch([CALL, {"role": "assistant", "content": ""},
                               {"role": "assistant", "content": NOTE}])
        self.assertEqual(n, 3)
        reqs = self.notes_requests()
        self.assertEqual(len(reqs), 3)
        self.assertNotIn("tool_choice", reqs[0])                # 1a: como sempre (prefixo intacto)
        self.assertNotIn("tool_choice", reqs[1])                # 2a: ainda barata
        self.assertEqual(reqs[2].get("tool_choice"), "none")    # 3a e ultima: proibe a chamada
        ev = self.events("notes_retry")
        self.assertEqual([e["status_after"] for e in ev], ["fallback", "clean"])
        self.assertEqual(ev[-1]["tool_choice"], "none")
        self.assertEqual(self.events("notes")[0]["handoff_status"], "clean")

    def test_the_best_reply_wins(self):
        # 1a devolve raciocinio recuperavel (recovered), 2a vem vazia: fica a primeira, que e melhor
        self.drive_switch([{"role": "assistant", "content": "", "reasoning_content": "estava escrevendo o compose"},
                           {"role": "assistant", "content": ""}])
        nt = self.events("notes")[0]
        self.assertEqual(nt["handoff_status"], "recovered")   # a melhor das tres
        self.assertEqual(nt["attempts"], 3)                   # notes_retry=2 = duas tentativas extras


class TestNotesNoRetry(RetryBase):
    cfg_over = dict(RetryBase.cfg_over)                          # notes_retry = 0: comportamento anterior

    def test_one_attempt_by_default(self):
        n = self.drive_switch([{"role": "assistant", "content": ""},
                               {"role": "assistant", "content": NOTE}])
        self.assertEqual(n, 1)                                  # nao pede de novo
        self.assertFalse(self.events("notes_retry"))
        self.assertEqual(self.events("notes")[0]["attempts"], 1)
        self.assertNotEqual(self.events("notes")[0]["handoff_status"], "clean")


if __name__ == "__main__":
    unittest.main()
