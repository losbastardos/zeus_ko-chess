#!/usr/bin/env python3
"""Vypisana UCI PV musi byt legalna vetva zacinajuca bestmove a konzistentna po searchi."""
import subprocess
import unittest
from pathlib import Path

import chess

ROOT = Path(__file__).resolve().parents[1]
ENGINE = ROOT / "chess-static"

FENS = [
    "2rr3k/pp3pp1/1nnqbN1p/3pN3/2pP4/2P3Q1/PPB4P/R4RK1 w - - 0 1",
    "r1bq1r1k/p1pnbpp1/1p2p3/6p1/3PB3/5N2/PPPQ1PPP/2KR3R w - - 0 1",
    "r1b2rk1/1p1nbppp/pq1p4/3B4/P2NP3/2N1p3/1PP3PP/R2Q1R1K w - - 0 1",
    "r3k2r/p1ppqpb1/bn2pnp1/3PN3/1p2P3/2N2Q1p/PPPBBPPP/R3K2R w KQkq - 0 1",
]


class TestPvLine(unittest.TestCase):
    def test_pv_legal_and_starts_with_bestmove(self):
        for fen in FENS:
            with self.subTest(fen=fen):
                inp = (f"uci\nsetoption name OwnBook value false\nposition fen {fen}\n"
                       f"eval\ngo depth 10\neval\nquit\n")
                r = subprocess.run([str(ENGINE), "--uci"], input=inp, cwd="/tmp",
                                   text=True, capture_output=True, timeout=30)
                self.assertEqual(r.returncode, 0, r.stdout[-1000:])
                evs = [l for l in r.stdout.splitlines() if "static_eval_white=" in l]
                infos = [l for l in r.stdout.splitlines() if l.startswith("info depth")]
                bms = [l.split()[1] for l in r.stdout.splitlines() if l.startswith("bestmove")]
                self.assertTrue(infos and bms and len(evs) == 2)
                self.assertEqual(evs[0], evs[1], "eval pred a po searchu sa lisi — poskodena pozicia")
                pv = infos[-1].split(" pv ", 1)[1].split() if " pv " in infos[-1] else []
                self.assertTrue(pv, "prazdna PV")
                self.assertEqual(pv[0], bms[-1], f"pv[0]={pv[0]} != bestmove={bms[-1]}")
                b = chess.Board(fen)
                for tok in pv:
                    mv = chess.Move.from_uci(tok)
                    self.assertIn(mv, b.legal_moves, f"nelegalny tah v PV: {tok}")
                    b.push(mv)


if __name__ == "__main__":
    unittest.main()
