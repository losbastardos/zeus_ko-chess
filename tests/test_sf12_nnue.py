#!/usr/bin/env python3
"""Stockfish 12 HalfKP model (EvalMode=3): bit-exaktna parita s oracle a beh searchu."""
import os
import subprocess
import tempfile
import unittest
from pathlib import Path

import chess

ROOT = Path(__file__).resolve().parents[1]
ENGINE = Path(os.environ.get("ENGINE_PATH", str(ROOT / "chess-static"))).resolve()
NET = Path(os.environ.get("SF12_NET", str(ROOT / "scratch/sf12_nn-82215d0fd0df.nnue"))).resolve()

# Hodnoty overene proti skutocnej Stockfish 12 binarke (oracle nn-82215d0fd0df.nnue)
CASES = [
    (-3, "rnbqkbnr/pppppppp/8/8/8/8/PPPPPPPP/RNBQKBNR w KQkq - 0 1"),
    (-193, "2bq1r1k/p1pnbpp1/1p2p3/8/3P3P/5B2/PPPQ1PP1/2KR3R b - - 0 3"),
    (-131, "r1bq1r1k/p1pnbpp1/1p2p3/6p1/3PB3/5N2/PPPQ1PPP/2KR3R w - - 0 1"),
    (-52, "r3k2r/p1ppqpb1/bn2pnp1/3PN3/1p2P3/2N2Q1p/PPPBBPPP/R3K2R w KQkq - 0 1"),
]


def run_in_tmp(mode, cmds):
    ini = f"[engine]\nlanguage=en\nbook=\neco=\neval_mode={mode}\nnnue_file={NET}\nthreads=1\nsyzygy=\ndebug=0\n"
    with tempfile.TemporaryDirectory(prefix="sf12_test_") as tmp:
        Path(tmp, "chess.ini").write_text(ini, encoding="utf-8")
        inp = "uci\nsetoption name OwnBook value false\n" + "\n".join(cmds) + "\nquit\n"
        return subprocess.run([str(ENGINE), "--uci"], input=inp, cwd=tmp,
                              text=True, capture_output=True, timeout=30)


@unittest.skipUnless(NET.exists(), "Stockfish 12 net nie je v scratch/ — preskakujem")
class TestSF12Nnue(unittest.TestCase):
    def test_eval_matches_oracle(self):
        r = run_in_tmp(3, [c for _, f in CASES for c in (f"position fen {f}", "eval")])
        self.assertEqual(r.returncode, 0, r.stdout[-1000:])
        evs = [int(l.split("static_eval_white=")[1].split()[0])
               for l in r.stdout.splitlines() if "static_eval_white=" in l]
        self.assertEqual(evs, [e for e, _ in CASES], f"eval nezhoda s oracle: {evs}")

    def test_runtime_setoption_and_go(self):
        r = subprocess.run(
            [str(ENGINE), "--uci"],
            input=(f"uci\nsetoption name NnueFile value {NET}\nsetoption name EvalMode value 3\n"
                   "setoption name OwnBook value false\n"
                   f"position fen {CASES[2][1]}\ngo depth 8\nquit\n"),
            text=True, capture_output=True, timeout=30, cwd="/tmp")
        self.assertEqual(r.returncode, 0)
        bms = [l.split()[1] for l in r.stdout.splitlines() if l.startswith("bestmove")]
        self.assertTrue(bms)
        b = chess.Board(CASES[2][1])
        self.assertIn(chess.Move.from_uci(bms[-1]), b.legal_moves)

    def test_default_classic_unchanged(self):
        r = run_in_tmp(0, [f"position fen {CASES[1][1]}", "eval"])
        evs = [l for l in r.stdout.splitlines() if "static_eval_white=" in l]
        self.assertEqual(evs, ["info string static_eval_white=23 static_eval_stm=-23"])


if __name__ == "__main__":
    unittest.main()
