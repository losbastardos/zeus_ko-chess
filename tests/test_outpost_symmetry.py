#!/usr/bin/env python3
"""Outpost bonus musi byt symetricky voci otočeniu dosky a farieb (bez wrap cez a/h stlpec)."""
import subprocess
import unittest
from pathlib import Path

import chess

ROOT = Path(__file__).resolve().parents[1]
ENGINE = ROOT / "chess-static"

FENS = [
    "2kr2r1/ppq1bp1p/4pn2/2p1n1pb/4P1P1/2P2N1P/PPBNQP2/R1B1R1K1 b - - 0 1",
    "br4k1/1qrnbppp/pp1ppn2/8/NPPBP3/PN3P2/5QPP/2RR1B1K w - - 0 1",
    "r4rk1/p4ppp/qp2p3/b5B1/n1R5/5N2/PP2QPPP/1R4K1 w - - 0 1",
    "r2qr3/2p1b1pk/p5pp/1p2p3/nP2P1P1/1BP2RP1/P3QPK1/R1B5 w - - 0 1",
    "r4r1k/ppqbn1pp/3b1p2/2pP3B/2P4N/7P/P2B1PP1/1R1QR1K1 w - - 0 1",
    "r2q1r2/1bp1npk1/3p1p1p/p3p2Q/P3P2N/1BpPP3/1P1N2PP/5RK1 w - - 0 1",
    "rn2r1k1/ppq1pp1p/2b2bp1/8/2BNPP1B/2P4P/P1Q3P1/1R3RK1 w - - 0 1",
    "3r2k1/pb3qbp/1p1p3r/nN4p1/1BPPp3/4PpP1/P1Q2P1P/2RR1BK1 b - - 0 1",
]


def mirror_fen(fen):
    b = chess.Board(fen)
    nb = chess.Board(None)
    nb.turn = not b.turn
    for sq, pc in b.piece_map().items():
        nb.set_piece_at(sq ^ 56, chess.Piece(pc.piece_type, not pc.color))
    cr = 0
    if b.has_kingside_castling_rights(chess.BLACK):
        cr |= chess.BB_H1
    if b.has_queenside_castling_rights(chess.BLACK):
        cr |= chess.BB_A1
    if b.has_kingside_castling_rights(chess.WHITE):
        cr |= chess.BB_H8
    if b.has_queenside_castling_rights(chess.WHITE):
        cr |= chess.BB_A8
    nb.castling_rights = cr
    nb.ep_square = (b.ep_square ^ 56) if b.ep_square is not None else None
    nb.halfmove_clock = b.halfmove_clock
    nb.fullmove_number = b.fullmove_number
    return nb.fen()


def run_eval(fens):
    inp = "uci\n"
    for f in fens:
        inp += f"position fen {f}\neval\n"
    inp += "quit\n"
    r = subprocess.run([str(ENGINE), "--uci"], input=inp, text=True,
                       capture_output=True, timeout=20, cwd="/tmp")
    out = []
    for line in r.stdout.splitlines():
        if "static_eval_white=" in line:
            parts = line.split()
            w = int([x for x in parts if x.startswith("static_eval_white=")][0].split("=")[1])
            s = int([x for x in parts if x.startswith("static_eval_stm=")][0].split("=")[1])
            out.append((w, s))
    return out


class TestOutpostSymmetry(unittest.TestCase):
    def test_mirror_color_symmetry(self):
        fens = FENS + [mirror_fen(f) for f in FENS]
        vals = run_eval(fens)
        self.assertEqual(len(vals), len(fens), "chybaju eval riadky")
        n = len(FENS)
        for i in range(n):
            w1, s1 = vals[i]
            w2, s2 = vals[n + i]
            self.assertEqual(w1 + w2, 0, f"white asymetria pre {FENS[i]}: {w1} vs {w2}")
            self.assertEqual(s1 - s2, 0, f"stm asymetria pre {FENS[i]}: {s1} vs {s2}")


if __name__ == "__main__":
    unittest.main()
