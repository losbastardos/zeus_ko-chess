#!/usr/bin/env python3
"""T2 fail-fast sondy pred SPRT (vsetky musia PASS)."""

from __future__ import annotations

import argparse
import contextlib
import math
import os
import random
import re
import subprocess
import sys
import tempfile
from pathlib import Path

import chess
import numpy as np

THIS_DIR = Path(__file__).resolve().parent
if str(THIS_DIR) not in sys.path:
    sys.path.insert(0, str(THIS_DIR))
ROOT = THIS_DIR.parents[1]

from nnue3_oracle import NNUE3, _np_weights, eval_stm_batch, net_stats  # noqa: E402

ProbeResult = tuple[str, bool, str]

MATERIAL_FENS = [
    ("KQvK_w", "7k/8/8/8/8/8/6Q1/6K1 w - - 0 25", 400),
    ("KQvK_b", "7k/8/8/8/8/8/6Q1/6K1 b - - 0 25", -400),
    ("KRvK_w", "7k/8/8/8/8/8/6R1/6K1 w - - 0 25", 200),
    ("KRvK_b", "7k/8/8/8/8/8/6R1/6K1 b - - 0 25", -200),
    ("mate1_w", "7k/8/6K1/8/8/8/6Q1/8 w - - 0 25", 300),
    ("mate1_b", "8/6q1/8/8/8/6k1/8/7K b - - 0 25", 300),
]
PARITY_FENS = [
    "r1bq1rk1/ppp2ppp/2np1n2/2b1p3/2B1P3/2NP1N2/PPP2PPP/R1BQ1RK1 w - - 0 25",
    "r2q1rk1/pp1bbppp/2n1pn2/2pp4/3P4/2PBPN2/PP1N1PPP/R2Q1RK1 b - - 0 26",
    "6k1/5ppp/8/8/8/8/5PPP/3R2K1 w - - 0 32",
]
NODE_FENS = [
    "r1bqkb1r/pppp1ppp/2n2n2/4p3/2B1P3/5N2/PPPP1PPP/RNBQK2R w KQkq - 4 4",
    "r3k2r/ppp2ppp/2n1bn2/3qp3/3P4/2N1PN2/PPQ2PPP/R3K2R w KQkq - 2 10",
    "8/2p5/3p4/1P5r/1K5k/8/4P3/8 w - - 0 1",
]


def check_startpos_value(val: int) -> ProbeResult:
    ok = 29 <= val <= 89
    return ("startpos", ok, f"oracle_startpos={val} window=[29,89]")


def probe_startpos(net: NNUE3) -> ProbeResult:
    st = net_stats(net)
    val = net.eval_stm(chess.Board())
    ok = (st["H"] == 512 and st["shift_acc"] == 5 and st["shift_out"] == 5
          and st["size_bytes"] == 41947172 and 29 <= val <= 89)
    return ("startpos", ok, f"oracle_startpos={val} H={st['H']} "
            f"shifts={st['shift_acc']}/{st['shift_out']} bytes={st['size_bytes']}")


def probe_material(net: NNUE3) -> ProbeResult:
    parts = []
    ok = True
    for name, fen, limit in MATERIAL_FENS:
        b = chess.Board(fen)
        val = net.eval_stm(b)
        if name.startswith("mate1"):
            has_mate = False
            for mv in list(b.legal_moves):
                b2 = b.copy()
                b2.push(mv)
                if b2.is_checkmate():
                    has_mate = True
                    break
            if not has_mate:
                return ("material", False, f"{name}: FEN nie je mate-in-1")
        passed = val >= limit if limit > 0 else val <= limit
        ok = ok and passed
        parts.append(f"{name}={val}(limit={'<' if limit < 0 else '>'}{limit})")
    return ("material", ok, " ".join(parts))


