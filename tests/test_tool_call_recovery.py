"""A tool call the model wrote as TEXT, put back where the client can run it (ctxproxy/toolfix.py, Proxy._toolfix).

The payload is the one measured on 19/11/2026 in `data/live/last_request.json` (round of 2 h 26 behind the proxy +
Strata): `<function=edit_file>` where the request declared `editor`, returned as text with finish_reason "stop" —
which the client reads as "task completed", so the task ended with nothing left to run.

    python3 -m unittest -v tests.test_tool_call_recovery
"""
from __future__ import annotations

import json
import os
import sys
import unittest

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
from ctxproxy import toolfix  # noqa: E402
from tests.test_proxy import Base  # noqa: E402

EDIT_FILE = """<tool_call>
<function=edit_file>
<parameter=path>
/home/dredd/Documentos/ORGANIZACOES/z-openldap-125b17/scripts/tests.sh
</parameter>
<parameter=new_text>
ol() { docker exec "$C_OL" "$@" 2>&1; }
</parameter>
<parameter=old_text>
ol() { docker exec "$C_OL" "$@" 2>&1; }

</parameter>
</function>
</tool_call>"""

TOOLS = [{"type": "function", "function": {"name": n, "description": n,
                                          "parameters": {"type": "object", "properties": {}}}}
         for n in ("editor", "run_commands", "read_files")]


def call(name, **args):
    return {"role": "assistant", "content": "",
            "tool_calls": [{"id": "call_ok", "type": "function",
                            "function": {"name": name, "arguments": json.dumps(args)}}]}


def hist(question="patch tests.sh"):
    return [{"role": "system", "content": "You are Cline, an AI coding agent."},
            {"role": "user", "content": "start"},
            {"role": "assistant", "content": "", "tool_calls": [{"id": "c0", "type": "function",
                                                                 "function": {"name": "read_files",
                                                                              "arguments": "{}"}}]},
            {"role": "tool", "tool_call_id": "c0", "content": "1 | ol() { docker exec ... }"},
            {"role": "user", "content": question}]


class _Ask:
    def ask(self, **kw):
        st, r, _ = self.proxy.chat({"model": "m", "messages": hist(), "tools": TOOLS, "max_tokens": 1024, **kw})
        self.assertEqual(st, 200, r)
        return r

    def one_call(self, r):
        msg = r["choices"][0]["message"]
        calls = msg.get("tool_calls") or []
        self.assertEqual(len(calls), 1, msg)
        return calls[0]["function"]["name"], json.loads(calls[0]["function"]["arguments"])


class TestRealPayload(_Ask, Base):
    """The measured block: `edit_file` is a synonym of the declared `editor`, with the same arguments."""

    def policy(self, body):
        return {"role": "assistant", "content": EDIT_FILE}

    def test_becomes_the_call_the_client_declares(self):
        r = self.ask()
        name, args = self.one_call(r)
        self.assertEqual(name, "editor")
        self.assertEqual(args["path"], "/home/dredd/Documentos/ORGANIZACOES/z-openldap-125b17/scripts/tests.sh")
        self.assertIn('docker exec "$C_OL"', args["new_text"])
        self.assertEqual(r["choices"][0]["finish_reason"], "tool_calls")
        self.assertEqual(r["choices"][0]["message"]["content"], "")      # no text left to read as a final answer
        ev = self.events("tool_call_recovered")
        self.assertEqual(len(ev), 1)
        self.assertEqual((ev[0]["was"], ev[0]["to"], ev[0]["method"]), ("edit_file", "editor", "alias"))

    def test_declared_name_is_used_as_written(self):
        text = EDIT_FILE.replace("<function=edit_file>", "<function=editor>")
        self.proxy.cfg.tool_aliases = {"edit_file": "run_commands"}      # the alias must not touch a declared name
        self.eng.policy = lambda body: {"role": "assistant", "content": text}
        name, _ = self.one_call(self.ask())
        self.assertEqual(name, "editor")
        self.assertEqual(self.events("tool_call_recovered")[-1]["method"], "declared")


    def test_two_blocks_in_one_turn_both_become_calls(self):
        two = EDIT_FILE + "\n" + EDIT_FILE.replace("tests.sh", "docker-compose.yml")
        self.eng.policy = lambda body: {"role": "assistant", "content": two}
        r = self.ask()
        msg = r["choices"][0]["message"]
        self.assertEqual([c["function"]["name"] for c in msg["tool_calls"]], ["editor", "editor"])
        self.assertEqual(len({c["id"] for c in msg["tool_calls"]}), 2)          # distinct ids, like any batch
        self.assertEqual(msg["content"], "")
        self.assertEqual(self.events("tool_call_recovered")[-1]["calls"], 2)


