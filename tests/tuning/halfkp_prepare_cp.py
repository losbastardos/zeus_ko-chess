#!/usr/bin/env python3
"""Priprava HalfKP datasetu (trainer-side only).

line closed 2026-10-27, kept for reference.

Vstup: CSV s polami fen + eval_cp alebo result.
Vystup: NPZ s kompaktnymi sparse featurami pre p0(STM) a p1(OPP).

2026-12-08: streaming rezim — dva prechody (count + fill priamo do poli),
ziadny zoznam fen v pamati; --workers pre paralelnu extrakciu featur.
Peak RAM ~ n*512B (idx pola), pre 69M pozicii treba shardovat vstup.

2026-12-13: --mode outcome — vyvazeny reservoir sampling podla (STM, vysledok),
deterministicky train/valid split cez blake2b kluca pozicie a zapis shardov
s cielmi y_cp + y_res.
"""

from __future__ import annotations

import argparse
import csv
import hashlib
import json
import multiprocessing as mp
import os
import random
import sys

import numpy as np

try:
    import chess
except Exception as exc:  # pragma: no cover
    print(f"error: python-chess required ({exc})", file=sys.stderr)
    raise SystemExit(2)

from halfkp_features import feature_indices_for_color


F_HALFKP = 2 * 64 * 5 * 64  # 40960
MAX_ACTIVE = 64  # bezpecna rezerva (typicky <=30)
RESULT_MAP: dict[str, float] = {"1-0": 1.0, "0-1": 0.0, "1/2-1/2": 0.5}


def parse_args() -> argparse.Namespace:
    p = argparse.ArgumentParser(description="Prepare HalfKP CP dataset (CSV -> NPZ)")
    p.add_argument("--csv", required=True, help="input CSV with columns fen + eval_cp/result")
    p.add_argument("--out", required=True, help="output NPZ path")
    p.add_argument("--max-positions", type=int, default=50000)
    p.add_argument("--cp-clip", type=float, default=2000.0)
    p.add_argument("--label-column", choices=["eval_cp", "result"], default="eval_cp")
    p.add_argument("--cp-label-perspective", choices=["stm", "white"], default="stm")
    p.add_argument("--workers", type=int, default=1,
                   help="paralelna extrakcia HalfKP featur (default 1 = sekvene)")
    p.add_argument("--mode", choices=["cp", "outcome"], default="cp")
    p.add_argument("--eval-scale", type=float, default=1.0)
    p.add_argument("--valid-out", default="")
    p.add_argument("--valid-positions", type=int, default=0)
    p.add_argument("--valid-mod", type=int, default=41)
    p.add_argument("--shard-size", type=int, default=0)
    p.add_argument("--balance", action="store_true")
    p.add_argument("--seed", type=int, default=20261213)
    return p.parse_args()


def _feat(row):
    """Worker: (fen, yv) -> (yv, stm_idx, opp_idx)."""
    fen, yv = row
    b = chess.Board(fen)
    _, stm = feature_indices_for_color(b, b.turn)
    _, opp = feature_indices_for_color(b, not b.turn)
    return yv, stm, opp


def count_rows(path: str, max_positions: int) -> int:
    with open(path, "rb") as f:
        n = sum(1 for _ in f)
    n = max(0, n - 1)  # hlavicka
    if max_positions > 0:
        n = min(n, max_positions)
    return n


