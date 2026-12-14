#!/usr/bin/env python3
"""Unit testy T2 fail-fast sond na znamych sieťach (stdlib unittest)."""

from __future__ import annotations

import contextlib
import io
import os
import struct
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

import chess
import numpy as np

THIS_DIR = Path(__file__).resolve().parent
if str(THIS_DIR) not in sys.path:
    sys.path.insert(0, str(THIS_DIR))

import t2_failfast_probes as probes  # noqa: E402
from halfkp_features import feature_indices_for_color  # noqa: E402
from nnue3_oracle import NNUE3, eval_stm_batch  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]
SRC_NET = ROOT / "scratch/distill_h512_ep2_cp.nnue"


def write_toy_nnue(path: Path, H: int = 8, shift_acc: int = 5, shift_out: int = 5,
                   b1s=None, b1o=None, w1s=None, w1o=None,
                   b2: int = 0, w2s=None, w2o=None) -> Path:
    """Zapise minimalny platny v3 HalfKP subor s malym H (rychle synteticke testy)."""
    rng = np.random.default_rng(42)
    b1s = np.zeros(H, dtype=np.int16) if b1s is None else np.asarray(b1s, dtype=np.int16)
    b1o = np.zeros(H, dtype=np.int16) if b1o is None else np.asarray(b1o, dtype=np.int16)
    w1s = (rng.integers(-128, 128, size=(40960, H), dtype=np.int16)
           if w1s is None else np.asarray(w1s, dtype=np.int16))
    w1o = (rng.integers(-128, 128, size=(40960, H), dtype=np.int16)
           if w1o is None else np.asarray(w1o, dtype=np.int16))
    w2s = rng.integers(-64, 64, size=H, dtype=np.int16) if w2s is None else np.asarray(w2s, dtype=np.int16)
    w2o = rng.integers(-64, 64, size=H, dtype=np.int16) if w2o is None else np.asarray(w2o, dtype=np.int16)
    blob = b"".join([
        struct.pack("<8I", 0x45554E4E, 3, 1, 0, 40960, H, shift_acc, shift_out),
        b1s.astype("<i2").tobytes(),
        b1o.astype("<i2").tobytes(),
        w1s.astype("i1").tobytes(),
        w1o.astype("i1").tobytes(),
        struct.pack("<i", b2),
        w2s.astype("<i2").tobytes(),
        w2o.astype("<i2").tobytes(),
    ])
    path.write_bytes(blob)
    return path


def make_quiet_positions(n: int, seed: int = 7) -> list[chess.Board]:
    rng = np.random.default_rng(seed)
    boards: list[chess.Board] = []
    b = chess.Board()
    while len(boards) < n:
        moves = list(b.legal_moves)
        if not moves or b.is_game_over():
            b = chess.Board()
            continue
        b.push(moves[int(rng.integers(0, len(moves)))])
        if not b.is_check() and len(boards) < n:
            boards.append(b.copy())
        if b.ply() > 80:
            b = chess.Board()
    return boards


def write_valid_npz(path: Path, net: NNUE3, boards: list[chess.Board],
                    y_cp: np.ndarray | None = None, corrupt_features: bool = False) -> Path:
    fens, idx_stm, cnt_stm, idx_opp, cnt_opp = [], [], [], [], []
    for b in boards:
        fens.append(b.fen())
        _, stm = feature_indices_for_color(b, b.turn)
        _, opp = feature_indices_for_color(b, not b.turn)
        if corrupt_features and stm:
            stm = [0] + stm[1:]
        row_s = np.full(64, -1, dtype=np.int32)
        row_o = np.full(64, -1, dtype=np.int32)
        row_s[:len(stm)] = stm
        row_o[:len(opp)] = opp
        idx_stm.append(row_s)
        idx_opp.append(row_o)
        cnt_stm.append(len(stm))
        cnt_opp.append(len(opp))
    if y_cp is None:
        y_cp = eval_stm_batch(net, boards).astype(np.float32)
    np.savez_compressed(
        path,
        fens=np.array(fens, dtype="U80"),
        y_cp=np.asarray(y_cp, dtype=np.float32),
        idx_stm=np.array(idx_stm, dtype=np.int32),
        cnt_stm=np.array(cnt_stm, dtype=np.uint8),
        idx_opp=np.array(idx_opp, dtype=np.int32),
        cnt_opp=np.array(cnt_opp, dtype=np.uint8),
    )
    return path