class TestUnknownName(_Ask, Base):
    """A name the client does not declare: one more ask, and a real call wins over the text."""

    UNKNOWN = EDIT_FILE.replace("edit_file", "execute_gdscript")

    def policy(self, body):
        last = body["messages"][-1]
        if str(last.get("content", "")).startswith("[context manager"):
            return call("run_commands", commands=["bash -n tests.sh"])
        return {"role": "assistant", "content": self.UNKNOWN}

    def test_retry_answers_with_a_real_call(self):
        n0 = len(self.eng.requests)
        r = self.ask()
        self.assertEqual(len(self.eng.requests) - n0, 2)                 # the answer + one more ask
        name, args = self.one_call(r)
        self.assertEqual((name, args), ("run_commands", {"commands": ["bash -n tests.sh"]}))
        ev = self.events("tool_call_retry")
        self.assertEqual((ev[0]["name"], ev[0]["after"]), ("execute_gdscript", "call"))

    def test_the_nudge_names_the_declared_tools(self):
        self.ask()
        nudge = self.eng.requests[-1]["messages"][-1]["content"]
        self.assertIn("execute_gdscript", nudge)
        self.assertIn("editor", nudge)


class TestStillUnread(_Ask, Base):
    """The retry did not help: the text is handed over unchanged (never worse than before), named in the journal."""

    UNKNOWN = EDIT_FILE.replace("edit_file", "execute_gdscript")

    def policy(self, body):
        return {"role": "assistant", "content": self.UNKNOWN}

    def test_text_is_kept_and_named(self):
        r = self.ask()
        self.assertEqual(r["choices"][0]["finish_reason"], "stop")
        self.assertIsNone(r["choices"][0]["message"].get("tool_calls"))
        self.assertEqual(r["choices"][0]["message"]["content"], self.UNKNOWN)
        ev = self.events("tool_call_unread")
        self.assertEqual(len(ev), 1)
        self.assertEqual((ev[0]["names"], ev[0]["reason"], ev[0]["retried"]),
                         (["execute_gdscript"], "undeclared", True))


class TestNotACall(_Ask, Base):
    """What must never be touched: prose with an example, a turn cut by the limit, and the switch off."""

    def test_fenced_example_is_documentation(self):
        doc = "To call it write:\n```\n" + EDIT_FILE + "\n```\n"
        self.proxy.policy = lambda body: {"role": "assistant", "content": doc}
        self.eng.policy = lambda body: {"role": "assistant", "content": doc}
        r = self.ask()
        self.assertIsNone(r["choices"][0]["message"].get("tool_calls"))
        self.assertEqual(r["choices"][0]["message"]["content"], doc)
        self.assertEqual(self.events("tool_call_recovered"), [])

    def test_a_truncated_turn_is_not_a_declaration_problem(self):
        # finish_reason "length": the arguments are cut, so repairing would execute half a call. Never touched.
        class P:
            conv, lang = "c1", "en"
        resp = {"choices": [{"message": {"role": "assistant", "content": EDIT_FILE}, "finish_reason": "length"}]}
        out = self.proxy._toolfix(P(), [], {}, resp, None, None, TOOLS)
        self.assertIs(out, resp)
        self.assertIsNone(out["choices"][0]["message"].get("tool_calls"))
        self.assertEqual(self.events("tool_call_recovered"), [])

    def test_plain_prose_is_left_alone(self):
        self.eng.policy = lambda body: {"role": "assistant", "content": "Done: tests.sh now has the cfg() helper."}
        r = self.ask()
        self.assertEqual(r["choices"][0]["message"]["content"], "Done: tests.sh now has the cfg() helper.")
        self.assertEqual(self.events("tool_call_unread"), [])


