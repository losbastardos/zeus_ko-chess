#!/usr/bin/env python3
import chess
import re
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
PY = ROOT / "tests" / "tuning" / ".venv" / "bin" / "python"
WEIGHTS = {chess.KNIGHT: 2, chess.BISHOP: 2, chess.ROOK: 3, chess.QUEEN: 5}
G29 = "Qn3rk1/2q2pbp/p2n2p1/1p4P1/3P3P/P3P3/1P1NK3/R1B4R b - - 0 19"
SAFE = "7k/8/8/8/8/1r6/q7/4K3 b - - 0 1"
TWO_ROOKS_SAFE = "7k/8/8/8/3r4/1r6/q7/4K3 b - - 0 1"
DEFENDED = "7k/8/8/8/8/1r6/q1P1P3/R3K3 b - - 0 1"
START = chess.STARTING_FEN
SINGLE = "7k/8/8/8/8/8/q7/4K3 b - - 0 1"
NO_QUEEN = "7k/8/8/8/8/1n6/r7/4K3 b - - 0 1"
BLOCKED = "4q2k/8/8/8/8/8/4p3/4K3 b - - 0 1"


def zone2(king):
    zone = int(chess.BB_KING_ATTACKS[king] | chess.BB_SQUARES[king])
    for sq in chess.scan_forward(chess.BB_KING_ATTACKS[king]):
        zone |= int(chess.BB_KING_ATTACKS[sq])
    return zone


def danger_metrics(board, color):
    enemy = not color
    king = board.king(enemy)
    zone = zone2(king)
    own = int(board.occupied_co[color])
    defended = []
    for side in (color, enemy):
        mask = 0
        for sq in board.pieces(chess.PAWN, side):
            mask |= int(chess.BB_PAWN_ATTACKS[side][sq])
        for piece_type in (chess.KNIGHT, chess.BISHOP, chess.ROOK, chess.QUEEN, chess.KING):
            for sq in board.pieces(piece_type, side):
                mask |= int(board.attacks(sq))
        defended.append(mask)
    checks = {}
    for piece_type in WEIGHTS:
        tmp = board.copy(stack=False)
        tmp.set_piece_at(king, chess.Piece(piece_type, enemy))
        checks[piece_type] = int(tmp.attacks(king))
    count = weight = safe_units = 0
    queen = False
    for piece_type, piece_weight in WEIGHTS.items():
        for sq in board.pieces(piece_type, color):
            attacks = int(board.attacks(sq))
            if attacks & ~own & zone:
                count += 1
                weight += piece_weight
                queen |= piece_type == chess.QUEEN
            if attacks & ~own & checks[piece_type] & ~defended[1]:
                safe_units += piece_weight
    danger = 0 if count < 2 or not queen else min(160, 4 * weight * (count - 1) + 4 * safe_units)
    return count, weight, safe_units, danger


def signed_white_danger(board):
    return danger_metrics(board, chess.WHITE)[3] - danger_metrics(board, chess.BLACK)[3]


def mirrored(fen):
    board = chess.Board(fen)
    board.apply_mirror()
    return board.fen()


def eval_mg(engine, fen):
    proc = subprocess.run(
        [str(engine), "--uci"], input=f"uci\nposition fen {fen}\nevaldiff\nquit\n",
        text=True, capture_output=True, timeout=10, check=True,
    )
    match = re.search(r"score=(-?\d+) mg=(-?\d+) eg=(-?\d+) phase=(\d+)", proc.stdout)
    if not match:
        raise AssertionError(proc.stdout)
    return int(match.group(2))


class KingDangerTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.TemporaryDirectory(prefix="king_danger_")
        tmp = Path(cls.tmp.name)
        cls.engines = {}
        for enabled in (0, 1):
            out = tmp / f"kd{enabled}"
            subprocess.run([
                "make", "variant-static", f"OUT={out}",
                f"DEFINES=-DENABLE_KING_DANGER={enabled} -DEVAL_DEBUG_DUMP=1",
                f"OBJDIR_VARIANT={tmp / ('obj' + str(enabled))}",
            ], cwd=ROOT, check=True, capture_output=True, text=True)
            cls.engines[enabled] = out

    @classmethod
    def tearDownClass(cls):
        cls.tmp.cleanup()

    def assert_delta(self, fen):
        expected = signed_white_danger(chess.Board(fen))
        disabled = eval_mg(self.engines[0], fen)
        enabled = eval_mg(self.engines[1], fen)
        self.assertEqual(enabled - disabled, expected, fen)

    def test_g29_oracle_metadata_and_delta(self):
        self.assertEqual(danger_metrics(chess.Board(G29), chess.BLACK), (3, 9, 0, 72))
        self.assert_delta(G29)
        self.assert_delta(mirrored(G29))

    def test_safe_and_defended_checks(self):
        self.assertEqual(danger_metrics(chess.Board(SAFE), chess.BLACK), (2, 8, 8, 64))
        self.assertEqual(danger_metrics(chess.Board(DEFENDED), chess.BLACK), (2, 8, 5, 52))
        self.assert_delta(SAFE)
        self.assert_delta(DEFENDED)

    def test_safe_checks_all_rooks(self):
        board = chess.Board(TWO_ROOKS_SAFE)
        self.assertEqual(danger_metrics(board, chess.BLACK), (3, 11, 11, 132))
        self.assertEqual(signed_white_danger(board), -132)
        self.assert_delta(TWO_ROOKS_SAFE)

    def test_zero_cases_and_startpos(self):
        for fen in (START, SINGLE, NO_QUEEN, BLOCKED):
            self.assertEqual(signed_white_danger(chess.Board(fen)), 0, fen)
            self.assert_delta(fen)


if __name__ == "__main__":
    unittest.main()
