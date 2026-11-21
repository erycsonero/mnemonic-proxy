"""One handoff at a time per conversation (0.3.34, D3).

20/11/2026: three overlapping requests of the same conversation ran three complete handoffs (4-6 min each) and saved
the same slot three times. `Proxy.lock` only protects saved-state maintenance, and `prepare`/`_switch` had no
per-conversation serialisation at all. `switch_wait_s` puts a latch around the handoff (not around the whole
`prepare`: the generation belongs to the client's turn):

* the request that finds the latch taken waits up to `switch_wait_s` seconds and then applies the segment the other
  one created, notes included (journal `switch_joined`) - one handoff, not two;
* on timeout it journals `switch_concurrent` and switches anyway: the client may give up first, so the wait is
  explicit and configurable;
* conversations do not block each other (one lock per conversation);
* 0 (the default) takes no lock at all: exactly the behaviour before this key, no new journal line.

    python3 -m unittest -v tests.test_switch_latch
"""
from __future__ import annotations

import os
import sys
import threading
import time
import unittest

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

from tests.test_proxy import Base, TOOLS, history, tool_round  # noqa: E402

NOTE = ("## Goal\nkeep the file\n## Current state\nf0.txt written\n")


def big_history(first: str = "crea il gioco snake", system: str | None = None):
    """The capacity test's normal case: est 39,346, which is one switch over a 40k window with a 1024 answer."""
    h = history(10, 12000, first) + tool_round(10, 8000)
    if system is not None:
        # find_conv keys on ANY shared hash, and the system message is shared by every history: a task that must be
        # its own conversation needs its own system prompt, not just a different first user message.
        h[0] = dict(h[0], content=system)
    return h


class LatchBase(Base):
    # the same arithmetic as test_switch_capacity's normal case: est 39,346 over a 40k window, so one switch
    cfg_over = {"window": 40000, "mask_enabled": False, "tail_max": 12000, "reserve": 2000,
                "default_response": 2000, "switch_wait_s": 5.0, "prompt_language": "en"}

    def setUp(self):
        self.first_notes = threading.Event()    # the first handoff-notes request is in flight
        self.release_notes = threading.Event()   # ...and may answer
        self.notes_seen = 0
        self._notes_mu = threading.Lock()
        self._threads = []
        self.policy = self._policy
        super().setUp()

    def tearDown(self):
        self.release_notes.set()
        for t in self._threads:
            t.join(20)
        super().tearDown()

    def _policy(self, body):
        """The first handoff-notes request waits for the test; any other answers at once. Everything else is `ok`."""
        msgs = body.get("messages") or []
        last = (msgs[-1] or {}).get("content") if msgs else ""
        if isinstance(last, str) and "Write the handoff notes" in last:
            with self._notes_mu:
                self.notes_seen += 1
                n = self.notes_seen
            self.first_notes.set()
            if n == 1:
                self.release_notes.wait(15)
            return {"role": "assistant", "content": NOTE}
        return {"role": "assistant", "content": "ok"}

    def wait_notes(self, n: int, timeout: float = 10.0) -> bool:
        limit = time.time() + timeout
        while time.time() < limit:
            with self._notes_mu:
                if self.notes_seen >= n:
                    return True
            time.sleep(0.01)
        return False

    def watch_latch(self):
        """An Event set when a *second* caller asks for a conversation's latch (it is already held). That is the
        moment the request has long passed the `seg` computation and is about to wait, which is what the test needs
        to know before letting the first one finish: releasing earlier would let the second one find the new segment
        while building its prompt and it would never need the latch at all."""
        orig = self.proxy.mgr._switch_lock
        second = threading.Event()

        def hooked(conv):
            lk = orig(conv)
            if lk.locked():
                second.set()
            return lk

        self.proxy.mgr._switch_lock = hooked
        return second

    def prepare_in_thread(self, msgs):
        """`mgr.prepare` is where the concurrency is real: in streaming it runs in its own thread (`_prepare`), and
        when the client goes away the request thread releases Proxy.lock while that prepare keeps going ("prepare
        finisce comunque da solo"). Two prepares of the same conversation is exactly the 20/11/2026 shape."""
        out = {}

        def run():
            try:
                out["prepared"] = self.proxy.mgr.prepare({"messages": msgs, "tools": TOOLS, "max_tokens": 1024},
                                                         upstream=self.proxy.up)
            except BaseException as e:  # noqa: BLE001 - the assertion below reports it
                out["error"] = e

        t = threading.Thread(target=run, daemon=True)
        t.start()
        self._threads.append(t)
        return out

    def finish(self, out1, out2):
        for out in (out1, out2):
            self.assertNotIn("error", out, out.get("error"))
            self.assertIn("prepared", out)


