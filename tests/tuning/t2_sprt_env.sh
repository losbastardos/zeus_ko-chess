#!/usr/bin/env bash
# Priprava izolovaneho CWD pre NEW (EM2 + outcome net) a BASE (EM0) + SPRT.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

MODE="sprt"
case "${1:-}" in
    --prepare-only)
        MODE="prepare"
        shift
        ;;
    --setup-only)
        MODE="setup"
        shift
        ;;
    --*)
        echo "error: unknown option '$1'" >&2
        echo "usage: t2_sprt_env.sh [--prepare-only|--setup-only] <net> <cand_bin> <base_bin> <out_dir>" >&2
        exit 2
        ;;
esac

if (( $# != 4 )); then
    echo "error: expected 4 arguments, got $#" >&2
    echo "usage: t2_sprt_env.sh [--prepare-only|--setup-only] <net> <cand_bin> <base_bin> <out_dir>" >&2
    exit 2
fi

CAND_NET="$1"
CAND_BIN="$2"
BASE_BIN="$3"
OUT_DIR="$4"

if [[ -z "$CAND_NET" || -z "$CAND_BIN" || -z "$BASE_BIN" || -z "$OUT_DIR" ]]; then
    echo "error: empty argument" >&2
    echo "usage: t2_sprt_env.sh [--prepare-only|--setup-only] <net> <cand_bin> <base_bin> <out_dir>" >&2
    exit 2
fi
if [[ ! -f "$CAND_NET" || ! -s "$CAND_NET" ]]; then
    echo "error: missing or empty net: $CAND_NET" >&2
    exit 2
fi
if [[ ! -f "$CAND_BIN" || ! -x "$CAND_BIN" ]]; then
    echo "error: candidate binary not executable: $CAND_BIN" >&2
    exit 2
fi
if [[ ! -f "$BASE_BIN" || ! -x "$BASE_BIN" ]]; then
    echo "error: baseline binary not executable: $BASE_BIN" >&2
    exit 2
fi

# Kanonicke cesty voci CWD volajuceho este pred prepnutim do ROOT_DIR.
# out_dir moze mat este neexistujuce vnutorne adresare (readlink -f by zlyhal).
CAND_NET_ABS="$(readlink -f -- "$CAND_NET")"
CAND_BIN_ABS="$(readlink -f -- "$CAND_BIN")"
BASE_BIN_ABS="$(readlink -f -- "$BASE_BIN")"
if ! command -v python3 >/dev/null 2>&1; then
    echo "error: missing dependency: python3" >&2
    exit 3
fi
OUT_DIR_ABS="$(python3 -c 'import os, sys; print(os.path.realpath(sys.argv[1]))' "$OUT_DIR")"

if [[ -z "$OUT_DIR_ABS" || "$OUT_DIR_ABS" == "/" || "$OUT_DIR_ABS" == "$ROOT_DIR" ]]; then
    echo "error: unsafe out_dir: ${OUT_DIR_ABS:-<empty>}" >&2
    exit 2
fi
for sub in new_cwd base_cwd; do
    if [[ -e "$OUT_DIR_ABS/$sub" && ! -d "$OUT_DIR_ABS/$sub" ]]; then
        echo "error: $OUT_DIR_ABS/$sub exists and is not a directory" >&2
        exit 2
    fi
done

cd "$ROOT_DIR"
mkdir -p "$OUT_DIR_ABS/new_cwd" "$OUT_DIR_ABS/base_cwd"

cat > "$OUT_DIR_ABS/new_cwd/chess.ini" <<EOF
[engine]
language=en
search_depth=10
book=
eco=
book_mode=0
eval_mode=2
threads=1
nnue_file=$CAND_NET_ABS
syzygy=
debug=0
EOF

cat > "$OUT_DIR_ABS/base_cwd/chess.ini" <<EOF
[engine]
language=en
search_depth=10
book=
eco=
book_mode=0
eval_mode=0
threads=1
nnue_file=
syzygy=
debug=0
EOF

cat > "$OUT_DIR_ABS/new_engine.sh" <<EOF
#!/bin/sh
cd "$OUT_DIR_ABS/new_cwd" || exit 1
exec "$CAND_BIN_ABS" "\$@"
EOF

cat > "$OUT_DIR_ABS/base_engine.sh" <<EOF
#!/bin/sh
cd "$OUT_DIR_ABS/base_cwd" || exit 1
exec "$BASE_BIN_ABS" "\$@"
EOF
chmod +x "$OUT_DIR_ABS/new_engine.sh" "$OUT_DIR_ABS/base_engine.sh"

echo "candidate_net_sha256: $(sha256sum "$CAND_NET_ABS")"
echo "candidate_bin_sha256: $(sha256sum "$CAND_BIN_ABS")"
echo "baseline_bin_sha256:  $(sha256sum "$BASE_BIN_ABS")"
echo "new_cwd:  $OUT_DIR_ABS/new_cwd"
echo "base_cwd: $OUT_DIR_ABS/base_cwd"

if [[ "$MODE" == "prepare" ]]; then
    exit 0
fi

if ! command -v cutechess-cli >/dev/null 2>&1; then
    echo "error: missing dependency: cutechess-cli" >&2
    exit 3
fi
if [[ ! -x tests/tuning/pyenv.sh || ! -f tests/tuning/nnue3_oracle.py ]]; then
    echo "error: missing oracle runner (tests/tuning/pyenv.sh alebo nnue3_oracle.py)" >&2
    exit 3
fi

# Pre-flight: 1 partia 1+0.1 bez option.NnueFile (siet berie NEW z chess.ini v new_cwd).
PRE_LOG="$OUT_DIR_ABS/preflight.log"
PRE_PGN="$OUT_DIR_ABS/preflight.pgn"
if ! cutechess-cli \
    -engine name=NEW cmd="$OUT_DIR_ABS/new_engine.sh" proto=uci \
        option.Hash=64 option.Threads=1 option.OwnBook=false option.EvalMode=2 \
    -engine name=BASE cmd="$OUT_DIR_ABS/base_engine.sh" proto=uci \
        option.Hash=64 option.Threads=1 option.OwnBook=false option.EvalMode=0 \
    -each proto=uci tc=1+0.1 -concurrency 1 -games 1 -repeat -srand 20260916 \
    -pgnout "$PRE_PGN" > "$PRE_LOG" 2>&1; then
    echo "error: preflight cutechess-cli failed (log: $PRE_LOG)" >&2
    tail -n 20 "$PRE_LOG" >&2 || true
    exit 4
fi

if grep -qiE "doesn't have option|Unknown option|nnue load failed" "$PRE_LOG"; then
    echo "error: preflight option/load warning:" >&2
    grep -iE "doesn't have option|Unknown option|nnue load failed" "$PRE_LOG" >&2
    exit 4
fi
if [[ ! -f "$PRE_PGN" || "$(grep -c '^\[Result ' "$PRE_PGN" || true)" != "1" ]]; then
    echo "error: preflight did not finish 1 game" >&2
    exit 4
fi

# Overenie identity: UCI eval NEW (EM2 z ini) musi sediet s oracle a lisit sa od BASE (EM0).
FEN='r1bq1rk1/ppp2ppp/2np1n2/2b1p3/2B1P3/2NP1N2/PPP2PPP/R1BQ1RK1 w - - 0 25'
NEW_UCI_OUT="$(printf 'setoption name EvalMode value 2\nposition fen %s\neval\nquit\n' "$FEN" | "$OUT_DIR_ABS/new_engine.sh" --uci 2>&1 || true)"
if grep -qi "nnue load failed" <<<"$NEW_UCI_OUT"; then
    echo "error: NEW engine failed to load candidate net from chess.ini" >&2
    exit 5
fi
ENG_EVAL="$(sed -n 's/.*static_eval_stm=\([-0-9]*\).*/\1/p' <<<"$NEW_UCI_OUT" | head -n 1)"
BASE_EVAL="$(printf 'setoption name EvalMode value 0\nposition fen %s\neval\nquit\n' "$FEN" | "$OUT_DIR_ABS/base_engine.sh" --uci 2>/dev/null | sed -n 's/.*static_eval_stm=\([-0-9]*\).*/\1/p' | head -n 1)"
ORA_EVAL="$(tests/tuning/pyenv.sh python3 tests/tuning/nnue3_oracle.py --net "$CAND_NET_ABS" --fen "$FEN" 2>/dev/null | sed -n 's/.*oracle_eval_cp=\([-0-9]*\).*/\1/p' | head -n 1 || true)"
if [[ -z "$ENG_EVAL" || -z "$ORA_EVAL" || "$ENG_EVAL" != "$ORA_EVAL" ]]; then
    echo "error: NEW ini identity mismatch engine=${ENG_EVAL:-none} oracle=${ORA_EVAL:-none}" >&2
    exit 5
fi
if [[ -z "$BASE_EVAL" || "$ENG_EVAL" == "$BASE_EVAL" ]]; then
    echo "error: NEW vs BASE eval not distinct (new=${ENG_EVAL:-none} base=${BASE_EVAL:-none})" >&2
    exit 5
fi
echo "PREFLIGHT: PASS engine_eval=$ENG_EVAL oracle_eval=$ORA_EVAL base_eval=$BASE_EVAL"

if [[ "$MODE" == "setup" ]]; then
    exit 0
fi

if [[ ! -f utils/sprt_ab_run.sh || ! -f utils/sprt_match.py ]]; then
    echo "error: missing utils/sprt_ab_run.sh or utils/sprt_match.py" >&2
    exit 3
fi
if [[ ! -f utils/LumbrasGigaBase_OTB_0001-1899.pgn ]]; then
    echo "error: missing openings file: utils/LumbrasGigaBase_OTB_0001-1899.pgn" >&2
    exit 3
fi

# 200-hierovy SPRT: eval rezim urcuje chess.ini v CWD strany (bez UCI EvalMode override).
export EXECUTE=1 REQUIRE_CLEAN=0 BASELINE_FROM_TAG=0
export RUN_TAG=t2_outcome GAMES=200 CONCURRENCY=2 TC=10+0.1
export HASH_MB=64 NEW_THREADS=1 BASE_THREADS=1 OWNBOOK=false
export SRAND=20260916 OPENINGS_ORDER=sequential OPENINGS_START=1
export OPENINGS_FILE=utils/LumbrasGigaBase_OTB_0001-1899.pgn
export NEW_EVAL_MODE=2 BASE_EVAL_MODE=0
unset EVAL_MODE NEW_NNUE_FILE
export SPRT="elo0=0 elo1=8 alpha=0.05 beta=0.05"
export PGNOUT=tests/reports/sprt_t2_outcome.pgn
bash utils/sprt_ab_run.sh "$OUT_DIR_ABS/new_engine.sh" "$OUT_DIR_ABS/base_engine.sh"
