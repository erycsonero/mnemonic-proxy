"""The cut has to leave room on both sides: A inside the window and B inside it too (0.3.34).

Before this, `choose_cut` honoured `tail_max` as a hard ceiling, so a segment A that did not fit was still built:
20/11/2026 measured 5 of 12 handoffs with A above 131,072 (up to 329,686). Now the tail is chosen inside

    A = est - tail        <= window - margin - NOTES_ROOM      (the notes keep their room)
    B = head + notes + index + tail <= window - margin - floor - reserve - 8   (no immediate re-switch)

`tail_max` stays a preference: when it would put A over the window the tail grows (journal `switch_capped`);
when no boundary satisfies both, the old preference wins and the caller journals `switch_impossible`, which with
the seal/save guards means no seal over the window and no SAVE of a slot that is not A.

    python3 -m unittest -v tests.test_switch_capacity
"""
from __future__ import annotations

import math
import os
import sys
import unittest

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

from tests.test_proxy import Base, history, tool_round  # noqa: E402

A_MAX = 40000 - 10 - 3072          # window - margin - NOTES_ROOM, with the cfg below


class CapacityBase(Base):
    # window 40k, no masking, tail_max 12k, floor 1024 (max_tokens=1024), reserve 2000, index cap 2000
    cfg_over = {"window": 40000, "mask_enabled": False, "tail_max": 12000, "reserve": 2000,
                "default_response": 2000, "slot_save": True, "seal_experimental": True}

    def switch_events(self):
        return self.events("switch")


class TestNormal(CapacityBase):
    def test_the_normal_cut_is_unchanged(self):
        # est 39,346: A fits with a tail inside tail_max, so nothing new happens
        self.send(history(10, 12000) + tool_round(10, 8000))
        self.assertEqual(len(self.switch_events()), 1)
        freeze = self.events("freeze")[0]
        self.assertLessEqual(freeze["tail_tokens"], 12000)
        self.assertLessEqual(freeze["est_tokens"] - freeze["tail_tokens"], A_MAX)
        self.assertFalse(self.events("switch_capped"))
        self.assertFalse(self.events("switch_impossible"))
        src = [e for e in self.events("window_guard") if e.get("action") == "notes_source"][0]
        self.assertGreaterEqual(src["kept"], freeze["cut_index"], "the note source covers all of A")
        self.assertLess(self.events("request")[-1]["prompt_tokens"], 40000)


class TestCapped(CapacityBase):
    def test_the_tail_grows_when_tail_max_would_put_A_over_the_window(self):
        # est 52,439: with a tail <= 12,000 A would be ~40k (over the window); the cut moves back instead
        self.send(history(14, 12000))
        capped = self.events("switch_capped")
        self.assertEqual(len(capped), 1, capped)
        self.assertGreater(capped[0]["tail"], 12000)
        self.assertGreaterEqual(capped[0]["tail"], capped[0]["tail_floor"])
        self.assertLessEqual(capped[0]["tail"], capped[0]["tail_ceiling"])
        freeze = self.events("freeze")[0]
        self.assertEqual(freeze["tail_tokens"], capped[0]["tail"])
        a = freeze["est_tokens"] - freeze["tail_tokens"]
        self.assertLessEqual(a, A_MAX, "A must fit")
        # the point of A fitting: the notes source covers all of A (it was trimmed to its beginning before)
        src = [e for e in self.events("window_guard") if e.get("action") == "notes_source"][0]
        self.assertGreaterEqual(src["kept"], freeze["cut_index"], "the note source covers all of A")
        # the seal sends the *current* prompt (A + tail), which is over the window here, so D2 skips it and the
        # save: it is not the cut that makes a 52k prompt sealable, and pretending otherwise is what wrote the
        # wrong slot state on 20/11.
        self.assertEqual(len(self.events("seal_skipped")), 1)
        self.assertEqual(len(self.events("save_skipped")), 1)
        self.assertEqual(self.events("switch")[0]["seg"], 1)
        self.assertLess(self.events("request")[-1]["prompt_tokens"], 40000, "B must fit too")
        self.assertFalse(self.events("switch_impossible"))


class TestImpossible(CapacityBase):
    def test_no_cut_can_keep_both_inside(self):
        # est 75,747: A needs a tail of ~38.8k, B can take at most ~31.8k -> no cut satisfies both
        self.send(history(20, 12000))
        imp = self.events("switch_impossible")
        self.assertEqual(len(imp), 1, imp)
        self.assertGreater(imp[0]["tail_floor"], imp[0]["tail_ceiling"])
        self.assertLess(imp[0]["tail"], imp[0]["tail_floor"])
        freeze = self.events("freeze")[0]
        src = [e for e in self.events("window_guard") if e.get("action") == "notes_source"][0]
        self.assertLess(src["kept"], freeze["cut_index"], "the note is written from part of A, and that is the point")
        self.assertFalse(self.events("switch_capped"))
        # D2 makes the impossible case honest: nothing is sealed over the window, nothing is saved as A
        self.assertEqual(len(self.events("seal_skipped")), 1)
        self.assertEqual(len(self.events("save_skipped")), 1)
        self.assertFalse(self.events("seal"))
        self.assertFalse(self.events("save"))
        self.assertLess(self.events("request")[-1]["prompt_tokens"], 40000, "the turn is still served")


if __name__ == "__main__":
    unittest.main()
