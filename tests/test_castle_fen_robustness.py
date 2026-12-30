#!/usr/bin/env python3
"""Rosada s neplatnym castling bitom: ziaden ghost tah z prazdneho e1/e8 ani pad searchu."""
import os
import subprocess
import tempfile
import unittest
from pathlib import Path

import chess

ROOT = Path(__file__).resolve().parents[1]
ENGINE = Path(os.environ.get("ENGINE_PATH", str(ROOT / "chess-static"))).resolve()

INI = """[engine]
language=en
book=
eco=
eval_mode=0
threads=1
syzygy=
debug=0
"""

CASES = [
    "r2q1rk1/ppp2ppp/4bn2/2bp4/4P3/2NP1P2/PPPB2QP/2KR1B1R b KQkq - 3 11",
    "r6k/8/8/8/8/8/8/4K3 b q - 0 1",
    "r6k/8/8/8/8/8/8/4K3 b k - 0 1",
    "4k3/8/8/8/8/8/8/R5K1 w KQ - 0 1",
    "4k3/8/8/8/8/8/8/5RK1 w K - 0 1",
]


def run_uci(cmds):
    with tempfile.TemporaryDirectory(prefix="castle_fen_") as tmp:
        Path(tmp, "chess.ini").write_text(INI, encoding="utf-8")
        inp = "uci\nsetoption name OwnBook value false\n" + "\n".join(cmds) + "\nquit\n"
        return subprocess.run([str(ENGINE), "--uci"], input=inp, cwd=tmp, text=True,
                              capture_output=True, timeout=25)


class TestCastleFenRobustness(unittest.TestCase):
    def test_perft1_ignores_stale_castling_rights(self):
        for fen in CASES:
            with self.subTest(fen=fen):
                r = run_uci([f"position fen {fen}", "perft 1"])
                self.assertEqual(r.returncode, 0, f"engine spadol ({r.returncode}): {fen}")
                counts = [int(l) for l in r.stdout.splitlines() if l.strip().isdigit()]
                expected = chess.Board(fen).legal_moves.count()
                self.assertEqual(counts, [expected])

    def test_go_depth_survives_stale_castling_rights(self):
        for fen in CASES:
            with self.subTest(fen=fen):
                r = run_uci([f"position fen {fen}", "go depth 8"])
                self.assertEqual(r.returncode, 0, f"engine spadol ({r.returncode}): {fen}")
                bms = [l.split()[1] for l in r.stdout.splitlines() if l.startswith("bestmove")]
                self.assertTrue(bms, f"chyba bestmove pre {fen}")
                board = chess.Board(fen)
                legal = {m.uci() for m in board.legal_moves}
                self.assertIn(bms[0], legal)


if __name__ == "__main__":
    unittest.main()
