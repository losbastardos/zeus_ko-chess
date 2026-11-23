#!/usr/bin/env python3
"""Oracle fuzz pre bitboard SEE: generuje pripady z realnych pozicii.

Vystup: /tmp/see_cases.inc (asm data bloky vo formate see_unit) + pocet na stdout.
SEE oracle: klasicky swap algoritmus na python-chess kopii boardu
(push tahu priamo modeluje x-ray/EP/promo), najmenej hodnotny utocnik,
tie-break najnizsi index policka, fold gain[d-1] = min(gain[d-1], -gain[d]).
"""
import random
import sys

import chess

VAL = {chess.PAWN: 100, chess.KNIGHT: 320, chess.BISHOP: 330,
       chess.ROOK: 500, chess.QUEEN: 900, chess.KING: 20000}
TYPES = " pnbrqk"


def see(board, move):
    """SEE z pohladu strany na tahu (engine konvencia)."""
    b = board.copy(stack=False)
    victim = b.piece_at(move.to_square)
    gain0 = VAL[victim.piece_type] if victim else 0
    if b.is_en_passant(move):
        gain0 = 100
    mover = b.piece_at(move.from_square)
    val_on_to = VAL[move.promotion] if move.promotion else VAL[mover.piece_type]
    b.push(move)
    gains = [gain0]
    side = b.turn
    while True:
        attackers = b.attackers(side, move.to_square)
        if not attackers:
            break
        sq = min(attackers, key=lambda s: (VAL[b.piece_at(s).piece_type], s))
        p = b.piece_at(sq)
        gains.append(val_on_to - gains[-1])
        val_on_to = VAL[p.piece_type]
        b.remove_piece_at(sq)
        side = not side
    for i in range(len(gains) - 1, 0, -1):
        gains[i - 1] = min(gains[i - 1], -gains[i])
    return gains[0]


def engine_board(b):
    rows = []
    for sq in range(64):
        p = b.piece_at(sq)
        if not p:
            rows.append(0)
        else:
            rows.append(p.piece_type + (8 if p.color == chess.BLACK else 0))
    return rows


def main():
    seed = int(sys.argv[1]) if len(sys.argv) > 1 else 42
    target = int(sys.argv[2]) if len(sys.argv) > 2 else 300
    rng = random.Random(seed)
    cases = []
    board = chess.Board()
    ply = 0
    while len(cases) < target:
        if board.is_game_over() or ply > 120:
            board = chess.Board()
            ply = 0
        moves = list(board.legal_moves)
        mv = rng.choice(moves)
        # pre aktualnu poziciu vyber kandidatov na SEE (brania + tiche)
        cands = [m for m in moves if not board.is_castling(m)]
        rng.shuffle(cands)
        for m in cands[:3]:
            if len(cases) >= target:
                break
            val = see(board, m)
            eb = engine_board(board)
            em = m.from_square | (m.to_square << 6)
            flags = 0
            if board.is_en_passant(m):
                flags = 5
            elif m.promotion:
                flags = {chess.QUEEN: 1, chess.ROOK: 2,
                         chess.BISHOP: 3, chess.KNIGHT: 4}[m.promotion]
            em |= flags << 12
            side = 0 if board.turn == chess.WHITE else 1
            cases.append((eb, side, em, val, board.fen(), m.uci()))
        board.push(mv)
        ply += 1

    with open("/tmp/see_cases.inc", "w") as f:
        for i, (eb, side, em, val, fen, uci) in enumerate(cases):
            f.write(f"; case {i}: {fen} {uci} -> {val}\n")
            f.write(f"c{i}:\n")
            for r in range(0, 64, 8):
                f.write("    db " + ",".join(str(x) for x in eb[r:r + 8]) + "\n")
            f.write(f"    db {side}\n    dw {em}\n    dd {val}\n    db 0\n")
        f.write(f"CASE_COUNT equ {len(cases)}\n")
        f.write("case_ptrs:\n")
        for i in range(len(cases)):
            f.write(f"    dq c{i}\n")
    print(f"cases={len(cases)}")


main()