class TestJoined(LatchBase):
    def test_the_second_request_joins_the_handoff_instead_of_paying_another(self):
        h = big_history()
        o1 = self.prepare_in_thread(h)
        self.assertTrue(self.first_notes.wait(15), "the first request never asked for the notes")
        second = self.watch_latch()
        o2 = self.prepare_in_thread(h)            # same conversation, arrives while the notes are in flight
        self.assertTrue(second.wait(10), "the second prepare never reached the latch")
        self.release_notes.set()
        for t in self._threads:
            t.join(20)
        self.finish(o1, o2)
        self.assertEqual(o1["prepared"].seg, 1)
        self.assertEqual(o2["prepared"].seg, 1, "the second prepare applied the segment it joined")
        self.assertEqual(len(self.events("switch")), 1, "one handoff, not two")
        joined = self.events("switch_joined")
        self.assertEqual(len(joined), 1, joined)
        self.assertEqual(joined[0]["seg"], 1)
        self.assertFalse(self.events("switch_concurrent"))
        with self._notes_mu:
            self.assertEqual(self.notes_seen, 1, "the notes were asked once")


class TestConversationsDoNotBlock(LatchBase):
    def test_another_conversation_takes_its_own_latch(self):
        o1 = self.prepare_in_thread(big_history("build the snake game"))
        self.assertTrue(self.first_notes.wait(15))
        o2 = self.prepare_in_thread(big_history("write the release notes", "you are the release-notes agent"))
        # not blocked by the first conversation's latch: its own handoff reaches the engine while the first waits
        self.assertTrue(self.wait_notes(2, 10), "the second conversation waited for the first one")
        self.release_notes.set()
        for t in self._threads:
            t.join(20)
        self.finish(o1, o2)
        self.assertEqual(len(self.events("switch")), 2)
        self.assertFalse(self.events("switch_joined"))
        self.assertFalse(self.events("switch_concurrent"))
        with self._notes_mu:
            self.assertEqual(self.notes_seen, 2)


class TestTimeout(LatchBase):
    cfg_over = {**LatchBase.cfg_over, "switch_wait_s": 0.2}

    def test_on_timeout_the_request_switches_anyway(self):
        h = big_history()
        o1 = self.prepare_in_thread(h)
        self.assertTrue(self.first_notes.wait(15))
        o2 = self.prepare_in_thread(h)
        # 0.2 s later the second request gives up on the latch and pays its own handoff (notes not blocked now)
        self.assertTrue(self.wait_notes(2, 10), "the timeout did not release the second request")
        self.release_notes.set()
        for t in self._threads:
            t.join(20)
        self.finish(o1, o2)
        conc = self.events("switch_concurrent")
        self.assertEqual(len(conc), 1, conc)
        self.assertEqual(conc[0]["waited"], 0.2)
        self.assertEqual(len(self.events("switch")), 2)
        self.assertFalse(self.events("switch_joined"))


class TestOffByDefault(LatchBase):
    cfg_over = {**LatchBase.cfg_over, "switch_wait_s": 0}

    def test_zero_takes_no_lock_and_writes_no_new_event(self):
        h = big_history()
        o1 = self.prepare_in_thread(h)
        self.assertTrue(self.first_notes.wait(15))
        o2 = self.prepare_in_thread(h)
        self.assertTrue(self.wait_notes(2, 10), "with switch_wait_s 0 nothing may be serialised")
        self.release_notes.set()
        for t in self._threads:
            t.join(20)
        self.finish(o1, o2)
        self.assertEqual(len(self.events("switch")), 2, "today's behaviour: one handoff per request")
        self.assertFalse(self.events("switch_joined"))
        self.assertFalse(self.events("switch_concurrent"))


if __name__ == "__main__":
    unittest.main()
