"""notes_source: the largest prefix of A that leaves the handoff notes their room.

The cut used to be found by re-counting the whole prompt once per dropped group (O(n^2)): on 20/11/2026 a
915-message A (329,686 tokens) spent ~255 s of a 356 s handoff in that loop, and the client timed out and
re-sent the request while it was still running. The binary search must return the *same* prefix; this module
pins the equivalence against the old loop on a 900-message history, the boundary invariants, and the cost
(~log2(n) counts instead of one per group).

    python3 -m unittest -v tests.test_notes_source
"""
from __future__ import annotations

import math
import os
import sys
import unittest

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

from ctxproxy import window  # noqa: E402
from ctxproxy.core import Config, Journal, TokenCounter  # noqa: E402

INSTR = {"role": "user", "content": "[strata-context: handoff notes request]"}


class FakeMgr:
    """The counter the window tests use: characters / 3.5, cheap and deterministic."""

    def __init__(self):
        self.tc = TokenCounter(3.5)

    def piece_tokens(self, t):
        return self.tc.raw(t)

    def estimate(self, msgs, tools):
        return sum(self.tc.count(m.get("content") or "") for m in msgs), []


def guard(window_tokens: int, margin: int = 10) -> "window.WindowGuard":
    return window.WindowGuard(Config.from_dict({"window": window_tokens, "window_margin": margin}),
                              FakeMgr(), Journal(None))


def reference(g, phys, tools, instr, kw, min_tokens):
    """The pre-change loop, kept as the oracle: pop groups until the prompt leaves min_tokens free."""
    msgs = list(phys)
    while msgs and g.room(g.count(msgs + [instr], tools, kw)) < min_tokens:
        m = msgs.pop()
        while m.get("role") == "tool" and msgs:
            m = msgs.pop()
            if m.get("role") != "tool":
                break
    return msgs


def history(n_messages: int, body: int = 60) -> list:
    """A client history shaped like a coding session: user, then rounds of call/result/text/user."""
    msgs = [{"role": "system", "content": "s" * body},
            {"role": "user", "content": "start " + "u" * body}]
    k = 0
    while len(msgs) < n_messages:
        k += 1
        msgs.append({"role": "assistant", "content": "", "tool_calls": [
            {"id": "c%d" % k, "type": "function",
             "function": {"name": "run_commands", "arguments": "{\"cmd\":\"ls %d\"}" % k}}]})
        msgs.append({"role": "tool", "tool_call_id": "c%d" % k, "content": "r" * body})
        msgs.append({"role": "assistant", "content": "done %d " % k + "a" * body})
        msgs.append({"role": "user", "content": "next %d " % k + "u" * body})
    return msgs[:n_messages]



class TestSanity(unittest.TestCase):
    def test_no_guard_returns_the_frozen_prompt(self):
        phys = history(10)
        self.assertEqual(window.notes_source(None, phys, None, INSTR, {}, 500), phys)
        g = guard(4000)
        g.cfg.window_guard = False
        self.assertEqual(window.notes_source(g, phys, None, INSTR, {}, 500), phys)

    def test_everything_fits_keeps_the_frozen_prompt(self):
        phys = history(20)
        self.assertEqual(window.notes_source(guard(100000), phys, None, INSTR, {}, 500), phys)

    def test_nothing_fits_returns_empty(self):
        # the instruction alone already breaks the budget: the caller does not ask (notes_skipped)
        self.assertEqual(window.notes_source(guard(1000), history(20), None, INSTR, {}, 10 ** 6), [])


class TestEquivalence(unittest.TestCase):
    def check(self, phys, window_tokens, min_tokens):
        g = guard(window_tokens)
        got = window.notes_source(g, phys, None, INSTR, {}, min_tokens)
        want = reference(g, phys, None, INSTR, {}, min_tokens)
        self.assertEqual(got, want, "window=%d min=%d kept %d vs %d"
                         % (window_tokens, min_tokens, len(got), len(want)))
        return got

    def test_same_prefix_on_a_900_message_history(self):
        phys = history(900)
        # (12600) trims by a handful of messages, (10000) trims by ~250, (20000) keeps everything:
        for window_tokens, min_tokens in ((12600, 1000), (12000, 1000), (10000, 800), (20000, 2000)):
            got = self.check(phys, window_tokens, min_tokens)
            self.assertEqual(got, phys[:len(got)])                     # a prefix of A, cache preserved
            g = guard(window_tokens)
            self.assertGreaterEqual(g.room(g.count(got + [INSTR], None)), min_tokens)
        self.assertLess(len(self.check(phys, 10000, 800)), len(phys), "the fixture must actually trim")
        self.assertEqual(len(self.check(phys, 20000, 2000)), len(phys), "and this one must not")

    def test_boundaries_with_every_ending(self):
        base = history(40)
        call = {"role": "assistant", "content": "", "tool_calls": [
            {"id": "cz", "type": "function", "function": {"name": "read_files", "arguments": "{}"}}]}
        endings = [base,
                   base + [call, {"role": "tool", "tool_call_id": "cz", "content": "r" * 200}],  # ends on a result
                   base + [call],                                                             # unanswered call
                   base + [{"role": "user", "content": "last " + "u" * 200}]]                 # ends on a user
        for phys in endings:
            for window_tokens, min_tokens in ((6000, 500), (9000, 800), (30000, 900)):
                got = self.check(phys, window_tokens, min_tokens)
                if len(got) < len(phys):
                    self.assertEqual(got, phys[:len(got)])
                    self.assertNotEqual(phys[len(got)].get("role"), "tool")   # never an orphan result
                    self.assertFalse(got[-1].get("tool_calls"))              # never an unanswered call


class TestCost(unittest.TestCase):
    def test_a_900_message_trim_costs_log2_counts_not_one_per_group(self):
        phys = history(900)
        g = guard(12000)
        calls = {"n": 0}
        real = g.count

        def counted(*a, **k):
            calls["n"] += 1
            return real(*a, **k)

        g.count = counted
        out = window.notes_source(g, phys, None, INSTR, {}, 1000)
        self.assertLess(len(out), len(phys), "the fixture must actually trim")
        bound = 2 * math.ceil(math.log2(len(phys))) + 4
        self.assertLessEqual(calls["n"], bound, "counts: %d, bound %d" % (calls["n"], bound))
        # the old loop needed one count per dropped group (~%d here)
        self.assertGreater(len(phys) - len(out), bound * 4)


if __name__ == "__main__":
    unittest.main()
