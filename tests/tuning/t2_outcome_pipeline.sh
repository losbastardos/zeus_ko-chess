#!/usr/bin/env bash
# T2 outcome fine-tune pipeline: prepare -> warm-start train (SMOKE=1|0).
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$ROOT_DIR"
PY=(tests/tuning/pyenv.sh python3)

STAGE="${1:-all}"
SMOKE="${SMOKE:-0}"
WORKERS="${WORKERS:-3}"
CSV="${CSV:-scratch/distill_merged.labeled.csv}"
INIT_NNUE="${INIT_NNUE:-scratch/distill_h512_ep2_cp.nnue}"
SEED=20261213

case "$STAGE" in
    prepare|train|all) ;;
    *)
        echo "error: invalid stage '$STAGE' (expected prepare|train|all)" >&2
        exit 2
        ;;
esac
if [[ "$SMOKE" != "0" && "$SMOKE" != "1" ]]; then
    echo "error: invalid SMOKE='$SMOKE' (expected 0 or 1)" >&2
    exit 2
fi
if [[ ! "$WORKERS" =~ ^[1-9][0-9]*$ ]]; then
    echo "error: invalid WORKERS='$WORKERS' (expected positive integer)" >&2
    exit 2
fi

if [[ "$SMOKE" == "1" ]]; then
    RUN_TAG=smoke
    OUT_DIR=scratch/t2_smoke
    TRAIN_N=12000
    VALID_N=2000
    SHARD_SIZE=8000
    BATCH=512
    MIN_DISK_KB=512000
else
    RUN_TAG=full
    OUT_DIR=scratch/t2_outcome
    TRAIN_N=6000000
    VALID_N=150000
    SHARD_SIZE=2000000
    BATCH=4096
    MIN_DISK_KB=2097152
fi

if [[ ! -f "$CSV" ]]; then
    echo "error: missing CSV: $CSV" >&2
    exit 2
fi
if [[ ! -f "$INIT_NNUE" ]]; then
    echo "error: missing init net: $INIT_NNUE" >&2
    exit 2
fi

avail_kb="$(df --output=avail -k "$ROOT_DIR" | tail -1 | tr -d '[:space:]')"
if [[ ! "$avail_kb" =~ ^[0-9]+$ ]] || (( avail_kb < MIN_DISK_KB )); then
    echo "error: low disk space: ${avail_kb} KiB < ${MIN_DISK_KB} KiB (nic nemazem)" >&2
    exit 3
fi

mkdir -p "$OUT_DIR" tests/reports
echo "disk: avail=${avail_kb} KiB out_dir=$OUT_DIR smoke=$SMOKE"

if [[ "$STAGE" == "prepare" || "$STAGE" == "all" ]]; then
    "${PY[@]}" tests/tuning/halfkp_prepare_cp.py \
        --mode outcome \
        --csv "$CSV" \
        --out "$OUT_DIR/outcome_train.npz" \
        --valid-out "$OUT_DIR/outcome_valid.npz" \
        --max-positions "$TRAIN_N" \
        --valid-positions "$VALID_N" \
        --valid-mod 41 \
        --balance \
        --eval-scale 10.0 \
        --cp-clip 1500.0 \
        --shard-size "$SHARD_SIZE" \
        --workers "$WORKERS" \
        --seed "$SEED"
fi

if [[ "$STAGE" == "train" || "$STAGE" == "all" ]]; then
    shopt -s nullglob
    shard_files=("$OUT_DIR"/outcome_train_shard*.npz)
    if (( ${#shard_files[@]} == 0 )); then
        echo "error: no train shards in $OUT_DIR" >&2
        exit 2
    fi
    for sf in "${shard_files[@]}"; do
        n_rows="$("${PY[@]}" -c 'import sys,numpy as np; print(int(np.load(sys.argv[1])["n"]))' "$sf")"
        if (( n_rows > SHARD_SIZE )); then
            echo "error: shard $sf has $n_rows > $SHARD_SIZE rows" >&2
            exit 2
        fi
    done
    SHARDS_CSV="$(IFS=,; echo "${shard_files[*]}")"
    "${PY[@]}" tests/tuning/nnue_train3_halfkp.py \
        --npz "$SHARDS_CSV" \
        --valid-npz "$OUT_DIR/outcome_valid.npz" \
        --init-nnue "$INIT_NNUE" \
        --fixed-shifts \
        --target-mode outcome \
        --result-weight 0.25 \
        --result-span 600.0 \
        --hidden 512 \
        --epochs 2 \
        --batch "$BATCH" \
        --lr 1e-3 \
        --l2 0 \
        --scale 1.0 \
        --seed "$SEED" \
        --patience 0 \
        --fail-fast-ratio 0 \
        --probe-every 1 \
        --checkpoint-every 1 \
        --checkpoint-prefix "$OUT_DIR/t2_outcome_ckpt" \
        --out "$OUT_DIR/t2_outcome_best.nnue" \
        --report "tests/reports/t2_outcome_${RUN_TAG}_report.txt" \
        --curve "tests/reports/t2_outcome_${RUN_TAG}_curve.tsv" \
        --probe-out "tests/reports/t2_outcome_${RUN_TAG}_probes.tsv" \
        --diag-out "tests/reports/t2_outcome_${RUN_TAG}_diag.txt"
fi
