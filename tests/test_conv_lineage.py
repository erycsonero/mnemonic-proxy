"""The conversation and its segments must survive a change in the tools array (20/11/2026).

Enabling an MCP mid-session took the client from 38 to 49 tools. `chain()` seeds its rolling hash with the tools,
so every hash changed, `find_conv` found nothing, and the proxy logged `new_conversation` with **913 messages**:
the archive, the segments and the masks of that conversation became unreachable and the switch built a segment A
of 329,686 tokens for a 131,072 window. Two keys fix that, and only that - the KV prefix is still the exact
prompt, so masks and saved state are not carried over:

  * the lineage chain (`chain_lineage`), tools-independent, consulted only when the tools-seeded chain fails;
  * the segment cut key (`msg_hash`), so a segment is found even when the tools changed the head.

    python3 -m unittest -v tests.test_conv_lineage
"""
from __future__ import annotations

import os
import sys
import unittest

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

from ctxproxy.core import chain, chain_lineage  # noqa: E402
from tests.test_proxy import TOOLS, Base, history, tool_round  # noqa: E402

EXTRA_TOOL = {"type": "function", "function": {
    "name": "browser_local_open", "description": "open a page in the local browser",
    "parameters": {"type": "object", "properties": {"url": {"type": "string"}}, "required": ["url"]}}}


class LineageBase(Base):
    cfg_over = {"window": 40000, "mask_enabled": False, "tail_max": 12000, "reserve": 2000,
                "default_response": 2000, "slot_save": True, "seal_experimental": True}

    def send_tools(self, msgs, tools=TOOLS):
        st, r, _ = self.proxy.chat({"model": "m", "messages": msgs, "tools": tools, "max_tokens": 1024})
        self.assertEqual(st, 200, r)
        return r

    def switchable(self):
        # est 39,068 of a 40,000 window: the switch fires, A itself still fits under the seal
        return history(10, 12000) + tool_round(10, 8000)


class TestHashes(unittest.TestCase):
    def test_the_lineage_ignores_the_tools_and_the_chain_does_not(self):
        msgs = history(2)
        self.assertEqual(chain_lineage(msgs), chain_lineage([dict(m) for m in msgs]))
        self.assertNotEqual(chain(msgs, TOOLS), chain(msgs, TOOLS + [EXTRA_TOOL]))
        self.assertEqual(chain_lineage(msgs)[-1], chain_lineage(msgs)[-1])


class TestToolsChange(LineageBase):
    def test_a_tools_change_keeps_the_conversation_and_the_segment(self):
        h = self.switchable()
        self.send_tools(h)
        switches = self.events("switch")
        self.assertEqual(len(switches), 1)
        conv = switches[0]["conv"]
        freezes = len(self.events("freeze"))

        h2 = h + [{"role": "user", "content": "continua"}]
        self.send_tools(h2, TOOLS + [EXTRA_TOOL])

        rekey = self.events("conv_rekey")
        self.assertEqual(len(rekey), 1, rekey)
        self.assertEqual(rekey[0]["conv"], conv)
        self.assertGreaterEqual(rekey[0]["known"], 8)
        self.assertRegex(rekey[0]["fp"], r"^[0-9a-f]{16}$")
        self.assertEqual([e for e in self.events("new_conversation") if e["messages"] == len(h2)], [])
        self.assertEqual(self.events("segment_miss"), [])
        self.assertEqual(len(self.events("freeze")), freezes, "the request after the re-key must not switch again")
        last = self.events("request")[-1]
        self.assertLess(last["prompt_tokens"], 20000, "the prompt is the tail plus the new tools, not the history")
        self.assertGreater(last["prompt_tokens"], 5000)


class TestNoFalseLineage(LineageBase):
    def test_the_lineage_does_not_steal_a_different_conversation(self):
        self.send_tools(history(2))
        first = self.events("new_conversation")[0]["conv"]
        other = [{"role": "system", "content": "altro sistema"},
                 {"role": "user", "content": "una richiesta diversa"}]
        self.send_tools(other, TOOLS + [EXTRA_TOOL])
        self.assertFalse(self.events("conv_rekey"))
        convs = [e["conv"] for e in self.events("new_conversation")]
        self.assertIn(first, convs)
        self.assertEqual(len(set(convs)), 2)


class TestRewriteBeforeTheCut(LineageBase):
    def test_a_rewrite_of_an_old_tool_result_keeps_the_segment(self):
        # what the client does on its own: old tool results become "[outdated ...]" (PR #92 measured 14 of them)
        h = self.switchable()
        self.send_tools(h)
        self.assertEqual(len(self.events("switch")), 1)
        freezes = len(self.events("freeze"))

        h2 = [dict(m) for m in h] + [{"role": "user", "content": "continua"}]
        h2[5] = {"role": "tool", "tool_call_id": h[5]["tool_call_id"], "content": "[contenuto non più aggiornato]"}
        self.send_tools(h2)

        branch = self.events("branch")
        self.assertTrue(branch, "a rewritten message is a branch")
        self.assertFalse(branch[0]["head_changed"])
        self.assertEqual(self.events("segment_miss"), [])
        self.assertEqual(len(self.events("freeze")), freezes)
        self.assertLess(self.events("request")[-1]["prompt_tokens"], 20000)

    def test_rewriting_the_first_request_rebuilds(self):
        # the first human message is the task: rewriting it makes the old notes a description of another request
        h = self.switchable()
        self.send_tools(h)
        self.assertEqual(len(self.events("switch")), 1)
        h2 = [dict(m) for m in h] + [{"role": "user", "content": "continua"}]
        h2[1] = {"role": "user", "content": "crea un altro gioco"}
        self.send_tools(h2)
        branch = self.events("branch")
        self.assertTrue(branch)
        self.assertTrue(branch[0]["head_changed"])
        self.assertTrue(self.events("segment_miss"))


if __name__ == "__main__":
    unittest.main()