def main() -> int:
    args = parse_args()

    if args.mode == "outcome":
        train_samples, valid_samples, stats = sample_outcome_csv(
            args.csv, args.max_positions, args.valid_positions, args.valid_mod,
            args.eval_scale, args.cp_clip, args.cp_label_perspective,
            args.balance, args.seed)
        print(f"sampled: train={len(train_samples)} valid={len(valid_samples)} "
              f"train_strata={stats['train_strata']} valid_strata={stats['valid_strata']}", flush=True)
        meta = {
            "format": "halfkp_outcome_v1",
            "source_csv": os.path.abspath(args.csv),
            "eval_scale": args.eval_scale,
            "cp_clip": args.cp_clip,
            "cp_perspective": args.cp_label_perspective,
            "valid_mod": args.valid_mod,
            "seed": args.seed,
            "balance": args.balance,
            "target_formula": "0.75*y_cp + 0.25*((y_res-0.5)*600)",
            "stats": stats,
        }
        train_meta = dict(meta, split="train")
        write_halfkp_shards(train_samples, args.out, args.workers,
                            args.shard_size, False, train_meta)
        if args.valid_out:
            valid_meta = dict(meta, split="valid")
            write_halfkp_shards(valid_samples, args.valid_out, args.workers,
                                0, True, valid_meta)
        return 0

    n_est = count_rows(args.csv, args.max_positions)
    if n_est == 0:
        print("error: empty dataset after parsing/filtering", file=sys.stderr)
        return 2
    print(f"rows: {n_est}", flush=True)

    idx_stm = np.full((n_est, MAX_ACTIVE), -1, dtype=np.int32)
    idx_opp = np.full((n_est, MAX_ACTIVE), -1, dtype=np.int32)
    cnt_stm = np.zeros(n_est, dtype=np.uint8)
    cnt_opp = np.zeros(n_est, dtype=np.uint8)
    y = np.zeros(n_est, dtype=np.float32)

    def row_iter():
        sent = 0
        with open(args.csv, "r", encoding="utf-8") as f:
            for row in csv.DictReader(f):
                try:
                    fen = row["fen"]
                except Exception:
                    continue

                stm_black = fen.split()[1] == "b"

                if args.label_column == "eval_cp":
                    try:
                        cp = float(row["eval_cp"])
                    except Exception:
                        continue
                    if args.cp_label_perspective == "white" and stm_black:
                        cp = -cp
                    if args.cp_clip > 0:
                        cp = max(-args.cp_clip, min(args.cp_clip, cp))
                    yv = cp
                else:
                    try:
                        # result je white-perspective; pre STM ho treba
                        # preklopit pre cierneho na tahu.
                        rv = float(row["result"])
                    except Exception:
                        continue
                    yv = (1.0 - rv) if stm_black else rv

                yield fen, yv
                sent += 1
                if args.max_positions > 0 and sent >= args.max_positions:
                    break

    filled = 0
    if args.workers > 1:
        ctx = mp.get_context("fork")
        with ctx.Pool(args.workers) as pool:
            for yv, stm, opp in pool.imap(_feat, row_iter(), chunksize=256):
                filled = _fill(idx_stm, idx_opp, cnt_stm, cnt_opp, y, filled, yv, stm, opp)
                if filled % 500000 == 0:
                    print(f"prepare: {filled}", flush=True)
    else:
        for row in row_iter():
            yv, stm, opp = _feat(row)
            filled = _fill(idx_stm, idx_opp, cnt_stm, cnt_opp, y, filled, yv, stm, opp)
            if filled % 500000 == 0:
                print(f"prepare: {filled}", flush=True)

    if filled == 0:
        print("error: empty dataset after parsing/filtering", file=sys.stderr)
        return 2

    # slice je view (prva dimenzia), ziadna kopia
    idx_stm = idx_stm[:filled]
    idx_opp = idx_opp[:filled]
    cnt_stm = cnt_stm[:filled]
    cnt_opp = cnt_opp[:filled]
    y = y[:filled]

    np.savez_compressed(
        args.out,
        idx_stm=idx_stm,
        idx_opp=idx_opp,
        cnt_stm=cnt_stm,
        cnt_opp=cnt_opp,
        y=y,
        F=np.int32(F_HALFKP),
        n=np.int32(filled),
    )

    print(f"prepared: {args.out}")
    print(f"positions={filled}")
    print(f"active_mean_stm={float(cnt_stm.mean()):.3f} active_mean_opp={float(cnt_opp.mean()):.3f}")
    print(f"target_std={float(y.std()):.3f}")
    return 0


