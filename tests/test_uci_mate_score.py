#!/usr/bin/env python3
"""UCI `score mate N` vs `score cp` regresny test (kontrakt UCI protokolu)."""
import os
import re
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tests"))
from test_root_mate_distance import run_search  # noqa: E402

INFO_SCORE_RE = re.compile(
    r"^info depth (\d+) score (cp|mate) (-?\d+) nodes (\d+) time (\d+)(?: pv .*|$)"
)


def infos_at_depth(lines, depth):
    out = []
    for line in lines:
        m = INFO_SCORE_RE.match(line)
        if m and int(m.group(1)) == depth:
            out.append(m)
    return out


class TestUciMateScore(unittest.TestCase):
    def test_mate_in_one_prints_mate_1_not_cp(self):
        lines = run_search("7k/8/5KQ1/8/8/8/8/8 w - - 0 1", 1)
        infos = infos_at_depth(lines, 1)
        self.assertEqual(len(infos), 1, lines)
        self.assertEqual(infos[0].group(2), "mate", lines)
        self.assertEqual(infos[0].group(3), "1", lines)
        self.assertNotIn(" score cp ", "\n".join(lines))

    def test_mate_in_two_black_prints_positive_mate_2(self):
        # strana na tahu je cierna a dava mat v 2 svojich tahoch -> z jej pohladu +mate 2
        lines = run_search(
            "1r3r2/ppp2p1n/1Nn4P/2q1p3/PPbk2PP/7B/2PKP3/R1BQ1RN1 b - - 0 23", 6
        )
        infos = infos_at_depth(lines, 6)
        self.assertTrue(infos, lines)
        self.assertEqual(infos[-1].group(2), "mate", lines)
        self.assertEqual(infos[-1].group(3), "2", lines)

    def test_mated_in_one_prints_negative_mate_1(self):
        lines = run_search("8/8/8/7r/8/2kq4/8/K7 w - - 0 1", 3)
        infos = infos_at_depth(lines, 3)
        self.assertTrue(infos, lines)
        self.assertEqual(infos[-1].group(2), "mate", lines)
        self.assertEqual(infos[-1].group(3), "-1", lines)

    def test_normal_cp_still_prints_score_cp(self):
        lines = run_search("rnbqkbnr/pppppppp/8/8/8/8/PPPPPPPP/RNBQKBNR w KQkq - 0 1", 4)
        infos = infos_at_depth(lines, 4)
        self.assertEqual(len(infos), 1, lines)
        self.assertEqual(infos[0].group(2), "cp", lines)
        self.assertNotIn("score mate", "\n".join(lines))


if __name__ == "__main__":
    unittest.main()