@unittest.skipUnless(SRC_NET.exists(), "source distill net missing")
class TestFailfastProbes(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.net = NNUE3(str(SRC_NET))

    def test_material_and_startpos_on_source_net(self):
        net = self.net
        self.assertTrue(probes.probe_material(net)[1], probes.probe_material(net)[2])
        self.assertTrue(probes.probe_startpos(net)[1], probes.probe_startpos(net)[2])
        st = probes.probe_startpos(net)
        self.assertIn("oracle_startpos=59", st[2])

    def test_startpos_window_rejects_out_of_band(self):
        self.assertFalse(probes.check_startpos_value(100)[1])
        self.assertFalse(probes.check_startpos_value(28)[1])
        self.assertTrue(probes.check_startpos_value(29)[1])
        self.assertTrue(probes.check_startpos_value(89)[1])

    def test_rmse_exact_on_matching_predictions(self):
        with self.assertRaises(FileNotFoundError):
            probes.probe_rmse(self.net, "/nonexistent/valid.npz")

    def test_report_aggregation_stops_on_any_failure(self):
        results = [("a", True, "ok"), ("b", False, "bad")]
        ok, summary = probes.summarize(results)
        self.assertFalse(ok)
        self.assertIn("b", summary)
        self.assertIn("FAIL", summary)


class TestSyntheticProbes(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.tmp_path = Path(self.tmp.name)
        self.net = NNUE3(str(write_toy_nnue(self.tmp_path / "toy.nnue", H=8)))
        self.boards = make_quiet_positions(80)
        self.npz = write_valid_npz(self.tmp_path / "valid.npz", self.net, self.boards)

    def test_rmse_exact_on_synthetic_npz(self):
        name, ok, detail = probes.probe_rmse(self.net, str(self.npz), max_samples=64, max_rmse=0.5)
        self.assertTrue(ok, detail)
        self.assertEqual(name, "rmse")
        self.assertIn("rmse_cp=0.000", detail)

    def test_rmse_detects_feature_board_mismatch(self):
        bad = write_valid_npz(self.tmp_path / "bad_feat.npz", self.net, self.boards,
                              corrupt_features=True)
        _, ok, detail = probes.probe_rmse(self.net, str(bad), max_samples=64, max_rmse=1e9)
        self.assertFalse(ok)
        self.assertIn("NPZ feature forward != board oracle forward", detail)

    def test_rmse_rejects_too_few_quiet_rows(self):
        _, ok, detail = probes.probe_rmse(self.net, str(self.npz), max_samples=100, max_rmse=1e9)
        self.assertFalse(ok)
        self.assertIn("lenoquiet_rows=80 < 100", detail)

    def test_rmse_enforces_threshold(self):
        shifted = write_valid_npz(self.tmp_path / "shifted.npz", self.net, self.boards,
                                  y_cp=np.full(len(self.boards), 100.0, dtype=np.float32))
        _, ok, detail = probes.probe_rmse(self.net, str(shifted), max_samples=64, max_rmse=46.0)
        self.assertFalse(ok)
        self.assertIn("max=46.0", detail)

    def test_capacity_passes_on_unsaturated_net(self):
        name, ok, detail = probes.probe_capacity(self.net, str(self.npz), max_samples=32)
        self.assertTrue(ok, detail)
        self.assertEqual(name, "capacity")
        self.assertIn("sat_high_pct=0.000", detail)

    def test_capacity_rejects_high_saturation(self):
        H = 8
        sat_net = NNUE3(str(write_toy_nnue(
            self.tmp_path / "sat.nnue", H=H,
            b1s=np.full(H, 32000, dtype=np.int16),
            b1o=np.full(H, 32000, dtype=np.int16),
        )))
        _, ok, detail = probes.probe_capacity(sat_net, str(self.npz), max_samples=16)
        self.assertFalse(ok)
        self.assertIn("sat_high_pct=", detail)

    def test_capacity_rejects_dead_weights(self):
        H = 8
        dead_net = NNUE3(str(write_toy_nnue(
            self.tmp_path / "dead.nnue", H=H,
            w1s=np.zeros((40960, H), dtype=np.int16),
            w1o=np.zeros((40960, H), dtype=np.int16),
        )))
        _, ok, detail = probes.probe_capacity(dead_net, str(self.npz), max_samples=16)
        self.assertFalse(ok)
        self.assertIn("w1_nonzero_pct=0.000", detail)

    def test_startpos_rejects_wrong_architecture(self):
        _, ok, detail = probes.probe_startpos(self.net)
        self.assertFalse(ok)
        self.assertIn("H=8", detail)

    def test_material_rejects_impossible_mate_claim(self):
        bogus = [("mate1_w", chess.STARTING_FEN, 0)]
        with mock.patch.object(probes, "MATERIAL_FENS", bogus):
            _, ok, detail = probes.probe_material(self.net)
        self.assertFalse(ok)
        self.assertIn("nie je mate-in-1", detail)

    def test_material_rejects_weak_eval(self):
        H = 8
        zero_net = NNUE3(str(write_toy_nnue(
            self.tmp_path / "zero_w2.nnue", H=H,
            w2s=np.zeros(H, dtype=np.int16), w2o=np.zeros(H, dtype=np.int16),
        )))
        _, ok, detail = probes.probe_material(zero_net)
        self.assertFalse(ok)
        self.assertIn("KQvK_w=0", detail)

    def test_engine_oracle_parity_mocked(self):
        with tempfile.TemporaryDirectory() as tmp:
            net_path = str(write_toy_nnue(Path(tmp) / "net.nnue", H=8))
            net = NNUE3(net_path)
            with mock.patch.object(
                probes, "_eval_static_in_cwd",
                side_effect=lambda cwd, eng, fen: net.eval_stm(chess.Board(fen)),
            ):
                _, ok, detail = probes.probe_engine_oracle_parity("/bin/true", net_path)
            self.assertTrue(ok, detail)
            self.assertIn("bit_exact=3/3", detail)

            with mock.patch.object(probes, "_eval_static_in_cwd", return_value=123456):
                _, ok, detail = probes.probe_engine_oracle_parity("/bin/true", net_path)
            self.assertFalse(ok)
            self.assertIn("mismatch", detail)

    def test_write_temp_ini_pins_net_and_evalmode(self):
        with probes._write_temp_ini("relative/net.nnue", 2) as tmp_dir:
            ini = (tmp_dir / "chess.ini").read_text(encoding="utf-8")
            self.assertIn(f"nnue_file={os.path.abspath('relative/net.nnue')}", ini)
            self.assertIn("eval_mode=2", ini)
            self.assertTrue((tmp_dir / "chess.ini").exists())
        self.assertFalse(tmp_dir.exists())

    def test_em0_node_parity_mocked(self):
        with mock.patch.object(probes, "_depth_signature", return_value="score cp 12 nodes=100 pv=e2e4"):
            _, ok, detail = probes.probe_em0_node_parity("cand", "base")
            self.assertTrue(ok, detail)
        calls = iter(["score cp 12 nodes=100 pv=e2e4", "score cp 13 nodes=101 pv=e2e4"])
        with mock.patch.object(probes, "_depth_signature", side_effect=lambda *a: next(calls)):
            _, ok, detail = probes.probe_em0_node_parity("cand", "base")
            self.assertFalse(ok)
            self.assertIn("cand=", detail)

    def test_uci_depth_mocked(self):
        good = (["info depth 14 seldepth 20 score cp 30 nodes 500 pv f3g5"], "bestmove f3g5", "")
        with mock.patch.object(probes, "_uci_go_depth", return_value=good):
            _, ok, detail = probes.probe_uci_depth("/bin/true", "/tmp/net.nnue")
            self.assertTrue(ok, detail)
        for bad in (
            (["info depth 14 score cp 30"], "bestmove e2e4", "info depth 14 score cp 30"),
            (["info depth 13 score cp 30"], "bestmove f3g5", "info depth 13 score cp 30"),
            (["info string nnue load failed", "info depth 14 score cp 30"], "bestmove f3g5",
             "info string nnue load failed\ninfo depth 14 score cp 30"),
        ):
            with mock.patch.object(probes, "_uci_go_depth", return_value=bad):
                _, ok, _ = probes.probe_uci_depth("/bin/true", "/tmp/net.nnue")
                self.assertFalse(ok, bad)

    def test_acc_fuzz_mocked(self):
        ok_proc = subprocess.CompletedProcess(args=[], returncode=0, stdout="fuzz: PASS (1200 verify checks, 0 mismatches)\n")
        with mock.patch.object(probes.subprocess, "run", return_value=ok_proc) as run:
            _, ok, detail = probes.probe_acc_fuzz("net.nnue")
            self.assertTrue(ok, detail)
            self.assertEqual(run.call_args.kwargs["env"]["NNUE_FILE"], os.path.abspath("net.nnue"))
        bad_proc = subprocess.CompletedProcess(args=[], returncode=1, stdout="fuzz: FAIL - vfail=1\n")
        with mock.patch.object(probes.subprocess, "run", return_value=bad_proc):
            _, ok, _ = probes.probe_acc_fuzz("net.nnue")
            self.assertFalse(ok)

    def test_uci_go_depth_reads_bestmove_before_quit(self):
        fake = self.tmp_path / "fake_uci.py"
        fake.write_text(
            "#!/usr/bin/env python3\n"
            "import sys\n"
            "for line in sys.stdin:\n"
            "    cmd = line.strip()\n"
            "    if cmd == 'uci':\n"
            "        print('uciok', flush=True)\n"
            "    elif cmd.startswith('go '):\n"
            "        print('info depth 1 seldepth 1 score cp 20 nodes 10 pv e2e4', flush=True)\n"
            "        print('bestmove e2e4', flush=True)\n"
            "    elif cmd == 'quit':\n"
            "        break\n",
            encoding="utf-8",
        )
        fake.chmod(0o755)
        lines, best, _ = probes._uci_go_depth(str(fake), [], chess.STARTING_FEN, 1)
        self.assertEqual(best, "bestmove e2e4")
        self.assertTrue(any(ln.startswith("info depth 1 ") for ln in lines))

    def test_cli_exit_codes_and_report(self):
        argv = [
            "t2_failfast_probes.py",
            "--net", "net.nnue",
            "--valid-npz", "valid.npz",
            "--engine", "cand",
            "--baseline-engine", "base",
            "--out", str(self.tmp_path / "sub" / "report.txt"),
        ]
        passing = ("p", True, "ok")
        with mock.patch.object(sys, "argv", argv), \
                mock.patch.object(probes, "NNUE3", return_value=object()), \
                mock.patch.object(probes, "probe_material", return_value=passing), \
                mock.patch.object(probes, "probe_startpos", return_value=passing), \
                mock.patch.object(probes, "probe_rmse", return_value=passing), \
                mock.patch.object(probes, "probe_capacity", return_value=passing), \
                mock.patch.object(probes, "probe_engine_oracle_parity", return_value=passing), \
                mock.patch.object(probes, "probe_em0_node_parity", return_value=passing), \
                mock.patch.object(probes, "probe_acc_fuzz", return_value=passing), \
                mock.patch.object(probes, "probe_uci_depth", return_value=passing), \
                contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(probes.main(), 0)
            txt = (self.tmp_path / "sub" / "report.txt").read_text(encoding="utf-8")
            self.assertTrue(txt.endswith("FAILFAST: PASS\n"))

        with mock.patch.object(sys, "argv", argv), \
                mock.patch.object(probes, "NNUE3", return_value=object()), \
                mock.patch.object(probes, "probe_material", return_value=("material", False, "bad")), \
                mock.patch.object(probes, "probe_startpos", return_value=passing), \
                mock.patch.object(probes, "probe_rmse", return_value=passing), \
                mock.patch.object(probes, "probe_capacity", return_value=passing), \
                mock.patch.object(probes, "probe_engine_oracle_parity", return_value=passing), \
                mock.patch.object(probes, "probe_em0_node_parity", return_value=passing), \
                mock.patch.object(probes, "probe_acc_fuzz", return_value=passing), \
                mock.patch.object(probes, "probe_uci_depth", return_value=passing), \
                contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(probes.main(), 1)
            txt = (self.tmp_path / "sub" / "report.txt").read_text(encoding="utf-8")
            self.assertIn("FAILFAST: FAIL (failed=material)", txt)


if __name__ == "__main__":
    unittest.main()
