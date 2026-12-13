#!/usr/bin/env python3
"""Unit testy outcome rezimu halfkp_prepare_cp.py (stdlib unittest)."""

from __future__ import annotations

import csv
import json
import os
import tempfile
import unittest

import chess
import numpy as np

import halfkp_prepare_cp as prep
from halfkp_features import feature_indices_for_color


def make_fen(idx: int) -> str:
    """Deterministicky odlisna legalna pozicia (králi + pešiak na striedavých poliach)."""
    wk = chess.E1 if idx % 2 == 0 else chess.G1
    bk = chess.E8 if idx % 3 == 0 else chess.G8
    psq = chess.square(1 + (idx % 5), 2 + (idx % 3))
    b = chess.Board(None)
    b.set_piece_at(wk, chess.Piece(chess.KING, chess.WHITE))
    b.set_piece_at(bk, chess.Piece(chess.KING, chess.BLACK))
    b.set_piece_at(psq, chess.Piece(chess.PAWN, chess.WHITE if idx % 2 == 0 else chess.BLACK))
    b.turn = chess.BLACK if idx % 2 else chess.WHITE
    b.halfmove_clock = idx % 9
    b.fullmove_number = 1 + idx % 40
    return b.fen()


class TestOutcomePrepare(unittest.TestCase):
    def test_parse_pgn_result_stm_flip(self):
        self.assertEqual(prep.parse_pgn_result("1-0", False), 1.0)
        self.assertEqual(prep.parse_pgn_result("1-0", True), 0.0)
        self.assertEqual(prep.parse_pgn_result("0-1", False), 0.0)
        self.assertEqual(prep.parse_pgn_result("0-1", True), 1.0)
        self.assertEqual(prep.parse_pgn_result("1/2-1/2", False), 0.5)
        self.assertEqual(prep.parse_pgn_result("1/2-1/2", True), 0.5)
        with self.assertRaises(ValueError):
            prep.parse_pgn_result("*", False)
        with self.assertRaises(ValueError):
            prep.parse_pgn_result("1.0", False)

    def test_parse_outcome_row_scale_clip_and_black_flip(self):
        row_w = {"fen": make_fen(0), "result": "1-0", "eval_cp": "200.0"}
        row_b = {"fen": make_fen(1), "result": "1-0", "eval_cp": "-200.0"}
        fw, cw, rw = prep.parse_outcome_row(row_w, 10.0, 1500.0, "stm")
        fb, cb, rb = prep.parse_outcome_row(row_b, 10.0, 1500.0, "stm")
        self.assertEqual((cw, rw), (1500.0, 1.0))
        self.assertEqual((cb, rb), (-1500.0, 0.0))
        row_neg = {"fen": make_fen(0), "result": "0-1", "eval_cp": "-17.5"}
        _, cneg, rneg = prep.parse_outcome_row(row_neg, 10.0, 1500.0, "stm")
        self.assertEqual((cneg, rneg), (-175.0, 0.0))
        self.assertIsNone(prep.parse_outcome_row(
            {"fen": make_fen(0), "result": "*", "eval_cp": "10"}, 10.0, 1500.0, "stm"))

    def test_position_key_ignores_counters(self):
        f1 = "r1bqkb1r/pppp1ppp/2n2n2/4p3/2B1P3/5N2/PPPP1PPP/RNBQK2R w KQkq - 0 4"
        f2 = "r1bqkb1r/pppp1ppp/2n2n2/4p3/2B1P3/5N2/PPPP1PPP/RNBQK2R w KQkq - 7 42"
        self.assertEqual(prep.position_key(f1), prep.position_key(f2))
        self.assertEqual(prep.is_valid_key(f1, 41), prep.is_valid_key(f2, 41))

    def test_balanced_reservoir_and_zero_overlap(self):
        with tempfile.TemporaryDirectory() as tmp:
            csv_path = os.path.join(tmp, "in.csv")
            results = ["1-0", "1/2-1/2", "0-1"]
            with open(csv_path, "w", newline="", encoding="utf-8") as fh:
                w = csv.writer(fh)
                w.writerow(["fen", "result", "eval_cp"])
                for i in range(600):
                    res = results[(i // 2) % 3]
                    b = chess.Board(make_fen(i))
                    b.turn = chess.BLACK if (i // 6) % 2 else chess.WHITE
                    w.writerow([b.fen(), res, "12.3"])
            tr1, va1, st1 = prep.sample_outcome_csv(
                csv_path, 60, 30, 3, 10.0, 1500.0, "stm", True, 20261213)
            tr2, va2, _ = prep.sample_outcome_csv(
                csv_path, 60, 30, 3, 10.0, 1500.0, "stm", True, 20261213)
            self.assertEqual(tr1, tr2)
            self.assertEqual(va1, va2)
            self.assertEqual(len(tr1), 60)
            self.assertEqual(len(va1), 30)
            self.assertEqual(st1["train_strata"], [10] * 6)
            self.assertEqual(st1["valid_strata"], [5] * 6)
            tr_keys = {prep.position_key(f) for f, _, _ in tr1}
            va_keys = {prep.position_key(f) for f, _, _ in va1}
            self.assertFalse(tr_keys & va_keys)

    def test_shard_writer_npz_schema(self):
        samples = [(make_fen(i), float(i * 10), float(i % 3) * 0.5) for i in range(10)]
        with tempfile.TemporaryDirectory() as tmp:
            out = os.path.join(tmp, "outcome_train.npz")
            paths = prep.write_halfkp_shards(
                samples, out, workers=1, shard_size=4, include_fens=False,
                meta={"eval_scale": 10.0, "cp_clip": 1500.0, "split": "train"})
            self.assertEqual(len(paths), 3)
            total = 0
            for p in paths:
                with np.load(p) as z:
                    n = int(z["n"])
                    total += n
                    self.assertLessEqual(n, 4)
                    self.assertNotIn("y", z.files)
                    self.assertIn("y_cp", z.files)
                    self.assertIn("y_res", z.files)
                    meta = json.loads(str(z["meta_json"]))
                    self.assertEqual(meta["eval_scale"], 10.0)
                    self.assertEqual(meta["cp_clip"], 1500.0)
                    b = chess.Board(samples[total - n][0])
                    _, exp_stm = feature_indices_for_color(b, b.turn)
                    self.assertEqual(list(z["idx_stm"][0, :z["cnt_stm"][0]]), exp_stm)
            self.assertEqual(total, 10)

    def test_legacy_cp_mode_still_writes_y(self):
        with tempfile.TemporaryDirectory() as tmp:
            csv_path = os.path.join(tmp, "in.csv")
            out_path = os.path.join(tmp, "legacy.npz")
            with open(csv_path, "w", newline="", encoding="utf-8") as fh:
                w = csv.writer(fh)
                w.writerow(["fen", "eval_cp"])
                w.writerow([make_fen(0), "25.5"])
                w.writerow([make_fen(1), "-10.0"])
            import subprocess
            import sys
            rc = subprocess.run([
                sys.executable, os.path.abspath(prep.__file__),
                "--csv", csv_path, "--out", out_path, "--workers", "1",
            ], check=False).returncode
            self.assertEqual(rc, 0)
            with np.load(out_path) as z:
                self.assertIn("y", z.files)
                self.assertAlmostEqual(float(z["y"][0]), 25.5, places=4)


if __name__ == "__main__":
    unittest.main()