def _forward_from_features(net: NNUE3, idx_stm, cnt_stm, idx_opp, cnt_opp) -> np.ndarray:
    b1s, b1o, w1s, w1o, w2s, w2o = _np_weights(net)
    sa, so = net.shift_acc, net.shift_out
    out = np.empty(len(cnt_stm), dtype=np.int64)
    for i in range(len(cnt_stm)):
        zs = b1s + w1s[idx_stm[i, :int(cnt_stm[i])]].sum(axis=0, dtype=np.int32)
        zo = b1o + w1o[idx_opp[i, :int(cnt_opp[i])]].sum(axis=0, dtype=np.int32)
        hs = np.clip(zs >> sa, 0, 255).astype(np.int64)
        ho = np.clip(zo >> sa, 0, 255).astype(np.int64)
        out[i] = (hs @ w2s + ho @ w2o + int(net.b2)) >> so
    return out


def _select_quiet_rows(valid_npz: str, max_samples: int, seed: int = 20261213):
    with np.load(valid_npz) as z:
        fens = z["fens"]
        y_cp = z["y_cp"]
        idx_stm, cnt_stm = z["idx_stm"], z["cnt_stm"]
        idx_opp, cnt_opp = z["idx_opp"], z["cnt_opp"]
        cand = [i for i in range(len(y_cp))
                if abs(float(y_cp[i])) < 1500.0 and not chess.Board(str(fens[i])).is_check()]
    rng = random.Random(seed)
    rng.shuffle(cand)
    sel = np.array(sorted(cand[:max_samples]), dtype=np.int64)
    return ([str(fens[i]) for i in sel], y_cp[sel].astype(np.float64),
            idx_stm[sel], cnt_stm[sel], idx_opp[sel], cnt_opp[sel])


def probe_rmse(net: NNUE3, valid_npz: str, max_samples: int = 100000,
               max_rmse: float = 46.0) -> ProbeResult:
    if not os.path.exists(valid_npz):
        raise FileNotFoundError(valid_npz)
    fens, y_cp, idx_stm, cnt_stm, idx_opp, cnt_opp = _select_quiet_rows(valid_npz, max_samples)
    if len(fens) < max_samples:
        return ("rmse", False, f"lenoquiet_rows={len(fens)} < {max_samples}")
    pred = eval_stm_batch(net, [chess.Board(f) for f in fens]).astype(np.float64)
    # Bit-exaktna kontrola NPZ feature cesty voci board oracle na 64 vzorkach.
    feat_pred = _forward_from_features(net, idx_stm[:64], cnt_stm[:64], idx_opp[:64], cnt_opp[:64])
    if not np.array_equal(pred[:64].astype(np.int64), feat_pred):
        return ("rmse", False, "NPZ feature forward != board oracle forward")
    rmse = math.sqrt(float(np.mean((pred - y_cp) ** 2)))
    return ("rmse", rmse <= max_rmse, f"n={len(fens)} rmse_cp={rmse:.3f} max={max_rmse:.1f}")


def probe_capacity(net: NNUE3, valid_npz: str, max_samples: int = 20000) -> ProbeResult:
    st = net_stats(net)
    b1s, b1o, w1s, w1o, _, _ = _np_weights(net)
    with np.load(valid_npz) as z:
        n = min(len(z["cnt_stm"]), max_samples)
        idx_stm, cnt_stm = z["idx_stm"][:n], z["cnt_stm"][:n]
        idx_opp, cnt_opp = z["idx_opp"][:n], z["cnt_opp"][:n]
    low = high = total = 0
    for i in range(n):
        zs = b1s + w1s[idx_stm[i, :int(cnt_stm[i])]].sum(axis=0, dtype=np.int32)
        zo = b1o + w1o[idx_opp[i, :int(cnt_opp[i])]].sum(axis=0, dtype=np.int32)
        both = np.concatenate((zs >> net.shift_acc, zo >> net.shift_acc))
        low += int((both <= 0).sum())
        high += int((both >= 255).sum())
        total += int(both.size)
    if total == 0:
        return ("capacity", False, "empty dataset (0 neurons evaluated)")
    sat_low = 100.0 * low / total
    sat_high = 100.0 * high / total
    sat_any = sat_low + sat_high
    ok = (st["w1_nonzero_pct"] >= 50.0 and st["w1_absmax_q"] >= 100
          and sat_high <= 1.0 and sat_any <= 85.0)
    return ("capacity", ok, f"w1_nonzero_pct={st['w1_nonzero_pct']:.3f} "
            f"w1_absmax_q={st['w1_absmax_q']} sat_low_pct={sat_low:.3f} "
            f"sat_high_pct={sat_high:.3f} sat_any_pct={sat_any:.3f} n={n}")


