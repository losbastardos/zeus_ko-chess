#!/usr/bin/env python3
"""Po vycerpani aspiration retry musi root hlasit presne skore z plneho okna, nie bound."""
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

MATE2_FEN = "2rr3k/pp3pp1/1nnqbN1p/3pN3/2pP4/2P3Q1/PPB4P/R4RK1 w - - 0 1"


def run_uci(cmds):
    with tempfile.TemporaryDirectory(prefix="asp_score_") as tmp:
        Path(tmp, "chess.ini").write_text(INI, encoding="utf-8")
        inp = "uci\nsetoption name OwnBook value false\nsetoption name EvalMode value 0\n" + "\n".join(cmds) + "\nquit\n"
        return subprocess.run([str(ENGINE), "--uci"], input=inp, cwd=tmp, text=True,
                              capture_output=True, timeout=30)


class TestAspirationWindowScore(unittest.TestCase):
    def test_mate_branch_not_reported_as_fake_cp(self):
        r = run_uci([f"position fen {MATE2_FEN}", "go depth 12"])
        self.assertEqual(r.returncode, 0, r.stdout[-2000:])
        infos = [l for l in r.stdout.splitlines() if l.startswith("info depth")]
        bms = [l.split()[1] for l in r.stdout.splitlines() if l.startswith("bestmove")]
        self.assertTrue(infos and bms, r.stdout[-2000:])
        last = infos[-1]
        score_part = last.split(" score ")[1].split(" nodes")[0].split()
        self.assertEqual(score_part, ["mate", "2"], f"ocakavane mate 2, dostal: {last}")
        self.assertEqual(bms[-1], "g3g6")
        self.assertIn(" pv ", last)
        pv = last.split(" pv ", 1)[1].split()
        board = chess.Board(MATE2_FEN)
        for token in pv:
            mv = chess.Move.from_uci(token)
            self.assertIn(mv, board.legal_moves, f"nelegalny tah PV {token}")
            board.push(mv)
        self.assertTrue(board.is_checkmate(), "PV pri mate 2 musi koncit matom")


if __name__ == "__main__":
    unittest.main()