def _fill(idx_stm, idx_opp, cnt_stm, cnt_opp, y, i, yv, stm, opp) -> int:
    if len(stm) > MAX_ACTIVE or len(opp) > MAX_ACTIVE:
        raise SystemExit(f"error: active feature overflow at row {i} "
                         f"(stm={len(stm)} opp={len(opp)})")
    y[i] = yv
    cnt_stm[i] = len(stm)
    cnt_opp[i] = len(opp)
    if stm:
        idx_stm[i, : len(stm)] = np.asarray(stm, dtype=np.int32)
    if opp:
        idx_opp[i, : len(opp)] = np.asarray(opp, dtype=np.int32)
    return i + 1


def parse_pgn_result(result: str, stm_black: bool) -> float:
    rv = RESULT_MAP.get((result or "").strip())
    if rv is None:
        raise ValueError(f"unsupported PGN result: {result!r}")
    return 1.0 - rv if stm_black else rv


def position_key(fen: str) -> str:
    # Prve 4 FEN polia = board, turn, castling, ep (zhodne s board.fen(en_passant="fen")).
    return " ".join(fen.split()[:4])


def is_valid_key(fen: str, valid_mod: int) -> bool:
    h = int.from_bytes(
        hashlib.blake2b(position_key(fen).encode("utf-8"), digest_size=8).digest(),
        "little")
    return (h % valid_mod) == 0


def stratum_index(stm_black: bool, y_res: float) -> int:
    res_idx = 0 if y_res == 0.0 else (1 if y_res == 0.5 else 2)
    return (3 if stm_black else 0) + res_idx


def parse_outcome_row(row: dict, eval_scale: float, cp_clip: float,
                      cp_perspective: str) -> tuple[str, float, float] | None:
    fen = (row.get("fen") or "").strip()
    parts = fen.split()
    if len(parts) < 4 or parts[1] not in ("w", "b"):
        return None
    stm_black = parts[1] == "b"
    try:
        y_res = parse_pgn_result(row.get("result", ""), stm_black)
        cp = float(row["eval_cp"]) * eval_scale
    except (KeyError, TypeError, ValueError):
        return None
    if cp_perspective == "white" and stm_black:
        cp = -cp
    if cp_clip > 0:
        cp = max(-cp_clip, min(cp_clip, cp))
    return fen, float(cp), float(y_res)