@contextlib.contextmanager
def _write_temp_ini(net_path: str, eval_mode: int):
    with tempfile.TemporaryDirectory(prefix="t2-probe-ini-") as tmp_dir:
        ini = (
            "[engine]\nlanguage=en\nsearch_depth=10\nbook=\neco=\nbook_mode=0\n"
            f"eval_mode={eval_mode}\nthreads=1\nnnue_file={os.path.abspath(net_path)}\n"
            "syzygy=\ndebug=0\n"
        )
        Path(tmp_dir, "chess.ini").write_text(ini, encoding="utf-8")
        yield Path(tmp_dir)


def _eval_static_in_cwd(cwd: str, engine: str, fen: str) -> int:
    cmd = f"position fen {fen}\neval\nquit\n"
    proc = subprocess.run([os.path.abspath(engine), "--uci"], input=cmd, cwd=cwd,
                          capture_output=True, text=True, timeout=30)
    m = re.search(r"static_eval_stm=(-?\d+)", proc.stdout)
    if not m:
        raise RuntimeError(f"missing static_eval_stm: {proc.stdout}")
    return int(m.group(1))


def probe_engine_oracle_parity(engine: str, net_path: str) -> ProbeResult:
    net = NNUE3(net_path)
    with _write_temp_ini(net_path, 2) as tmp_dir:
        diffs = []
        for fen in PARITY_FENS:
            eng = _eval_static_in_cwd(str(tmp_dir), engine, fen)
            ora = net.eval_stm(chess.Board(fen))
            diffs.append(f"eng={eng}/ora={ora}")
            if eng != ora:
                return ("engine_oracle", False, "mismatch " + " ".join(diffs))
        start_uci = _eval_static_in_cwd(str(tmp_dir), engine, chess.STARTING_FEN)
    return ("engine_oracle", True, f"bit_exact={len(PARITY_FENS)}/{len(PARITY_FENS)} "
            f"(fullmove>20) uci_startpos_fallback={start_uci} (classic, nie NNUE dokaz)")


def _uci_go_depth(engine: str, setup_cmds: list[str], fen: str, depth: int) -> tuple[list[str], str, str]:
    """Interaktivny UCI beh — quit az PO bestmove (pipe quit by zabil search na 1. pollu)."""
    proc = subprocess.Popen([os.path.abspath(engine), "--uci"],
                            stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                            stderr=subprocess.STDOUT, text=True, bufsize=1)
    lines: list[str] = []
    try:
        assert proc.stdin is not None and proc.stdout is not None
        proc.stdin.write("uci\n")
        proc.stdin.flush()
        for _ in range(100):
            ln = proc.stdout.readline().strip()
            if ln == "uciok":
                break
        for c in setup_cmds + [f"position fen {fen}", f"go depth {depth}"]:
            proc.stdin.write(c + "\n")
        proc.stdin.flush()
        best = ""
        while True:
            ln = proc.stdout.readline()
            if not ln:
                break
            ln = ln.strip()
            lines.append(ln)
            if ln.startswith("bestmove "):
                best = ln
                break
        try:
            proc.stdin.write("quit\n")
            proc.stdin.flush()
        except BrokenPipeError:
            pass
        proc.wait(timeout=10)
    finally:
        if proc.poll() is None:
            proc.kill()
            proc.wait(timeout=3)
        if proc.stdin is not None:
            proc.stdin.close()
        if proc.stdout is not None:
            proc.stdout.close()
    return lines, best, "\n".join(lines)


