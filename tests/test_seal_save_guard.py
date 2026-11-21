"""The handoff seal and the SAVE after it (20/11/2026).

When segment A is over the window, the seal is refused by the guard and the slot still holds the notes request.
The SAVE then wrote that state as `segN-A.bin` — in production `n_saved` 130,848 / 131,007 while the sidecar
described a 329,692-token prompt, which is the 130k/128k the Strata monitor showed. Two rules now:

  * never send a seal that cannot fit (journal `seal_skipped`);
  * never save a slot the seal did not leave on A (journal `save_skipped`).

With `seal_experimental` off, nothing changes: the save is the best-effort capture of the slot it always was.

    python3 -m unittest -v tests.test_seal_save_guard
"""
from __future__ import annotations

import os
import sys
import unittest

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

from tests.test_proxy import Base, history, tool_round  # noqa: E402


class SealBase(Base):
    # window 40k, no masking, small reserve: the switch fires on the floor, and A lands either side of 40k
    cfg_over = {"window": 40000, "mask_enabled": False, "tail_max": 12000, "reserve": 2000,
                "default_response": 2000, "slot_save": True, "seal_experimental": True}

    def setUp(self):
        super().setUp()
        self.proxy.cfg.data_dir = self.tmp.name      # the sidecar of A is written here when the save runs

    def sidecars(self):
        return [f for f in os.listdir(self.tmp.name) if f.endswith("-A.bin.json")]

    def saves(self):
        return [s for s in self.eng.slots if s[0] == "save"]


class TestOverWindow(SealBase):
    def test_a_segment_over_the_window_is_not_sealed_and_not_saved(self):
        # est 40,046 > 40,000: the seal cannot fit, so it is not sent and the slot is not saved
        self.send(history(10, 12000) + tool_round(10, 11000))
        self.assertTrue(self.events("switch"))
        skipped = self.events("seal_skipped")
        self.assertEqual(len(skipped), 1, skipped)
        self.assertEqual(skipped[0]["reason"], "over_window")
        self.assertEqual(skipped[0]["window"], 40000)
        self.assertFalse(self.events("seal"))
        self.assertFalse(self.events("seal_error"))
        saved = self.events("save_skipped")
        self.assertEqual(len(saved), 1, saved)
        self.assertEqual(saved[0]["reason"], "seal_failed")
        self.assertFalse(self.events("save"))
        self.assertEqual(self.saves(), [])
        self.assertEqual(self.sidecars(), [])


class TestInsideWindow(SealBase):
    def test_a_segment_inside_the_window_is_sealed_and_saved(self):
        # est 39,068: the switch fires (floor + reserve do not fit) but A itself does, so seal and save run
        self.send(history(10, 12000) + tool_round(10, 8000))
        self.assertTrue(self.events("switch"))
        self.assertFalse(self.events("seal_skipped"))
        self.assertFalse(self.events("save_skipped"))
        self.assertEqual(len(self.events("seal")), 1)
        self.assertEqual(len(self.events("save")), 1)
        self.assertEqual(len(self.saves()), 1)
        self.assertEqual(len(self.sidecars()), 1)


class TestSealOff(SealBase):
    cfg_over = {**SealBase.cfg_over, "seal_experimental": False}

    def test_without_the_seal_the_save_stays_as_it_was(self):
        # no seal to prove the slot holds A: the save is the old best-effort path, unchanged on purpose
        self.send(history(10, 12000) + tool_round(10, 11000))
        self.assertTrue(self.events("switch"))
        self.assertFalse(self.events("seal_skipped"))
        self.assertFalse(self.events("save_skipped"))
        self.assertFalse(self.events("seal"))
        self.assertEqual(len(self.events("save")), 1)
        self.assertEqual(len(self.saves()), 1)


if __name__ == "__main__":
    unittest.main()