def sample_outcome_csv(csv_path: str, train_quota: int, valid_quota: int,
                       valid_mod: int, eval_scale: float, cp_clip: float,
                       cp_perspective: str, balance: bool, seed: int,
                       ) -> tuple[list[tuple[str, float, float]], list[tuple[str, float, float]], dict]:
    train_per = [train_quota // 6] * 6
    for s in range(train_quota % 6):
        train_per[s] += 1
    valid_per = [valid_quota // 6] * 6
    for s in range(valid_quota % 6):
        valid_per[s] += 1

    rng = random.Random(seed)
    train_res: list[list[tuple[str, float, float]]] = [[] for _ in range(6)]
    valid_res: list[list[tuple[str, float, float]]] = [[] for _ in range(6)]
    train_seen = [0] * 6
    valid_seen = [0] * 6

    with open(csv_path, "r", encoding="utf-8", newline="") as f:
        for row in csv.DictReader(f):
            parsed = parse_outcome_row(row, eval_scale, cp_clip, cp_perspective)
            if parsed is None:
                continue
            fen, y_cp, y_res = parsed
            stm_black = fen.split()[1] == "b"
            s = stratum_index(stm_black, y_res)
            is_val = is_valid_key(fen, valid_mod) if valid_mod > 0 else False
            if is_val and valid_quota <= 0:
                continue
            res = valid_res if is_val else train_res
            seen = valid_seen if is_val else train_seen
            quota = (valid_per if is_val else train_per)[s]
            seen[s] += 1
            if len(res[s]) < quota:
                res[s].append((fen, y_cp, y_res))
            elif balance:
                j = rng.randrange(seen[s])
                if j < quota:
                    res[s][j] = (fen, y_cp, y_res)

    train = [item for bucket in train_res for item in bucket]
    valid = [item for bucket in valid_res for item in bucket]
    rng.shuffle(train)
    rng.shuffle(valid)
    stats = {
        "train_seen": train_seen,
        "valid_seen": valid_seen,
        "train_strata": [len(b) for b in train_res],
        "valid_strata": [len(b) for b in valid_res],
    }
    return train, valid, stats


def _save_outcome_npz(path: str, chunk: list[tuple[str, float, float]],
                      workers: int, include_fens: bool, meta: dict) -> None:
    n = len(chunk)
    idx_stm = np.full((n, MAX_ACTIVE), -1, dtype=np.int32)
    idx_opp = np.full((n, MAX_ACTIVE), -1, dtype=np.int32)
    cnt_stm = np.zeros(n, dtype=np.uint8)
    cnt_opp = np.zeros(n, dtype=np.uint8)
    y_cp = np.zeros(n, dtype=np.float32)
    y_res = np.zeros(n, dtype=np.float32)

    rows = [(fen, (y_cp_v, y_res_v)) for fen, y_cp_v, y_res_v in chunk]
    if workers > 1:
        ctx = mp.get_context("fork")
        with ctx.Pool(workers) as pool:
            results = pool.imap(_feat_outcome, rows, chunksize=256)
            for i, (yv_pair, stm, opp) in enumerate(results):
                _fill_outcome(idx_stm, idx_opp, cnt_stm, cnt_opp, y_cp, y_res, i, yv_pair, stm, opp)
    else:
        for i, row in enumerate(rows):
            yv_pair, stm, opp = _feat_outcome(row)
            _fill_outcome(idx_stm, idx_opp, cnt_stm, cnt_opp, y_cp, y_res, i, yv_pair, stm, opp)

    fens_arr = np.array([r[0] for r in chunk], dtype="U80") if include_fens else np.array([], dtype="U80")
    np.savez_compressed(
        path,
        idx_stm=idx_stm,
        idx_opp=idx_opp,
        cnt_stm=cnt_stm,
        cnt_opp=cnt_opp,
        y_cp=y_cp,
        y_res=y_res,
        fens=fens_arr,
        F=np.int32(F_HALFKP),
        n=np.int32(n),
        meta_json=np.array(json.dumps(meta, sort_keys=True)),
    )


def _feat_outcome(row):
    fen, yv_pair = row
    b = chess.Board(fen)
    _, stm = feature_indices_for_color(b, b.turn)
    _, opp = feature_indices_for_color(b, not b.turn)
    return yv_pair, stm, opp


def _fill_outcome(idx_stm, idx_opp, cnt_stm, cnt_opp, y_cp, y_res, i, yv_pair, stm, opp) -> None:
    if len(stm) > MAX_ACTIVE or len(opp) > MAX_ACTIVE:
        raise SystemExit(f"error: active feature overflow at row {i} "
                         f"(stm={len(stm)} opp={len(opp)})")
    y_cp[i], y_res[i] = yv_pair
    cnt_stm[i] = len(stm)
    cnt_opp[i] = len(opp)
    if stm:
        idx_stm[i, : len(stm)] = np.asarray(stm, dtype=np.int32)
    if opp:
        idx_opp[i, : len(opp)] = np.asarray(opp, dtype=np.int32)


def write_halfkp_shards(samples: list[tuple[str, float, float]], out_path: str,
                        workers: int, shard_size: int, include_fens: bool,
                        meta: dict) -> list[str]:
    if not samples:
        raise SystemExit("error: empty dataset after parsing/filtering")
    os.makedirs(os.path.dirname(os.path.abspath(out_path)), exist_ok=True)
    if shard_size <= 0:
        shard_size = len(samples)
    shard_count = (len(samples) + shard_size - 1) // shard_size
    written: list[str] = []
    base, ext = os.path.splitext(out_path)
    for si in range(shard_count):
        chunk = samples[si * shard_size : (si + 1) * shard_size]
        path = out_path if shard_count == 1 and shard_size == len(samples) else f"{base}_shard{si + 1:02d}{ext}"
        shard_meta = dict(meta, shard_index=si + 1, shard_count=shard_count,
                          max_shard_size=shard_size, n=len(chunk))
        _save_outcome_npz(path, chunk, workers, include_fens, shard_meta)
        print(f"prepared: {path} positions={len(chunk)}", flush=True)
        written.append(path)
    return written


if __name__ == "__main__":
    raise SystemExit(main())
