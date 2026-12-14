#!/usr/bin/env python3
"""Unit testy warm-startu, fixnych shiftov a oracle parity (stdlib unittest)."""

from __future__ import annotations

import os
import struct
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

import chess
import numpy as np

import nnue3_oracle as oracle
import nnue_train3_halfkp as trainer
from halfkp_features import feature_indices_for_color

ROOT = Path(__file__).resolve().parents[2]
SRC_NET = ROOT / "scratch/distill_h512_ep2_cp.nnue"

FENS = [
    chess.STARTING_FEN,
    "r1bqkb1r/pppp1ppp/2n2n2/4p3/2B1P3/5N2/PPPP1PPP/RNBQK2R w KQkq - 4 24",
    "r3k2r/ppp2ppp/2n1bn2/3qp3/3P4/2N1PN2/PPQ2PPP/R3K2R b KQkq - 2 25",
    "8/2p5/3p4/1P5r/1K5k/8/4P3/8 w - - 0 30",
    "7k/8/8/8/8/8/6Q1/6K1 w - - 0 25",
    "7k/8/8/8/8/8/6Q1/6K1 b - - 0 25",
    "8/6q1/8/8/8/6k1/8/7K b - - 0 25",
    "7k/6Q1/6K1/8/8/8/8/8 b - - 0 25",
]


