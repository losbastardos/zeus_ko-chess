#!/usr/bin/env python3
import chess
import re
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
G29_KXE2 = "Qn3rk1/2q2pbp/p2n2p1/1p4P1/3P3P/P3P3/1P1NK3/R1B4R b - - 0 19"
G29_NXD5 = "rn2nrk1/1bq2pbp/p5p1/1p1p2P1/3P3P/PQN1Pp2/1P1NBK2/R1B4R w - - 0 16"
CASTLED = "r4rk1/5ppp/8/5N2/8/3B4/3Q4/R3K2R w KQ - 0 1"
LOW_PHASE = "4k3/8/8/3n4/8/8/4K3/4R3 b - - 0 1"
STARTPOS = "rnbqkbnr/pppppppp/8/8/8/8/PPPPPPPP/RNBQKBNR w KQkq - 0 1"


def mirrored(fen):
    b = chess.Board(fen)
    b.apply_mirror()
    return b.fen()


def eval_mg(engine, fen):
    proc = subprocess.run(
        [str(engine), "--uci"],
        input=f"uci\nposition fen {fen}\nevaldiff\nquit\n",
        text=True, capture_output=True, check=True, timeout=10,
    )
    m = re.search(r"score=(-?\d+) mg=(-?\d+) eg=(-?\d+) phase=(\d+)", proc.stdout)
    if not m:
        raise AssertionError(proc.stdout)
    return int(m.group(2))


class KingZoneAttackTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.TemporaryDirectory(prefix="king_zone_atk_")
        tmp = Path(cls.tmp.name)
        cls.engines = {}
        for enabled in (0, 1):
            out = tmp / f"kza{enabled}"
            subprocess.run(
                ["make", "variant-static", f"OUT={out}",
                 f"DEFINES=-DENABLE_KING_ATTACK_TROPISM={enabled} -DEVAL_DEBUG_DUMP=1",
                 f"OBJDIR_VARIANT={tmp}/obj{enabled}"],
                cwd=ROOT, check=True, capture_output=True,
            )
            cls.engines[enabled] = out

    @classmethod
    def tearDownClass(cls):
        cls.tmp.cleanup()

    def delta(self, fen):
        return eval_mg(self.engines[0], fen) - eval_mg(self.engines[1], fen)

    def test_g29_after_kxe2_scores_capped_64(self):
        self.assertEqual(self.delta(G29_KXE2), 64)

    def test_g29_mirrored_scores_plus_64(self):
        self.assertEqual(self.delta(mirrored(G29_KXE2)), -64)

    def test_g29_before_nxd5_scores_capped_64(self):
        self.assertEqual(self.delta(G29_NXD5), 64)

    def test_uncapped_queen_and_knight_zone_attacks(self):
        # Qd7→g4 (5), Nd6→c4,e4 (4), Bg7→d4 (2) = 11 * TROPISM_SCALE(4) = 44 MG.
        fen = "Qn3rk1/3q1pbp/p2n2p1/1p4P1/3P3P/P3P3/1P1NK3/R1B4R b - - 0 19"
        self.assertEqual(self.delta(fen), 44)

    def test_castled_king_not_penalized(self):
        self.assertEqual(self.delta(CASTLED), 0)

    def test_low_phase_endgame_not_penalized(self):
        self.assertEqual(self.delta(LOW_PHASE), 0)

    def test_startpos_unchanged(self):
        self.assertEqual(self.delta(STARTPOS), 0)


if __name__ == "__main__":
    unittest.main()