def _depth_signature(engine: str, fen: str) -> str:
    lines, best, _ = _uci_go_depth(
        engine, ["setoption name EvalMode value 0", "setoption name OwnBook value false"], fen, 12)
    d12 = [ln for ln in lines if ln.startswith("info depth 12 ")]
    if not d12 or not best:
        raise RuntimeError(f"missing depth 12 info or bestmove: {lines[-5:]}")
    toks = d12[-1].split()
    idx_s = toks.index("score")
    idx_n = toks.index("nodes")
    idx_p = toks.index("pv")
    return f"{toks[idx_s]} {toks[idx_s+1]} {toks[idx_s+2]} nodes={toks[idx_n+1]} pv={' '.join(toks[idx_p+1:])}"


def probe_em0_node_parity(candidate: str, baseline: str) -> ProbeResult:
    for fen in NODE_FENS:
        a = _depth_signature(candidate, fen)
        b = _depth_signature(baseline, fen)
        if a != b:
            return ("em0_parity", False, f"{fen}: cand=[{a}] base=[{b}]")
    return ("em0_parity", True, f"identical score/nodes/pv on {len(NODE_FENS)} FENs at depth 12")


def probe_uci_depth(engine: str, net_path: str) -> ProbeResult:
    setup = [
        f"setoption name NnueFile value {os.path.abspath(net_path)}",
        "setoption name EvalMode value 2",
        "setoption name OwnBook value false",
    ]
    lines, best, out = _uci_go_depth(engine, setup, PARITY_FENS[0], 14)
    board = chess.Board(PARITY_FENS[0])
    legal_uci = {m.uci() for m in board.legal_moves}
    mv = best.split()[1] if len(best.split()) >= 2 else ""
    reached = any(ln.startswith("info depth 14 ") for ln in lines)
    ok = mv in legal_uci and "nnue load failed" not in out and reached
    return ("uci_depth", ok, f"bestmove={best} legal={mv in legal_uci} "
            f"reached_d14={reached} load_fail={'nnue load failed' in out}")


def probe_acc_fuzz(net_path: str) -> ProbeResult:
    env = dict(os.environ, NNUE_FILE=os.path.abspath(net_path))
    proc = subprocess.run(["sh", "tests/nnue_acc_fuzz.sh", "40", "8", "12345"],
                          cwd=str(ROOT), env=env, capture_output=True, text=True, timeout=1900)
    tail = " | ".join(proc.stdout.strip().splitlines()[-3:])
    return ("acc_fuzz", proc.returncode == 0 and "fuzz: PASS" in proc.stdout, tail)


def summarize(results: list[ProbeResult]) -> tuple[bool, str]:
    failed = [name for name, ok, _ in results if not ok]
    lines = [f"PROBE {name}: {'PASS' if ok else 'FAIL'} {detail}" for name, ok, detail in results]
    ok_all = not failed
    lines.append(f"FAILFAST: {'PASS' if ok_all else 'FAIL (failed=' + ','.join(failed) + ')'}")
    return ok_all, "\n".join(lines)


def main() -> int:
    ap = argparse.ArgumentParser(description="T2 fail-fast probes")
    ap.add_argument("--net", required=True)
    ap.add_argument("--valid-npz", required=True)
    ap.add_argument("--engine", default="./chess-static")
    ap.add_argument("--baseline-engine", default="/tmp/chess-t2-base-1713cd1")
    ap.add_argument("--out", required=True)
    args = ap.parse_args()

    net = NNUE3(args.net)
    results = [
        probe_material(net),
        probe_startpos(net),
        probe_rmse(net, args.valid_npz),
        probe_capacity(net, args.valid_npz),
        probe_engine_oracle_parity(args.engine, args.net),
        probe_em0_node_parity(args.engine, args.baseline_engine),
        probe_acc_fuzz(args.net),
        probe_uci_depth(args.engine, args.net),
    ]
    ok, summary = summarize(results)
    Path(args.out).parent.mkdir(parents=True, exist_ok=True)
    Path(args.out).write_text(f"net={os.path.abspath(args.net)}\n{summary}\n", encoding="utf-8")
    print(summary)
    return 0 if ok else 1


if __name__ == "__main__":
    raise SystemExit(main())
