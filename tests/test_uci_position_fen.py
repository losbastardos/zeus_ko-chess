#!/usr/bin/env python3
"""UCI position fen: podpora 4-pol FEN (EPD) a transakcny fallback pri chybe."""
import os
import re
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


def run_cmds(cmds):
    with tempfile.TemporaryDirectory(prefix="fen4_test_") as tmp:
        Path(tmp, "chess.ini").write_text(INI, encoding="utf-8")
        inp = "uci\nsetoption name OwnBook value false\n" + "\n".join(cmds) + "\nquit\n"
        r = subprocess.run([str(ENGINE), "--uci"], input=inp, cwd=tmp, text=True,
                           capture_output=True, timeout=20)
        return r.stdout.splitlines()


def static_eval(lines):
    for l in lines:
        m = re.search(r"static_eval_white=(-?\d+)", l)
        if m:
            return int(m.group(1))
    raise AssertionError(f"no static_eval in {lines[-10:]}")


class TestUciPositionFen(unittest.TestCase):
    def test_4field_fen_loads_board_not_startpos(self):
        # Arasan EPD pozicia s 4 polami (bez half/fullmove): biely Qd4 + d4 pešiak, g2g4 je puzzle tah
        fen4 = "r1bq1r1k/p1pnbpp1/1p2p3/6p1/3PB3/5N2/PPPQ1PPP/2KR3R w - -"
        fen6 = fen4 + " 0 1"
        ev4 = static_eval(run_cmds([f"position fen {fen4}", "eval"]))
        ev6 = static_eval(run_cmds([f"position fen {fen6}", "eval"]))
        self.assertEqual(ev4, ev6, "4-field FEN musi načítať rovnakú pozíciu ako 6-field")
        b = chess.Board(fen6)
        self.assertNotEqual(b, chess.Board(), "predpoklad: pozícia nie je startpos")
        out = run_cmds([f"position fen {fen4}", "go depth 4"])
        bms = [l.split()[1] for l in out if l.startswith("bestmove")]
        self.assertEqual(len(bms), 1, out)
        self.assertIn(chess.Move.from_uci(bms[0]), b.legal_moves)

    def test_4field_fen_with_moves_keeps_moves_keyword(self):
        fen4 = "r1bq1r1k/p1pnbpp1/1p2p3/6p1/3PB3/5N2/PPPQ1PPP/2KR3R w - -"
        # spravny vysledok po g2g4 z povodnej 6-poľovej: vypočítajme cez python-chess presne
        b = chess.Board(fen4 + " 0 1")
        b.push(chess.Move.from_uci("g2g4"))
        expected_fen = b.fen()
        ev_res = static_eval(run_cmds([f"position fen {expected_fen}", "eval"]))
        ev_cmd = static_eval(run_cmds([f"position fen {fen4} moves g2g4", "eval"]))
        self.assertEqual(ev_res, ev_cmd, "moves za 4-poľovým FEN sa musia aplikovať")

    def test_invalid_fen_leaves_previous_position_untouched(self):
        prev = "r1bqkbnr/pppp1ppp/2n5/4p3/4P3/5N2/PPPP1PPP/RNBQKB1R w KQkq - 2 3"
        # platne polia board/castle/ep, ale neplatny side 'x' -> parse_fen_string zlyha po prepisani board
        bad = "7k/8/8/8/8/8/8/7K x - - 0 1"
        ev_prev = static_eval(run_cmds([f"position fen {prev}", "eval"]))
        ev_after_bad = static_eval(run_cmds([f"position fen {prev}", f"position fen {bad}", "eval"]))
        self.assertEqual(ev_prev, ev_after_bad,
                         "neúspešný position fen nesmie ponechať polovične prepísanú šachovnicu")
        out = run_cmds([f"position fen {prev}", f"position fen {bad}", "go depth 4"])
        bms = [l.split()[1] for l in out if l.startswith("bestmove")]
        self.assertEqual(len(bms), 1)
        self.assertIn(chess.Move.from_uci(bms[0]), chess.Board(prev).legal_moves)


if __name__ == "__main__":
    unittest.main()
