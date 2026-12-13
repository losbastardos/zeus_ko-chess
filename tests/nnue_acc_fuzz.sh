#!/bin/sh
# NNUE3 HalfKP acc fuzz gate (K2): nahodne partie, verify rezim (acc3verify 1)
# overuje v kazdom eval node bit-exaktu lazy acc vs nezavisly recompute.
# Pouzitie: tests/nnue_acc_fuzz.sh [games] [depth] [seed]
# Exit 0 = vsetky acc_match, inak 1.
set -e
cd "$(dirname "$0")/.."

GAMES=${1:-40}
DEPTH=${2:-8}
SEED=${3:-12345}
NNUE_FILE=${NNUE_FILE:-scratch/sp_h512_best.nnue}
ENGINE=${ENGINE:-./chess-static}
PY=tests/tuning/.venv/bin/python3
[ -x "$PY" ] || PY=python3

TMP=$(mktemp /tmp/nnue_acc_fuzz.XXXXXX)
trap 'rm -f "$TMP" "$TMP.out"' EXIT

"$PY" - "$GAMES" "$SEED" "$DEPTH" "$NNUE_FILE" <<'EOF' > "$TMP"
import random, sys
import chess

games = int(sys.argv[1])
rng = random.Random(int(sys.argv[2]))
depth = int(sys.argv[3])
nnue_file = sys.argv[4]

print("uci")
print("setoption name NnueFile value " + nnue_file)
print("setoption name EvalMode value 2")
print("acc3verify 1")
for g in range(games):
    board = chess.Board()
    moves = []
    # nahodna partia 40-120 ply (stredna hra/koncovka, promocie, rosady, ep)
    target = rng.randint(40, 120)
    while len(moves) < target and not board.is_game_over():
        mv = rng.choice(list(board.legal_moves))
        board.push(mv)
        moves.append(mv.uci())
    if len(moves) < 10:
        continue
    print("position startpos moves " + " ".join(moves))
    print("go depth %d" % depth)
    print("acc3check")
print("acc3verify")
print("quit")
EOF

timeout 1800 "$ENGINE" --uci < "$TMP" > "$TMP.out" 2>&1 || true

FAILS=$(grep -c 'acc_match=0' "$TMP.out" || true)
STAT=$(grep 'acc3verify vcount=' "$TMP.out" | tail -1)
echo "fuzz: games=$GAMES depth=$DEPTH seed=$SEED"
echo "fuzz: $STAT"
echo "fuzz: acc3check mismatches=$FAILS"

VCOUNT=$(echo "$STAT" | sed -n 's/.*vcount=\([0-9]*\).*/\1/p')
VFAIL=$(echo "$STAT" | sed -n 's/.*vfail=\([0-9]*\).*/\1/p')
if [ -z "$VCOUNT" ] || [ "$VCOUNT" -lt 1000 ]; then
    echo "fuzz: FAIL - malo verify checkov ($VCOUNT)"
    exit 1
fi
if [ "$VFAIL" != "0" ] || [ "$FAILS" != "0" ]; then
    echo "fuzz: FAIL - vfail=$VFAIL oneshot=$FAILS"
    grep -m 5 'acc_match=0' "$TMP.out" || true
    exit 1
fi
echo "fuzz: PASS ($VCOUNT verify checks, 0 mismatches)"