class TestSwitchedOff(_Ask, Base):
    cfg_over = {"tool_call_recovery": False}

    def policy(self, body):
        return {"role": "assistant", "content": EDIT_FILE}

    def test_nothing_happens(self):
        r = self.ask()
        self.assertIsNone(r["choices"][0]["message"].get("tool_calls"))
        self.assertEqual(r["choices"][0]["message"]["content"], EDIT_FILE)
        self.assertEqual(self.events("tool_call_recovered"), [])


class TestAliasFromConfig(_Ask, Base):
    cfg_over = {"tool_aliases": {"edit_file": "run_commands"}}

    def policy(self, body):
        return {"role": "assistant", "content": EDIT_FILE}

    def test_the_config_table_wins_over_the_default(self):
        name, args = self.one_call(self.ask())
        self.assertEqual(name, "run_commands")
        self.assertEqual(args["path"], "/home/dredd/Documentos/ORGANIZACOES/z-openldap-125b17/scripts/tests.sh")


class TestStream(_Ask, Base):
    """In streaming the block is held (a delta already sent cannot be taken back) and the call is emitted instead."""

    def policy(self, body):
        return {"role": "assistant", "content": EDIT_FILE}

    def test_client_never_reads_the_call_as_text(self):
        chunks = []
        st, r, _ = self.proxy.chat({"model": "m", "messages": hist(), "tools": TOOLS, "max_tokens": 1024,
                                    "stream": True}, emit=lambda c: chunks.append(c) if c else None)
        self.assertEqual(st, 200)
        text = "".join((c["choices"][0]["delta"].get("content") or "") for c in chunks if c and c.get("choices"))
        self.assertNotIn("<tool_call>", text)
        self.assertNotIn("edit_file", text)
        calls = [tc for c in chunks if c and c.get("choices")
                 for tc in (c["choices"][0]["delta"].get("tool_calls") or [])]
        self.assertEqual(len(calls), 1)
        self.assertEqual(calls[0]["function"]["name"], "editor")
        fin = [c for c in chunks if c and c.get("choices") and c["choices"][0].get("finish_reason")]
        self.assertEqual(fin[-1]["choices"][0]["finish_reason"], "tool_calls")
        self.assertEqual(len(self.events("tool_call_recovered")), 1)


class TestParsing(unittest.TestCase):
    """The three XML forms and the guards, without a proxy."""

    def test_forms(self):
        eq = toolfix.find_call("<tool_call>\n<function=bash>\n<parameter=cmd>\nls\n</parameter>\n</function>\n"
                               "</tool_call>")
        self.assertEqual((eq["name"], eq["arguments"]), ("bash", {"cmd": "ls"}))
        inv = toolfix.find_call('<invoke name="editor"><parameter name="path">a.py</parameter></invoke>')
        self.assertEqual((inv["name"], inv["arguments"]), ("editor", {"path": "a.py"}))
        bare = toolfix.find_call("<function=editor>\n<parameter=path>\na.py\n</parameter>\n</function>")
        self.assertEqual((bare["name"], bare["arguments"]), ("editor", {"path": "a.py"}))

    def test_prose_only_and_empty(self):
        for text in ("", "ok", "I will edit <tool_call> soon", "<tool_call> no name </tool_call>"):
            self.assertIsNone(toolfix.find_call(text), text)

    def test_declared_names_and_resolve(self):
        tools = [{"type": "function", "function": {"name": "editor"}}, {"name": "run_commands"}]
        self.assertEqual(toolfix.declared_names(tools), {"editor", "run_commands"})
        self.assertEqual(toolfix.resolve("editor", {"editor"}), "editor")
        self.assertEqual(toolfix.resolve("edit_file", {"editor"}), "editor")
        self.assertEqual(toolfix.resolve("EDIT_FILE", {"editor"}), "editor")
        self.assertIsNone(toolfix.resolve("bash", {"editor"}))        # different signature: never guessed
        self.assertEqual(toolfix.resolve("bash", {"run_commands"}, {"bash": "run_commands"}), "run_commands")

    def test_hold_heuristic(self):
        self.assertTrue(toolfix.looks_like_call_start("<tool_c"))
        self.assertTrue(toolfix.looks_like_call_start("  \n<function="))
        self.assertFalse(toolfix.looks_like_call_start("Let me check"))
        self.assertFalse(toolfix.looks_like_call_start("<div>"))

