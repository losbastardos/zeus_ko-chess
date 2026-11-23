#!/usr/bin/env python3
import argparse
import re
import subprocess
import sys
from pathlib import Path
import chess

sys.path.insert(0, str(Path(__file__).resolve().parent))
from eval_bb_exact_check import collect_fens

ROOT = Path(__file__).resolve().parents[2]

def trunc24(x):
    return (1 if x >= 0 else -1) * (abs(x) // 24)

def attack_mask(board, sq, piece):
    if piece.piece_type not in (chess.BISHOP, chess.ROOK, chess.QUEEN):
        return board.attacks_mask(sq)
    directions = {
        chess.BISHOP: (7, 9, -7, -9),
        chess.ROOK: (1, 8, -1, -8),
        chess.QUEEN: (1, 7, 8, 9, -1, -7, -8, -9),
    }[piece.piece_type]
    mask = 0
    file, rank = chess.square_file(sq), chess.square_rank(sq)
    for delta in directions:
        df = 1 if delta in (1, 9, -7) else -1 if delta in (-1, 7, -9) else 0
        dr = 0 if delta in (1, -1) else 1 if delta > 0 else -1
        f, r = file + df, rank + dr
        while 0 <= f < 8 and 0 <= r < 8:
            target = chess.square(f, r)
            mask |= chess.BB_SQUARES[target]
            if board.occupied & chess.BB_SQUARES[target]:
                break
            f += df
            r += dr
    return mask

def counts(board):
    attacks = [0, 0]
    for sq, piece in board.piece_map().items():
        attacks[piece.color] |= attack_mask(board, sq, piece)
    out = []
    for color in (chess.WHITE, chess.BLACK):
        targets = board.occupied_co[color]
        targets &= ~board.pieces_mask(chess.PAWN, color)
        targets &= ~board.pieces_mask(chess.KING, color)
        attacked = targets & attacks[not color]
        hanging = attacked & ~attacks[color]
        defended = attacked & attacks[color]
        out.append((hanging.bit_count(), defended.bit_count()))
    return out

def run(binary, fens):
    commands = ["uci", "setoption name EvalMode value 0"]
    for fen in fens:
        commands += [f"position fen {fen}", "evaldiff", "eval"]
    commands += ["quit"]
    p = subprocess.run([binary, "--uci"], cwd=ROOT,
        input="\n".join(commands) + "\n", text=True,
        capture_output=True, check=True, timeout=300)
    rows = []
    for line in p.stdout.splitlines():
        m = re.search(r"evaldiff scan score=(-?\d+) mg=(-?\d+) eg=(-?\d+) phase=(\d+)", line)
        if m:
            rows.append(tuple(map(int, m.groups())))
    scores = [int(x) for x in re.findall(r"static_eval_white=(-?\d+)", p.stdout)]
    assert len(rows) == len(scores) == len(fens), (len(rows), len(scores), len(fens))
    return rows, scores

def expected(base_row, base_score, board, weights):
    _, mg, eg, phase = base_row
    hmg, heg, dmg, deg = weights
    hanging, defended = counts(board)[not board.turn]
    sign = -1 if board.turn == chess.WHITE else 1
    new_mg = mg + sign * (hanging * hmg + defended * dmg)
    new_eg = eg + sign * (hanging * heg + defended * deg)
    old_taper = trunc24(mg * phase + eg * (24 - phase))
    new_taper = trunc24(new_mg * phase + new_eg * (24 - phase))
    return base_score - old_taper + new_taper

def main():
    p = argparse.ArgumentParser()
    p.add_argument("baseline")
    p.add_argument("candidate")
    p.add_argument("--hanging-mg", type=int, required=True)
    p.add_argument("--hanging-eg", type=int, required=True)
    p.add_argument("--defended-mg", type=int, required=True)
    p.add_argument("--defended-eg", type=int, required=True)
    p.add_argument("--limit", type=int, default=200)
    a = p.parse_args()
    fens = collect_fens()[:a.limit]
    base_rows, base_scores = run(a.baseline, fens)
    _, candidate_scores = run(a.candidate, fens)
    weights = (a.hanging_mg, a.hanging_eg, a.defended_mg, a.defended_eg)
    diffs = []
    for fen, row, old, new in zip(fens, base_rows, base_scores, candidate_scores):
        want = expected(row, old, chess.Board(fen), weights)
        if new != want:
            diffs.append((fen, old, new, want, counts(chess.Board(fen))[not chess.Board(fen).turn]))
    for row in diffs[:10]:
        print("DIFF", row)
    print(f"cases={len(fens)} diffs={len(diffs)}")
    return bool(diffs)

if __name__ == "__main__":
    raise SystemExit(main())