@unittest.skipUnless(SRC_NET.exists(), "source distill net missing")
class TestWarmstart(unittest.TestCase):
    def test_combine_target_formula(self):
        y_cp = np.array([100.0, -200.0, 0.0], dtype=np.float32)
        y_res = np.array([1.0, 0.0, 0.5], dtype=np.float32)
        out = trainer.combine_target(y_cp, y_res)
        np.testing.assert_allclose(out, [150.0, -225.0, 0.0], rtol=0, atol=1e-5)
        with self.assertRaises(ValueError):
            trainer.combine_target(y_cp, np.array([0.3, 0.5, 1.0], dtype=np.float32))

    def test_dequant_requant_roundtrip_is_byte_exact(self):
        w, sa, so = trainer.load_v3_dequant(str(SRC_NET))
        self.assertEqual((sa, so), (5, 5))
        self.assertEqual(w["W1s"].shape, (40960, 512))
        with tempfile.TemporaryDirectory() as tmp:
            out = os.path.join(tmp, "roundtrip.nnue")
            trainer.export_v3(out, 40960, 512, sa, so,
                              w["W1s"], w["W1o"], w["b1s"], w["b1o"],
                              w["W2s"], w["W2o"], float(w["b2"]))
            self.assertEqual(Path(out).read_bytes(), SRC_NET.read_bytes())

    def test_warmstart_float_forward_close_to_int_oracle(self):
        w, sa, so = trainer.load_v3_dequant(str(SRC_NET))
        net = oracle.NNUE3(str(SRC_NET))
        self.assertEqual(oracle.NNUE3(str(SRC_NET)).eval_stm(chess.Board()), 59)
        diffs = []
        for fen in FENS:
            b = chess.Board(fen)
            _, stm = feature_indices_for_color(b, b.turn)
            _, opp = feature_indices_for_color(b, not b.turn)
            zs = trainer.forward_sparse(w["W1s"], w["b1s"], np.array([stm], dtype=np.int32), np.array([len(stm)], dtype=np.uint8))
            zo = trainer.forward_sparse(w["W1o"], w["b1o"], np.array([opp], dtype=np.int32), np.array([len(opp)], dtype=np.uint8))
            # engine robí pred W2 aritmeticky shift acc >> shift_acc (= floor(zs))
            hs = np.clip(np.floor(zs), 0.0, 255.0)
            ho = np.clip(np.floor(zo), 0.0, 255.0)
            ev = float((hs @ w["W2s"] + ho @ w["W2o"] + w["b2"])[0])
            diffs.append(abs(ev - net.eval_stm(b)))
        self.assertLessEqual(max(diffs), 2.0)

    def test_oracle_batch_matches_scalar_bit_exact(self):
        net = oracle.NNUE3(str(SRC_NET))
        boards = [chess.Board(f) for f in FENS]
        batch = oracle.eval_stm_batch(net, boards)
        scalar = [net.eval_stm(b) for b in boards]
        self.assertEqual(batch.tolist(), scalar)
        st = oracle.net_stats(net)
        self.assertEqual((st["H"], st["shift_acc"], st["shift_out"]), (512, 5, 5))
        self.assertGreaterEqual(st["w1_nonzero_pct"], 50.0)

    def test_one_epoch_warmstart_cli_keeps_fixed_shifts(self):
        rng = np.random.default_rng(7)
        with tempfile.TemporaryDirectory() as tmp:
            npz = os.path.join(tmp, "toy.npz")
            valid = os.path.join(tmp, "valid.npz")
            n = 64
            idx = rng.integers(0, 40960, size=(n, 20), dtype=np.int32)
            cnt = np.full(n, 20, dtype=np.uint8)
            y_cp = rng.normal(0, 100, size=n).astype(np.float32)
            y_res = np.array([1.0, 0.5, 0.0] * (n // 3 + 1), dtype=np.float32)[:n]
            for path in (npz, valid):
                np.savez_compressed(path, idx_stm=idx, idx_opp=idx, cnt_stm=cnt,
                                    cnt_opp=cnt, y_cp=y_cp, y_res=y_res,
                                    F=np.int32(40960), n=np.int32(n))
            out = os.path.join(tmp, "out.nnue")
            report = os.path.join(tmp, "report.txt")
            cmd = [
                sys.executable, str(ROOT / "tests/tuning/nnue_train3_halfkp.py"),
                "--npz", npz, "--valid-npz", valid, "--init-nnue", str(SRC_NET),
                "--fixed-shifts", "--target-mode", "outcome", "--hidden", "512",
                "--epochs", "1", "--batch", "32", "--lr", "1e-3", "--l2", "0",
                "--scale", "1.0", "--fail-fast-ratio", "0", "--gate-pass", "100.0",
                "--out", out, "--report", report,
                "--curve", os.path.join(tmp, "curve.tsv"),
            ]
            proc = subprocess.run(cmd, capture_output=True, text=True)
            self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
            net = oracle.NNUE3(out)
            self.assertEqual((net.H, net.shift_acc, net.shift_out), (512, 5, 5))
            txt = Path(report).read_text(encoding="utf-8")
            self.assertIn("target_mode=outcome", txt)
            self.assertIn("shift_acc=5", txt)
            self.assertIn("shift_out=5", txt)

    def test_fuzz_script_sends_nnuefile_before_evalmode(self):
        text = (ROOT / "tests/nnue_acc_fuzz.sh").read_text(encoding="utf-8")
        self.assertIn("NNUE_FILE", text)
        self.assertLess(text.index("setoption name NnueFile"),
                        text.index("setoption name EvalMode"))


def _write_sparse_toy_nnue(path: Path, H: int, w1s: np.ndarray, w1o: np.ndarray) -> Path:
    blob = b"".join([
        struct.pack("<8I", 0x45554E4E, 3, 1, 0, 40960, H, 5, 5),
        np.zeros(2 * H, dtype="<i2").tobytes(),
        w1s.astype("i1").tobytes(),
        w1o.astype("i1").tobytes(),
        struct.pack("<i", 0),
        np.zeros(2 * H, dtype="<i2").tobytes(),
    ])
    path.write_bytes(blob)
    return path


class TestNetStatsRegression(unittest.TestCase):
    def test_net_stats_abs_handles_int8_min_minus_128(self):
        with tempfile.TemporaryDirectory() as tmp:
            H = 4
            w1s = np.zeros((40960, H), dtype=np.int16)
            w1o = np.zeros((40960, H), dtype=np.int16)
            w1s[0, 0] = -128
            w1s[1, 1] = 127
            w1o[2, 2] = -128
            net = oracle.NNUE3(str(_write_sparse_toy_nnue(Path(tmp) / "neg128.nnue", H, w1s, w1o)))
            self.assertEqual(oracle.net_stats(net)["w1_absmax_q"], 128)

    def test_net_stats_abs_all_minus_128_not_zero(self):
        with tempfile.TemporaryDirectory() as tmp:
            H = 4
            w1s = np.zeros((40960, H), dtype=np.int16)
            w1o = np.zeros((40960, H), dtype=np.int16)
            w1s[:, :2] = -128
            w1o[:, :2] = -128
            net = oracle.NNUE3(str(_write_sparse_toy_nnue(Path(tmp) / "only_neg128.nnue", H, w1s, w1o)))
            st = oracle.net_stats(net)
            self.assertEqual(st["w1_absmax_q"], 128)
            self.assertAlmostEqual(st["w1_nonzero_pct"], 50.0)


if __name__ == "__main__":
    unittest.main()
