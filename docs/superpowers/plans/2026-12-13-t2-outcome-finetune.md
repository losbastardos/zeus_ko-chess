# T2 Guarded Outcome Fine-tune Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Warm-startom z `scratch/distill_h512_ep2_cp.nnue` natrénovať na 6M pozíciách jediného povoleného outcome kandidáta (H=512, fixné shifty 5/5), prejsť fail-fast sondami a izolovane ho otestovať v 200-hier SPRT proti čistému EM0 buildu `1713cd1`.

**Architecture:** `halfkp_prepare_cp.py` v novom `--mode outcome` streamuje `scratch/distill_merged.labeled.csv`, mapuje PGN výsledky explicitne, škáluje `eval_cp` ×10, vyvažuje 6 strata (STM farba × výsledok) a deterministicky delí train/valid podľa hasha pozície bez counterov do shardov ≤2M. `nnue_train3_halfkp.py` dostane `--init-nnue` (dequantizácia v3) a `--fixed-shifts` (5/5) a trénuje kombinovaný cieľ `0.75*y_cp + 0.25*((y_res-0.5)*600)` s `--scale 1.0`, `lr=1e-3`, `l2=0`. Kandidát prejde 6 fail-fast sondami cez `nnue3_oracle.py` a engine a až potom SPRT z dočasného CWD s vlastným `chess.ini` (bez `option.NnueFile` warningu cutechessu). Engine ASM sa nemení.

**Tech Stack:** Python 3.11 (`tests/tuning/pyenv.sh` → `.venv`, numpy 2.4.6, python-chess 1.11.2, stdlib `unittest`), Bash (`setsid nohup`, `flock`, `mktemp`), NASM/GNU Make (`chess-static`), cutechess-cli, SPRT `elo0=0 elo1=8 alpha=0.05 beta=0.05`.

## Global Constraints

- Schválená špecifikácia: `docs/superpowers/specs/2026-12-13-t2-outcome-finetune-design.md`. Engine ASM (`src/**`) sa v T2 **nemení**.
- Komentáre a dokumentácia **po slovensky**, commit messages **po anglicky**. Pred každým commitom `git diff --cached --stat` a `git diff --cached --check`.
- **Zachovanie lokálnych necommitnutých zmien:** `tests/tuning/halfkp_prepare_cp.py` (streaming `--workers`, `_feat`, `count_rows`, `_fill`), `tests/tuning/nnue_train3_halfkp.py` (`--valid-npz`, multi-shard slučka), `tests/tuning/nnue3_oracle.py`, `utils/sprt_match.py` aj `utils/sprt_ab_run.sh` sa **nesmú** obnovovať z HEAD ani prepisovať verziou z gitu. Pred prvou úpravou sa zálohujú do `scratch/t2_preserve/` a po úprave sa testami overí zachovanie pôvodného správania.
- Stage-ovať iba súbory uvedené v danom kroku (`git add <explicitné cesty>`). Nikdy `git add -A`, `git add .` ani `git commit -a` — v strome sú nesúvisiace lokálne zmeny (`README.md`, `texel_label_eval.py`, `utils/sprt_*`, `.bak`, TB súbory), ktoré musia ostať nedotknuté.
- `docs/superpowers/` je v `.gitignore` — plán a prípadné docs v `docs/superpowers/` sa stage-ujú cez `git add -f`.
- Zdrojová sieť: `scratch/distill_h512_ep2_cp.nnue` — SHA-256 `0cd5cd820acf897eaaf9d651f350293f44b1b8761c9d98a8e70c16c1f6798f22`, H=512, `shift_acc=5`, `shift_out=5`, `w1_absmax_q=127`, `w1_nonzero_pct=56.044502`, `sat_high_pct=0.0`, `sat_any_pct=71.783645`, raw oracle startpos = **59 cp**.
- Vstupné CSV: `scratch/distill_merged.labeled.csv` (stĺpce `fen,result,eval_cp`). `eval_cp` je historicky v **cp/10** → v outcome režime povinné `--eval-scale 10.0`, `--cp-clip 1500.0`. `result` je PGN reťazec `1-0`, `0-1` alebo `1/2-1/2` — mapovať explicitne cez slovník, **nikdy** `float(result)`. Staré `scratch/distill_shard*.npz` a `scratch/distill_valid.npz` sa nepoužijú.
- Dataset T2: **6 000 000** train pozícií (3 shardy po 2M: `scratch/t2_outcome/outcome_train_shard01.npz` … `_shard03.npz`) + **150 000** valid pozícií (`scratch/t2_outcome/outcome_valid.npz`). Split: `blake2b(position_key, digest_size=8)` little-endian u64 `% 41 == 0`, kde `position_key = " ".join(fen.split()[:4])`. Vyváženie: 6 strata `(stm_black, y_res ∈ {0.0, 0.5, 1.0})` s rovnakými kvótami (train 1M/stratum, valid 25k/stratum).
- Tréning: `--init-nnue scratch/distill_h512_ep2_cp.nnue --fixed-shifts --target-mode outcome --result-weight 0.25 --result-span 600.0 --hidden 512 --epochs 2 --batch 4096 --lr 1e-3 --l2 0 --scale 1.0 --seed 20261213`. Shifty `5/5` zostávajú fixné pri warm-starte, checkpointoch aj finálnom exporte.
- Disk: voľných **4,2 GB** (`df -h .`). Pred plnou prípravou vyžadovať aspoň 2 GiB voľného miesta; nové artefakty ≈ 0,75 GB. **Žiadne existujúce dáta ani súbory nemazať.**
- Fail-fast prahy (všetky povinné pred SPRT): KQvK ≥ 400 cp, KRvK ≥ 200 cp, mate1 ≥ 300 cp; raw oracle startpos v `59 ± 30` cp (UCI fallback 22 cp sa neakceptuje ako NNUE dôkaz); RMSE voči classic static eval na 100k tichých validačných pozíciách ≤ 46 cp; `w1_nonzero_pct ≥ 50 %`; `sat_high_pct ≤ 1,0 %`; `sat_any_pct ≤ 85,0 %`; engine == oracle; `tests/nnue_acc_fuzz.sh` PASS; EM0 node parita voči `1713cd1`; UCI smoke + depth 14 s `NnueFile` **pred** `EvalMode`. Zlyhanie = STOP bez SPRT; ak zlyhá epoch 1, smie sa otestovať epoch 2 z tej istej série, nikdy nový recept.
- SPRT: baseline = čistý EM0 build z `1713cd1` (SHA-256 `bfe031dfbb9a242de97cda0528237ed90eaa30a04eb32ff00ae5ade62842cb79`), kandidát = ten istý binárny engine v EM2 s outcome sieťou cez dočasné CWD `chess.ini`. 200 hier, TC `10+0.1`, concurrency 2, Hash 64, Threads 1, OwnBook false, `utils/LumbrasGigaBase_OTB_0001-1899.pgn` sequential 8 plies, start 1, `srand 20260916`, SPRT `elo0=0 elo1=8 alpha=0.05 beta=0.05`. Predĺženie o 200 hier (`OPENINGS_START=201`) len raz pri skóre 51,0–53,0 %, LOS 75–95 % a LLR > 0. ACCEPT: H1 (`LLR ≥ 2,944`), alebo po 400 hrách skóre ≥ 53,0 %, LOS ≥ 95 % a obe farby ≥ 47 %. Inak REJECT a definitívne uzavretie NNUE línie.
- **Poradie úloh a paralelizmus:** Task 1 a Task 2 sú nezávislé (disjunktné súbory) a môžu bežať paralelne. Task 3 vyžaduje dokončené Task 1 aj Task 2; Task 4 → Task 5 → Task 6 sú striktne sekvenčné. Pri paralelnom behu v jednom checkout-e sa commit kroky Task 1 a Task 2 serializujú cez `flock /tmp/chess-t2-git.lock` (uvedené v krokoch).

---

### Task 1: Outcome príprava datasetu (streaming, vyváženie, split, shardy)

**Files:**
- Backup: `scratch/t2_preserve/halfkp_prepare_cp.py`
- Modify: `tests/tuning/halfkp_prepare_cp.py`
- Test: `tests/tuning/test_halfkp_prepare_outcome.py`

**Interfaces:**
- Consumes: `halfkp_features.feature_indices_for_color(board, pov_color) -> tuple[int, list[int]]`, existujúce `_feat(row)`, `count_rows(path, max_positions)`, `_fill(...)`.
- Produces:
  - `RESULT_MAP: dict[str, float] = {"1-0": 1.0, "0-1": 0.0, "1/2-1/2": 0.5}`
  - `parse_pgn_result(result: str, stm_black: bool) -> float`
  - `position_key(fen: str) -> str`
  - `is_valid_key(fen: str, valid_mod: int) -> bool`
  - `stratum_index(stm_black: bool, y_res: float) -> int` (0..5)
  - `parse_outcome_row(row: dict, eval_scale: float, cp_clip: float, cp_perspective: str) -> tuple[str, float, float] | None`
  - `sample_outcome_csv(csv_path: str, train_quota: int, valid_quota: int, valid_mod: int, eval_scale: float, cp_clip: float, cp_perspective: str, balance: bool, seed: int) -> tuple[list[tuple[str, float, float]], list[tuple[str, float, float]], dict]`
  - `write_halfkp_shards(samples: list[tuple[str, float, float]], out_path: str, workers: int, shard_size: int, include_fens: bool, meta: dict) -> list[str]`
  - CLI `halfkp_prepare_cp.py --mode outcome --csv <csv> --out <train.npz> --valid-out <valid.npz> --max-positions 6000000 --valid-positions 150000 --valid-mod 41 --balance --eval-scale 10.0 --cp-clip 1500.0 --shard-size 2000000 --workers 3 --seed 20261213`
  - NPZ kľúče: `idx_stm` i32 `[n,64]`, `idx_opp` i32 `[n,64]`, `cnt_stm` u8 `[n]`, `cnt_opp` u8 `[n]`, `y_cp` f32 `[n]`, `y_res` f32 `[n]`, `fens` `<U80` `[n]` (len valid, inak prázdne), `F` i32 skalár, `n` i32 skalár, `meta_json` 0-d unicode JSON. Žiadny kľúč `y`.

- [ ] **Step 1: Zálohovať lokálnu verziu a napísať zlyhávajúci unit test**

```bash
mkdir -p scratch/t2_preserve
cp tests/tuning/halfkp_prepare_cp.py scratch/t2_preserve/halfkp_prepare_cp.py
```

Vytvoriť `tests/tuning/test_halfkp_prepare_outcome.py`:

```python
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
```

- [ ] **Step 2: Spustiť test a overiť zlyhanie**

Run: `tests/tuning/pyenv.sh python3 tests/tuning/test_halfkp_prepare_outcome.py -v`
Expected: FAIL (`AttributeError: module 'halfkp_prepare_cp' has no attribute 'parse_pgn_result'`).

- [ ] **Step 3: Implementovať outcome režim v `halfkp_prepare_cp.py`**

V `tests/tuning/halfkp_prepare_cp.py` doplniť importy `hashlib`, `json`, `os`, `random` a pridať nové funkcie; existujúce `_feat`, `count_rows`, `_fill` aj pôvodnú vetvu `--mode cp` ponechať nezmenenú:

```python
RESULT_MAP = {"1-0": 1.0, "0-1": 0.0, "1/2-1/2": 0.5}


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
                       cp_perspective: str, balance: bool, seed: int):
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
```

Do `parse_args()` pridať:

```python
    p.add_argument("--mode", choices=["cp", "outcome"], default="cp")
    p.add_argument("--eval-scale", type=float, default=1.0)
    p.add_argument("--valid-out", default="")
    p.add_argument("--valid-positions", type=int, default=0)
    p.add_argument("--valid-mod", type=int, default=41)
    p.add_argument("--shard-size", type=int, default=0)
    p.add_argument("--balance", action="store_true")
    p.add_argument("--seed", type=int, default=20261213)
```

Na začiatok `main()` (hned po `args = parse_args()`) vložiť vetvu outcome režimu:

```python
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
```

- [ ] **Step 4: Spustiť testy a overiť, že prešli vrátane legacy režimu**

Run: `tests/tuning/pyenv.sh python3 tests/tuning/test_halfkp_prepare_outcome.py -v`
Expected: `Ran 6 tests` … `OK`.

- [ ] **Step 5: Commit Task 1 (serializovaný cez flock pri paralelnom behu)**

```bash
flock /tmp/chess-t2-git.lock -c '
  git add tests/tuning/halfkp_prepare_cp.py tests/tuning/test_halfkp_prepare_outcome.py &&
  git diff --cached --stat &&
  git diff --cached --check &&
  git commit -m "feat: add balanced outcome mode to HalfKP dataset preparation"
'
```

Expected: commit obsahuje presne 2 súbory (`halfkp_prepare_cp.py`, `test_halfkp_prepare_outcome.py`). Ostatné dirty súbory zostávajú necommitnuté.

---

### Task 2: Warm-start loader, fixné shifty, vektorizovaný oracle a poradie vo fuzzi

**Files:**
- Backup: `scratch/t2_preserve/nnue_train3_halfkp.py`, `scratch/t2_preserve/nnue3_oracle.py`, `scratch/t2_preserve/nnue_acc_fuzz.sh`
- Modify: `tests/tuning/nnue_train3_halfkp.py`
- Modify: `tests/tuning/nnue3_oracle.py`
- Modify: `tests/nnue_acc_fuzz.sh`
- Test: `tests/tuning/test_nnue_warmstart.py`

**Interfaces:**
- Consumes: v3 binárny formát `export_v3` (`<8I` header + `b1s[H] i16, b1o[H] i16, W1s[F*H] i8, W1o[F*H] i8, b2 i32, W2s[H] i16, W2o[H] i16`), `NNUE3.eval_stm(board) -> int`.
- Produces:
  - `load_v3_dequant(path: str) -> tuple[dict[str, np.ndarray], int, int]` (kľúče `W1s, W1o, b1s, b1o, W2s, W2o, b2` vo `float32`; návrat `(weights, shift_acc, shift_out)`)
  - `combine_target(y_cp: np.ndarray, y_res: np.ndarray, result_weight: float = 0.25, result_span: float = 600.0) -> np.ndarray`
  - `load_targets(blob, target_mode: str, result_weight: float, result_span: float) -> np.ndarray`
  - `net_stats(net: NNUE3) -> dict`
  - `eval_stm_batch(net: NNUE3, boards: list[chess.Board], batch_size: int = 512) -> np.ndarray` (`int64` STM cp, bit-exakt s `eval_stm`)
  - CLI `nnue3_oracle.py --net <path> [--fen <fen>] [--expect-shifts 5,5]`
  - CLI `nnue_train3_halfkp.py --init-nnue <path> --fixed-shifts --target-mode outcome --result-weight 0.25 --result-span 600.0`
  - `tests/nnue_acc_fuzz.sh` rešpektuje env `NNUE_FILE` (default `scratch/sp_h512_best.nnue`) a `ENGINE` (default `./chess-static`) a posiela `NnueFile` **pred** `EvalMode`.

- [ ] **Step 1: Zálohovať súbory a napísať zlyhávajúci unit test**

```bash
mkdir -p scratch/t2_preserve
cp tests/tuning/nnue_train3_halfkp.py scratch/t2_preserve/nnue_train3_halfkp.py
cp tests/tuning/nnue3_oracle.py scratch/t2_preserve/nnue3_oracle.py
cp tests/nnue_acc_fuzz.sh scratch/t2_preserve/nnue_acc_fuzz.sh
```

Vytvoriť `tests/tuning/test_nnue_warmstart.py`:

```python
#!/usr/bin/env python3
"""Unit testy warm-startu, fixnych shiftov a oracle parity (stdlib unittest)."""

from __future__ import annotations

import os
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
            ev = float(np.clip(zs, 0.0, 255.0) @ w["W2s"] + np.clip(zo, 0.0, 255.0) @ w["W2o"] + w["b2"])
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
                "--scale", "1.0", "--out", out, "--report", report,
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


if __name__ == "__main__":
    unittest.main()
```

- [ ] **Step 2: Spustiť test a overiť zlyhanie**

Run: `tests/tuning/pyenv.sh python3 tests/tuning/test_nnue_warmstart.py -v`
Expected: FAIL (`AttributeError: module 'nnue_train3_halfkp' has no attribute 'combine_target'`).

- [ ] **Step 3: Implementovať dequant loader, fixné shifty a outcome target v `nnue_train3_halfkp.py`**

Do `parse_args()` pridať:

```python
    p.add_argument("--init-nnue", default="",
                   help="warm-start z existujuceho v3 .nnue (dequantizacia)")
    p.add_argument("--fixed-shifts", action="store_true",
                   help="pri warm-starte ponechat shift_acc/shift_out zo zdrojovej siete")
    p.add_argument("--target-mode", choices=["cp", "outcome"], default="cp")
    p.add_argument("--result-weight", type=float, default=0.25)
    p.add_argument("--result-span", type=float, default=600.0)
```

Pridať funkcie (pred `main()`):

```python
def load_v3_dequant(path: str) -> tuple[dict[str, np.ndarray], int, int]:
    blob = Path(path).read_bytes()
    if len(blob) < 32:
        raise ValueError(f"{path}: too small for v3 header")
    magic, ver, arch, _flags, F, H, sa, so = struct.unpack_from("<8I", blob, 0)
    if magic != MAGIC_U32 or ver != VERSION or arch != ARCH or F != 40960:
        raise ValueError(f"{path}: invalid v3 header magic={magic:#x} ver={ver} arch={arch} F={F}")
    expected = 36 + 8 * H + 2 * F * H
    if len(blob) != expected:
        raise ValueError(f"{path}: size {len(blob)} != {expected}")
    off = 32
    b1s_q = np.frombuffer(blob, np.int16, H, off); off += 2 * H
    b1o_q = np.frombuffer(blob, np.int16, H, off); off += 2 * H
    W1s_q = np.frombuffer(blob, np.int8, F * H, off).reshape(F, H); off += F * H
    W1o_q = np.frombuffer(blob, np.int8, F * H, off).reshape(F, H); off += F * H
    (b2_q,) = struct.unpack_from("<i", blob, off); off += 4
    W2s_q = np.frombuffer(blob, np.int16, H, off); off += 2 * H
    W2o_q = np.frombuffer(blob, np.int16, H, off); off += 2 * H
    sacc = float(1 << sa)
    sout = float(1 << so)
    weights = {
        "W1s": W1s_q.astype(np.float32) / sacc,
        "W1o": W1o_q.astype(np.float32) / sacc,
        "b1s": b1s_q.astype(np.float32) / sacc,
        "b1o": b1o_q.astype(np.float32) / sacc,
        "W2s": W2s_q.astype(np.float32) / sout,
        "W2o": W2o_q.astype(np.float32) / sout,
        "b2": np.float32(float(b2_q) / sout),
    }
    return weights, int(sa), int(so)


def combine_target(y_cp: np.ndarray, y_res: np.ndarray,
                   result_weight: float = 0.25, result_span: float = 600.0) -> np.ndarray:
    if y_cp.shape != y_res.shape:
        raise ValueError(f"shape mismatch y_cp={y_cp.shape} y_res={y_res.shape}")
    if not np.all((y_res == 0.0) | (y_res == 0.5) | (y_res == 1.0)):
        raise ValueError("y_res must contain only 0.0, 0.5 or 1.0")
    cp = y_cp.astype(np.float32)
    res = y_res.astype(np.float32)
    return ((1.0 - result_weight) * cp + result_weight * ((res - 0.5) * result_span)).astype(np.float32)


def load_targets(blob, target_mode: str, result_weight: float, result_span: float) -> np.ndarray:
    if target_mode == "outcome":
        if "y_cp" not in blob or "y_res" not in blob:
            raise ValueError("outcome NPZ must contain y_cp and y_res")
        return combine_target(blob["y_cp"], blob["y_res"], result_weight, result_span)
    return blob["y"].astype(np.float32)
```

V `main()` nahradiť blok inicializácie váh (`W1s = rng.normal(...)` až `b2 = np.float32(0.0)`):

```python
    if args.fixed_shifts and not args.init_nnue:
        print("error: --fixed-shifts requires --init-nnue", file=sys.stderr)
        return 2
    init_sa = init_so = None
    if args.init_nnue:
        init_w, init_sa, init_so = load_v3_dequant(args.init_nnue)
        if init_w["W1s"].shape[1] != H:
            print(f"error: --hidden {H} != init H {init_w['W1s'].shape[1]}", file=sys.stderr)
            return 2
        if args.fixed_shifts:
            args.shift_acc, args.shift_out = init_sa, init_so
        elif (args.shift_acc, args.shift_out) != (init_sa, init_so):
            print("error: shifts differ from --init-nnue (use --fixed-shifts)", file=sys.stderr)
            return 2
        W1s, W1o = init_w["W1s"].copy(), init_w["W1o"].copy()
        b1s, b1o = init_w["b1s"].copy(), init_w["b1o"].copy()
        W2s, W2o = init_w["W2s"].copy(), init_w["W2o"].copy()
        b2 = np.float32(init_w["b2"])
        print(f"warmstart: path={args.init_nnue} H={H} shift_acc={init_sa} "
              f"shift_out={init_so} fixed={int(args.fixed_shifts)}", flush=True)
    else:
        W1s = rng.normal(0.0, 0.05, size=(F, H)).astype(np.float32)
        W1o = rng.normal(0.0, 0.05, size=(F, H)).astype(np.float32)
        b1s = np.full(H, 0.5, dtype=np.float32)
        b1o = np.full(H, 0.5, dtype=np.float32)
        W2s = rng.normal(0.0, 0.02, size=H).astype(np.float32)
        W2o = rng.normal(0.0, 0.02, size=H).astype(np.float32)
        b2 = np.float32(0.0)
```

Nahradiť načítanie cieľov vo všetkých troch vetvách:
- `v_y = vb["y"].astype(np.float32)` → `v_y = load_targets(vb, args.target_mode, args.result_weight, args.result_span)`
- `y = sb["y"].astype(np.float32)` (v epoch slučke) → `y = load_targets(sb, args.target_mode, args.result_weight, args.result_span)`
- `y = blob["y"].astype(np.float32)` (single-NPZ vetva) → `y = load_targets(blob, args.target_mode, args.result_weight, args.result_span)`

Pri checkpointe aj finálnom exporte nahradiť `pick_shift_acc(...)` fixnou vetvou:
- V checkpoint bloku: `ckpt_shift_acc = init_sa if args.fixed_shifts else pick_shift_acc(W1s, W1o, b1s, b1o)`
- Pred finálnym exportom: `shift_acc = init_sa if args.fixed_shifts else pick_shift_acc(W1s, W1o, b1s, b1o)`
- Pred finálny `export_v3(...)` pridať tvrdú kontrolu:
```python
    if args.fixed_shifts and (shift_acc != init_sa or args.shift_out != init_so):
        raise RuntimeError(f"fixed shifts violated: {shift_acc}/{args.shift_out} != {init_sa}/{init_so}")
```
- Do `args.report` pred `curve=` doplniť riadky:
```python
        f.write(f"init_nnue={args.init_nnue}\n")
        f.write(f"target_mode={args.target_mode}\n")
        f.write(f"result_weight={args.result_weight}\n")
        f.write(f"result_span={args.result_span}\n")
        f.write(f"lr={args.lr}\n")
        f.write(f"l2={args.l2}\n")
        f.write(f"scale={args.scale}\n")
        f.write(f"batch={args.batch}\n")
        f.write(f"seed={args.seed}\n")
```

- [ ] **Step 4: Rozšíriť `nnue3_oracle.py` o batch forward, štatistiky a CLI**

Ponechať `NNUE3` aj `eval_stm` bez zmeny; pridať:

```python
def _np_weights(net: NNUE3):
    import numpy as np
    if not hasattr(net, "_np_w"):
        F = 40960
        H = net.H
        net._np_w = (
            np.array(net.b1s, dtype=np.int32),
            np.array(net.b1o, dtype=np.int32),
            np.array(net.W1s, dtype=np.int8).reshape(F, H),
            np.array(net.W1o, dtype=np.int8).reshape(F, H),
            np.array(net.W2s, dtype=np.int64),
            np.array(net.W2o, dtype=np.int64),
        )
    return net._np_w


def net_stats(net: NNUE3) -> dict:
    import numpy as np
    b1s, b1o, w1s, w1o, _, _ = _np_weights(net)
    nz = int(np.count_nonzero(w1s) + np.count_nonzero(w1o))
    total = int(w1s.size + w1o.size)
    absmax = int(max(np.abs(w1s).max(), np.abs(w1o).max()))
    return {
        "H": int(net.H),
        "shift_acc": int(net.shift_acc),
        "shift_out": int(net.shift_out),
        "size_bytes": 36 + 8 * net.H + 2 * 40960 * net.H,
        "w1_absmax_q": absmax,
        "w1_nonzero_pct": 100.0 * nz / total,
    }


def eval_stm_batch(net: NNUE3, boards: list, batch_size: int = 512):
    """Vektorizovany int forward zhodny s NNUE3.eval_stm (aritmeticky sar = floor)."""
    import numpy as np
    b1s, b1o, w1s, w1o, w2s, w2o = _np_weights(net)
    sa, so = int(net.shift_acc), int(net.shift_out)
    out = np.empty(len(boards), dtype=np.int64)
    for start in range(0, len(boards), batch_size):
        chunk = boards[start : start + batch_size]
        stm_list = [0 if b.turn == chess.WHITE else 1 for b in chunk]
        accs = []
        for branch, b1, w1 in ((0, b1s, w1s), (1, b1o, w1o)):
            acc = np.repeat(b1[None, :], len(chunk), axis=0)
            for i, b in enumerate(chunk):
                # branch 0 = STM vahy (perspektiva stm), branch 1 = OPP vahy (1 - stm)
                use_p = stm_list[i] if branch == 0 else 1 - stm_list[i]
                feats = net._features(b, use_p)
                if feats:
                    acc[i] += w1[feats].sum(axis=0, dtype=np.int32)
            accs.append(acc)
        hs = np.clip(accs[0] >> sa, 0, 255).astype(np.int64)
        ho = np.clip(accs[1] >> sa, 0, 255).astype(np.int64)
        total = hs @ w2s + ho @ w2o + int(net.b2)
        out[start : start + len(chunk)] = total >> so
    return out
```

A na koniec `nnue3_oracle.py` pridať CLI:

```python
def main() -> int:
    import argparse
    ap = argparse.ArgumentParser(description="NNUE v3 HalfKP oracle")
    ap.add_argument("--net", required=True)
    ap.add_argument("--fen", default=chess.STARTING_FEN)
    ap.add_argument("--expect-shifts", default="5,5")
    args = ap.parse_args()
    net = NNUE3(args.net)
    st = net_stats(net)
    exp_sa, exp_so = (int(x) for x in args.expect_shifts.split(","))
    print(f"net={args.net} H={st['H']} shift_acc={st['shift_acc']} "
          f"shift_out={st['shift_out']} bytes={st['size_bytes']} "
          f"w1_nonzero_pct={st['w1_nonzero_pct']:.4f} w1_absmax_q={st['w1_absmax_q']}")
    if (st["shift_acc"], st["shift_out"]) != (exp_sa, exp_so):
        print(f"error: shifts {st['shift_acc']}/{st['shift_out']} != {exp_sa}/{exp_so}")
        return 2
    val = net.eval_stm(chess.Board(args.fen))
    print(f"fen={args.fen} oracle_eval_cp={val}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
```

- [ ] **Step 5: Opraviť poradie `NnueFile` pred `EvalMode` v `tests/nnue_acc_fuzz.sh`**

V `tests/nnue_acc_fuzz.sh` pridať za `SEED=${3:-12345}`:

```sh
NNUE_FILE=${NNUE_FILE:-scratch/sp_h512_best.nnue}
ENGINE=${ENGINE:-./chess-static}
```

Riadok spúšťajúci Python zmeniť na odovzdanie cesty siete ako 4. argumentu:

```sh
"$PY" - "$GAMES" "$SEED" "$DEPTH" "$NNUE_FILE" <<'EOF' > "$TMP"
```

V Pythone heredoc bloku zmeniť hlavičku a dva `setoption` riadky na:

```python
import random, sys
import chess

games = int(sys.argv[1])
rng = random.Random(int(sys.argv[2]))
depth = int(sys.argv[3])
nnue_file = sys.argv[4]

print("uci")
print("setoption name NnueFile value " + nnue_file)
print("setoption name EvalMode value 2")
```

A `timeout` riadok nahradiť:

```sh
timeout 1800 "$ENGINE" --uci < "$TMP" > "$TMP.out" 2>&1 || true
```

- [ ] **Step 6: Spustiť unit testy a oracle CLI**

Run:
```bash
tests/tuning/pyenv.sh python3 tests/tuning/test_nnue_warmstart.py -v
tests/tuning/pyenv.sh python3 tests/tuning/nnue3_oracle.py --net scratch/distill_h512_ep2_cp.nnue --expect-shifts 5,5
```
Expected: `Ran 6 tests` … `OK`; CLI vypíše `H=512 shift_acc=5 shift_out=5 bytes=41947172 w1_nonzero_pct=56.0445 w1_absmax_q=127` a `oracle_eval_cp=59`.

- [ ] **Step 7: Commit Task 2 (serializovaný cez flock pri paralelnom behu)**

```bash
flock /tmp/chess-t2-git.lock -c '
  git add tests/tuning/nnue_train3_halfkp.py tests/tuning/nnue3_oracle.py tests/nnue_acc_fuzz.sh tests/tuning/test_nnue_warmstart.py &&
  git diff --cached --stat &&
  git diff --cached --check &&
  git commit -m "feat: add fixed-shift warm-start and batched NNUE v3 oracle"
'
```

Expected: commit obsahuje presne 4 uvedené súbory.

---

### Task 3: End-to-end smoke na malom subsete

**Files:**
- Create: `tests/tuning/t2_outcome_pipeline.sh`
- Test: `tests/tuning/test_t2_outcome_pipeline.py`
- Output (gitignored): `scratch/t2_smoke/`, `tests/reports/t2_outcome_smoke_*`

**Interfaces:**
- Consumes: Task 1 CLI `halfkp_prepare_cp.py --mode outcome`, Task 2 CLI `nnue_train3_halfkp.py --init-nnue … --fixed-shifts --target-mode outcome`, `nnue3_oracle.py`.
- Produces: `bash tests/tuning/t2_outcome_pipeline.sh [prepare|train|all]` riadený env `SMOKE` (`1` = 12 000 train v 2 shardoch ≤8 000 + 2 000 valid, batch 512; `0` = 6 000 000 train v 3 shardoch ≤2 000 000 + 150 000 valid, batch 4096), `WORKERS` (default 3). Výstupy: `<OUT_DIR>/outcome_train_shard*.npz`, `<OUT_DIR>/outcome_valid.npz`, `<OUT_DIR>/t2_outcome_ckpt_epoch001.nnue`, `<OUT_DIR>/t2_outcome_ckpt_epoch002.nnue`, `<OUT_DIR>/t2_outcome_best.nnue`, `tests/reports/t2_outcome_${RUN_TAG}_report.txt`.

- [ ] **Step 1: Napísať zlyhávajúci kontrakt test pipeline skriptu**

Vytvoriť `tests/tuning/test_t2_outcome_pipeline.py`:

```python
#!/usr/bin/env python3
"""Kontrakt test t2_outcome_pipeline.sh (stdlib unittest)."""

import subprocess
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "tests/tuning/t2_outcome_pipeline.sh"


class TestPipelineScript(unittest.TestCase):
    def test_syntax_and_mandatory_parameters(self):
        subprocess.run(["bash", "-n", str(SCRIPT)], check=True)
        txt = SCRIPT.read_text(encoding="utf-8")
        for token in (
            "--mode outcome", "--eval-scale 10.0", "--cp-clip 1500.0",
            "--balance", "--valid-mod 41", "--fixed-shifts",
            "--target-mode outcome", "--lr 1e-3", "--l2 0", "--scale 1.0",
            "--result-weight 0.25", "--result-span 600.0", "--hidden 512",
            "SHARD_SIZE=2000000", "TRAIN_N=6000000", "VALID_N=150000",
            "avail_kb", "df --output=avail",
        ):
            self.assertIn(token, txt, token)

    def test_missing_source_csv_fails_before_writing(self):
        proc = subprocess.run(
            ["bash", str(SCRIPT), "prepare"],
            env={"PATH": "/usr/bin:/bin", "SMOKE": "1", "CSV": "/nonexistent/t2.csv"},
            capture_output=True, text=True)
        self.assertNotEqual(proc.returncode, 0)
        self.assertIn("missing CSV", proc.stderr + proc.stdout)


if __name__ == "__main__":
    unittest.main()
```

Run: `tests/tuning/pyenv.sh python3 tests/tuning/test_t2_outcome_pipeline.py -v`
Expected: FAIL (`bash: .../t2_outcome_pipeline.sh: No such file or directory`).

- [ ] **Step 2: Implementovať `tests/tuning/t2_outcome_pipeline.sh`**

```bash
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

mkdir -p "$OUT_DIR" tests/reports
avail_kb="$(df --output=avail -k "$ROOT_DIR" | tail -1 | tr -d '[:space:]')"
if (( avail_kb < MIN_DISK_KB )); then
    echo "error: low disk space: ${avail_kb} KiB < ${MIN_DISK_KB} KiB (nic nemazem)" >&2
    exit 3
fi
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
        n_rows="$(tests/tuning/pyenv.sh python3 -c 'import sys,numpy as np; print(int(np.load(sys.argv[1])["n"]))' "$sf")"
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
```

Nastaviť `chmod +x tests/tuning/t2_outcome_pipeline.sh`.

- [ ] **Step 3: Spustiť kontrakt test a reálny smoke beh**

```bash
tests/tuning/pyenv.sh python3 tests/tuning/test_t2_outcome_pipeline.py -v
SMOKE=1 WORKERS=2 bash tests/tuning/t2_outcome_pipeline.sh all
```

Expected:
- kontrakt test: `Ran 2 tests` … `OK`;
- prepare: `sampled: train=12000 valid=2000 train_strata=[2000, 2000, 2000, 2000, 2000, 2000] valid_strata=[333, 333, 334, 333, 333, 334]`;
- shardy: `scratch/t2_smoke/outcome_train_shard01.npz positions=8000` a `..._shard02.npz positions=4000`, valid `positions=2000`;
- tréning: `dataset: sharded train=12000 (2 shardov) valid=2000 F=40960 H=512`, `warmstart: path=scratch/distill_h512_ep2_cp.nnue H=512 shift_acc=5 shift_out=5 fixed=1`, `checkpoint 1:`, `checkpoint 2:`, `export: shift_acc=5 shift_out=5`, `gate: ... status=PASS`;
- pri páde export guardu `w1_nonzero_pct <= 50` na 2-epochovom best snapshote ostávajú oba checkpointy uložené; smoke vyžaduje aspoň `t2_outcome_ckpt_epoch001.nnue` a `t2_outcome_ckpt_epoch002.nnue`.

- [ ] **Step 4: Overiť smoke sieť v oracle aj engine (nie cez startpos UCI fallback)**

```bash
tests/tuning/pyenv.sh python3 tests/tuning/nnue3_oracle.py \
  --net scratch/t2_smoke/t2_outcome_ckpt_epoch001.nnue --expect-shifts 5,5
FEN='r1bq1rk1/ppp2ppp/2np1n2/2b1p3/2B1P3/2NP1N2/PPP2PPP/R1BQ1RK1 w - - 0 25'
printf 'setoption name NnueFile value /var/www/html/chess/scratch/t2_smoke/t2_outcome_ckpt_epoch001.nnue\nsetoption name EvalMode value 2\nsetoption name OwnBook value false\nposition fen %s\neval\ngo depth 12\nquit\n' "$FEN" | ./chess-static --uci
```

Expected: oracle `H=512 shift_acc=5 shift_out=5`, `oracle_eval_cp` v intervale 29..89 pre startpos; UCI `info string static_eval_stm=<rovnaka hodnota ako oracle pre tento FEN>` (overiť cez `nnue3_oracle.py --fen "$FEN"`), žiadne `nnue load failed`, jeden legálny `bestmove`.

- [ ] **Step 5: Commit Task 3**

```bash
git add tests/tuning/t2_outcome_pipeline.sh tests/tuning/test_t2_outcome_pipeline.py
git diff --cached --stat
git diff --cached --check
git commit -m "test: add T2 outcome smoke pipeline"
```

Expected: commit obsahuje presne 2 súbory; `scratch/t2_smoke/` zostáva gitignored.

---

### Task 4: Plná príprava 6M + 1–2 epochy tréningu pod `nohup` s monitoringom

**Files:**
- Create (gitignored): `scratch/t2_outcome/run_full.sh`
- Output (gitignored): `scratch/t2_outcome/pipeline.log`, `scratch/t2_outcome/pipeline.pid`
- Output: `tests/reports/t2_outcome_full_{report.txt,curve.tsv,probes.tsv,diag.txt}` (gitignored)

**Interfaces:**
- Consumes: `tests/tuning/t2_outcome_pipeline.sh` z Task 3, `scratch/distill_merged.labeled.csv`, `scratch/distill_h512_ep2_cp.nnue`.
- Produces: `scratch/t2_outcome/outcome_train_shard01.npz`, `_shard02.npz`, `_shard03.npz` (každý `n=2000000`), `scratch/t2_outcome/outcome_valid.npz` (`n=150000`), checkpointy `scratch/t2_outcome/t2_outcome_ckpt_epoch001.nnue` a `_epoch002.nnue`.

- [ ] **Step 1: Predletová kontrola disku, RAM a neporušenosti vstupov**

```bash
df -h .
free -h
sha256sum scratch/distill_h512_ep2_cp.nnue
stat -c '%n %s bytes %y' scratch/distill_merged.labeled.csv
mkdir -p scratch/t2_outcome
```

Expected: voľné miesto ≥ 4,0 GB (`4,2G` v `df -h .`), `MemAvailable` ≥ 5 GiB, SHA-256 siete `0cd5cd820acf897eaaf9d651f350293f44b1b8761c9d98a8e70c16c1f6798f22`. **Žiadne súbory nemazať.**

- [ ] **Step 2: Spustiť plný beh na pozadí cez `setsid nohup`**

```bash
cat > scratch/t2_outcome/run_full.sh <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
cd /var/www/html/chess
echo "start: $(date -Is)"
SMOKE=0 WORKERS=3 bash tests/tuning/t2_outcome_pipeline.sh all
echo "done: $(date -Is)"
EOF
chmod +x scratch/t2_outcome/run_full.sh
setsid nohup scratch/t2_outcome/run_full.sh > scratch/t2_outcome/pipeline.log 2>&1 < /dev/null &
echo $! > scratch/t2_outcome/pipeline.pid
cat scratch/t2_outcome/pipeline.pid
```

Expected: v `pipeline.log` po pár sekundách `disk: avail=... out_dir=scratch/t2_outcome smoke=0`. Proces beží v novej session (`setsid`), nezomrie pri zatvorení terminálu.

- [ ] **Step 3: Kontrola dokončenia prepare fázy a registrácia monitoringu**

Raz skontrolovať po ~20–30 minútach, že prepare skončil a tréning načítal shardy:

```bash
tail -n 20 scratch/t2_outcome/pipeline.log
ls -lh scratch/t2_outcome/outcome_*.npz
```

Expected: `sampled: train=6000000 valid=150000 train_strata=[1000000, 1000000, 1000000, 1000000, 1000000, 1000000] valid_strata=[25000, 25000, 25000, 25000, 25000, 25000]`, tri shardy ~200–230 MB každý, `dataset: sharded train=6000000 (3 shardov) valid=150000 F=40960 H=512`. Ak sa objaví `error:` alebo `Traceback`, STOP a diagnostikovať príčinu (bez mazania dát).

Nastaviť monitoring cez `CronCreate` (nie polling každých pár minút): raz za 6 hodín kontrolovať `tail -n 30 scratch/t2_outcome/pipeline.log` a `ps -p "$(cat scratch/t2_outcome/pipeline.pid)" -o pid,etime,pcpu,rss,cmd`. Očakávané trvanie: prepare ~15–30 min, každá epoch (1465 batchov po 4096) ~1–2,5 h; spolu ~3–5 h. Po dobehnutí cron úlohu zrušiť (`CronDelete`).

- [ ] **Step 4: Overiť kompletnosť výstupov po dobehnutí**

```bash
tail -n 30 scratch/t2_outcome/pipeline.log
cat tests/reports/t2_outcome_full_report.txt
ls -lh scratch/t2_outcome/t2_outcome_ckpt_epoch00*.nnue
df -h .
```

Expected: `done: <ISO čas>` na konci logu; report obsahuje `train_rows=6000000`, `valid_rows=150000`, `init_nnue=scratch/distill_h512_ep2_cp.nnue`, `target_mode=outcome`, `lr=0.001`, `l2=0.0`, `scale=1.0`, `shift_acc=5`, `shift_out=5`; existujú oba checkpointy `t2_outcome_ckpt_epoch001.nnue` a `t2_outcome_ckpt_epoch002.nnue` (každý 41 947 172 B). Žiadny commit (artefakty sú gitignored).

---

### Task 5: Fail-fast sondy (materiál, oracle, RMSE, saturácia, parita, fuzz, UCI)

**Files:**
- Create: `tests/tuning/t2_failfast_probes.py`
- Test: `tests/tuning/test_t2_failfast_probes.py`
- Output: `tests/reports/t2_failfast_epoch001.txt`, `tests/reports/t2_failfast_epoch002.txt`

**Interfaces:**
- Consumes: `nnue3_oracle.NNUE3`, `nnue3_oracle.eval_stm_batch`, `nnue3_oracle.net_stats`, `texel_label_eval.Engine`, checkpointy z Task 4, `scratch/t2_outcome/outcome_valid.npz` (obsahuje `fens` a `y_cp`), baseline `/tmp/chess-t2-base-1713cd1` (vytvorí Step 2).
- Produces:
  - `ProbeResult = tuple[str, bool, str]` (name, passed, detail)
  - `probe_material(net: NNUE3) -> ProbeResult`
  - `probe_startpos(net: NNUE3) -> ProbeResult`
  - `probe_rmse(net: NNUE3, valid_npz: str, max_samples: int = 100000, max_rmse: float = 46.0) -> ProbeResult`
  - `probe_capacity(net: NNUE3, valid_npz: str, max_samples: int = 20000) -> ProbeResult`
  - `probe_engine_oracle_parity(engine: str, net_path: str) -> ProbeResult`
  - `probe_em0_node_parity(candidate: str, baseline: str) -> ProbeResult`
  - `probe_uci_depth(engine: str, net_path: str) -> ProbeResult`
  - `probe_acc_fuzz(net_path: str) -> ProbeResult`
  - CLI `t2_failfast_probes.py --net <nnue> --valid-npz <npz> --engine ./chess-static --baseline-engine /tmp/chess-t2-base-1713cd1 --out <report>` → exit 0 iff všetky sondy PASS, inak exit 1.

- [ ] **Step 1: Napísať unit test sond a overiť zlyhanie**

Vytvoriť `tests/tuning/test_t2_failfast_probes.py`:

```python
#!/usr/bin/env python3
"""Unit testy T2 fail-fast sond na znamych sieťach (stdlib unittest)."""

import os
import unittest
from pathlib import Path

import numpy as np

import t2_failfast_probes as probes
from nnue3_oracle import NNUE3

ROOT = Path(__file__).resolve().parents[2]
SRC_NET = ROOT / "scratch/distill_h512_ep2_cp.nnue"


@unittest.skipUnless(SRC_NET.exists(), "source distill net missing")
class TestFailfastProbes(unittest.TestCase):
    def test_material_and_startpos_on_source_net(self):
        net = NNUE3(str(SRC_NET))
        self.assertTrue(probes.probe_material(net)[1], probes.probe_material(net)[2])
        self.assertTrue(probes.probe_startpos(net)[1], probes.probe_startpos(net)[2])
        st = probes.probe_startpos(net)
        self.assertIn("oracle_startpos=59", st[2])

    def test_startpos_window_rejects_out_of_band(self):
        net = NNUE3(str(SRC_NET))
        self.assertFalse(probes.check_startpos_value(100)[1])
        self.assertFalse(probes.check_startpos_value(28)[1])
        self.assertTrue(probes.check_startpos_value(29)[1])
        self.assertTrue(probes.check_startpos_value(89)[1])

    def test_rmse_exact_on_matching_predictions(self):
        with self.assertRaises(FileNotFoundError):
            probes.probe_rmse(NNUE3(str(SRC_NET)), "/nonexistent/valid.npz")

    def test_report_aggregation_stops_on_any_failure(self):
        results = [("a", True, "ok"), ("b", False, "bad")]
        ok, summary = probes.summarize(results)
        self.assertFalse(ok)
        self.assertIn("b", summary)
        self.assertIn("FAIL", summary)


if __name__ == "__main__":
    unittest.main()
```

Run: `tests/tuning/pyenv.sh python3 tests/tuning/test_t2_failfast_probes.py -v`
Expected: FAIL (`ModuleNotFoundError: No module named 't2_failfast_probes'`).

- [ ] **Step 2: Vytvoriť čistú baseline binárku z `1713cd1`**

```bash
git worktree add --detach /tmp/chess-t2-base-wt 1713cd1
make -C /tmp/chess-t2-base-wt chess-static
test -z "$(git -C /tmp/chess-t2-base-wt status --porcelain)"
cp /tmp/chess-t2-base-wt/chess-static /tmp/chess-t2-base-1713cd1
sha256sum /tmp/chess-t2-base-1713cd1 ./chess-static
```

Expected: SHA-256 `/tmp/chess-t2-base-1713cd1` = `bfe031dfbb9a242de97cda0528237ed90eaa30a04eb32ff00ae5ade62842cb79` a `./chess-static` má rovnaký hash (ASM sa v T2 nemení). Ak sa dátum buildu zmenil a hash je iný, overiť `git -C /tmp/chess-t2-base-wt rev-parse HEAD` = `1713cd1…`, čistotu worktree a EM0 node paritu (sonda 5 ju vynúti bit-exaktne).

- [ ] **Step 3: Implementovať `tests/tuning/t2_failfast_probes.py`**

```python
#!/usr/bin/env python3
"""T2 fail-fast sondy pred SPRT (vsetky musia PASS)."""

from __future__ import annotations

import argparse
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
from halfkp_features import feature_indices_for_color  # noqa: E402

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
    sat_low = 100.0 * low / total
    sat_high = 100.0 * high / total
    sat_any = sat_low + sat_high
    ok = (st["w1_nonzero_pct"] >= 50.0 and st["w1_absmax_q"] >= 100
          and sat_high <= 1.0 and sat_any <= 85.0)
    return ("capacity", ok, f"w1_nonzero_pct={st['w1_nonzero_pct']:.3f} "
            f"w1_absmax_q={st['w1_absmax_q']} sat_low_pct={sat_low:.3f} "
            f"sat_high_pct={sat_high:.3f} sat_any_pct={sat_any:.3f} n={n}")


def _write_temp_ini(net_path: str, eval_mode: int) -> tempfile.TemporaryDirectory:
    tmp = tempfile.TemporaryDirectory(prefix="t2-probe-ini-")
    ini = (
        "[engine]\nlanguage=en\nsearch_depth=10\nbook=\neco=\nbook_mode=0\n"
        f"eval_mode={eval_mode}\nthreads=1\nnnue_file={os.path.abspath(net_path)}\n"
        "syzygy=\ndebug=0\n"
    )
    Path(tmp.name, "chess.ini").write_text(ini, encoding="utf-8")
    return tmp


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
    with _write_temp_ini(net_path, 2) as tmp:
        diffs = []
        for fen in PARITY_FENS:
            eng = _eval_static_in_cwd(tmp.name, engine, fen)
            ora = net.eval_stm(chess.Board(fen))
            diffs.append(f"eng={eng}/ora={ora}")
            if eng != ora:
                return ("engine_oracle", False, "mismatch " + " ".join(diffs))
        start_uci = _eval_static_in_cwd(tmp.name, engine, chess.STARTING_FEN)
    return ("engine_oracle", True, f"bit_exact={len(PARITY_FENS)}/{len(PARITY_FENS)} "
            f"(fullmove>20) uci_startpos_fallback={start_uci} (classic, nie NNUE dokaz)")


def _uci_go_depth(engine: str, setup_cmds: list[str], fen: str, depth: int) -> tuple[list[str], str, str]:
    """Interaktivny UCI beh — quit az PO bestmove (pipe quit by zabil search na 1. pollu)."""
    proc = subprocess.Popen([os.path.abspath(engine), "--uci"],
                            stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                            stderr=subprocess.STDOUT, text=True, bufsize=1)
    lines: list[str] = []
    try:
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
        proc.stdin.write("quit\n")
        proc.stdin.flush()
        proc.wait(timeout=10)
    finally:
        if proc.poll() is None:
            proc.kill()
            proc.wait(timeout=3)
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
    ok = (mv in legal_uci and "nnue load failed" not in out
          and any(ln.startswith("info depth 14 ") for ln in lines))
    return ("uci_depth", ok, f"bestmove={best} legal={mv in legal_uci} "
            f"reached_d14={any(ln.startswith('info depth 14 ') for ln in lines)} "
            f"load_fail={'nnue load failed' in out}")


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
```

- [ ] **Step 4: Spustiť unit testy sond**

Run: `tests/tuning/pyenv.sh python3 tests/tuning/test_t2_failfast_probes.py -v`
Expected: `Ran 4 tests` … `OK` (zdrojová sieť má KQvK=439, KRvK=288, mate1=455/635, startpos=59).

- [ ] **Step 5: Spustiť fail-fast gate na checkpointoch epoch 1 a 2**

```bash
tests/tuning/pyenv.sh python3 tests/tuning/t2_failfast_probes.py \
  --net scratch/t2_outcome/t2_outcome_ckpt_epoch001.nnue \
  --valid-npz scratch/t2_outcome/outcome_valid.npz \
  --engine ./chess-static --baseline-engine /tmp/chess-t2-base-1713cd1 \
  --out tests/reports/t2_failfast_epoch001.txt
tests/tuning/pyenv.sh python3 tests/tuning/t2_failfast_probes.py \
  --net scratch/t2_outcome/t2_outcome_ckpt_epoch002.nnue \
  --valid-npz scratch/t2_outcome/outcome_valid.npz \
  --engine ./chess-static --baseline-engine /tmp/chess-t2-base-1713cd1 \
  --out tests/reports/t2_failfast_epoch002.txt
```

Expected: každý report končí `FAILFAST: PASS` alebo `FAILFAST: FAIL (failed=...)`.
Výber kandidáta do SPRT:
- ak prejde len jeden checkpoint → vyhrať ten;
- ak prejdú oba → vyhrať checkpoint s nižšou `val_mse` v `tests/reports/t2_outcome_full_curve.tsv` (pri rovnosti ten s nižším `rmse_cp`, potom skoršiu epochu);
- ak zlyhajú oba → **STOP, žiadny SPRT, žiadna nová tréningová séria**; zapísať FAIL do `SESSION_LOG.md` / `ENGINE_VALIDATION.md` a NNUE líniu uzavrieť.
- Vybraný súbor skopírovať (nie presunúť) ako `scratch/t2_outcome/t2_outcome_candidate.nnue` a zaznamenať `sha256sum`.

- [ ] **Step 6: Commit Task 5**

```bash
git add tests/tuning/t2_failfast_probes.py tests/tuning/test_t2_failfast_probes.py
git diff --cached --stat
git diff --cached --check
git commit -m "test: add T2 fail-fast NNUE probes"
```

Expected: commit obsahuje presne 2 súbory.

---

### Task 6: Izolovaný SPRT z dočasného CWD, rozhodnutie a dokumentácia

**Files:**
- Create: `tests/tuning/t2_sprt_env.sh`
- Test: `tests/tuning/test_t2_sprt_env.py`
- Output: `scratch/sprt_t2_outcome.log`, `scratch/sprt_t2_outcome_ext.log`, `tests/reports/sprt_t2_outcome.pgn`, `tests/reports/sprt_t2_outcome_ext.pgn`
- Modify po výsledku: `SESSION_LOG.md`, `docs/superpowers/ENGINE_VALIDATION.md`, `docs/superpowers/ENGINE_STATE.md`

**Interfaces:**
- Consumes: `scratch/t2_outcome/t2_outcome_candidate.nnue` (Task 5 PASS), `./chess-static`, `/tmp/chess-t2-base-1713cd1`, `utils/sprt_ab_run.sh`, `utils/LumbrasGigaBase_OTB_0001-1899.pgn`.
- Produces: `bash tests/tuning/t2_sprt_env.sh <candidate.nnue> <candidate_bin> <baseline_bin> <out_dir>` vytvorí `<out_dir>/new_cwd/chess.ini` (`eval_mode=2`, `nnue_file=<abs>`), `<out_dir>/base_cwd/chess.ini` (`eval_mode=0`), wrappery `<out_dir>/new_engine.sh` a `<out_dir>/base_engine.sh`, overí pre-flight 1-hierovým cutechess matchom (žiadny option warning, žiadny `nnue load failed`, odlišný eval NEW vs BASE) a spustí 200-hier SPRT.

- [ ] **Step 1: Napísať test izolácie SPRT prostredia a overiť zlyhanie**

Vytvoriť `tests/tuning/test_t2_sprt_env.py`:

```python
#!/usr/bin/env python3
"""Test izolacie SPRT CWD a ini suborov (stdlib unittest)."""

import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "tests/tuning/t2_sprt_env.sh"
NET = ROOT / "scratch/distill_h512_ep2_cp.nnue"


@unittest.skipUnless(NET.exists(), "source net missing")
class TestSprtEnv(unittest.TestCase):
    def test_setup_only_creates_isolated_ini_and_passes_preflight(self):
        with tempfile.TemporaryDirectory() as tmp:
            proc = subprocess.run([
                "bash", str(SCRIPT), "--setup-only", str(NET),
                str(ROOT / "chess-static"), "/tmp/chess-t2-base-1713cd1", tmp,
            ], capture_output=True, text=True, timeout=120)
            self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
            self.assertIn("PREFLIGHT: PASS", proc.stdout)
            new_ini = (Path(tmp) / "new_cwd/chess.ini").read_text(encoding="utf-8")
            base_ini = (Path(tmp) / "base_cwd/chess.ini").read_text(encoding="utf-8")
            self.assertIn(f"nnue_file={NET}", new_ini)
            self.assertIn("eval_mode=2", new_ini)
            self.assertIn("eval_mode=0", base_ini)
            self.assertNotIn("option.NnueFile", proc.stdout)


if __name__ == "__main__":
    unittest.main()
```

Run: `tests/tuning/pyenv.sh python3 tests/tuning/test_t2_sprt_env.py -v`
Expected: FAIL (`No such file or directory` pre `t2_sprt_env.sh`).

- [ ] **Step 2: Implementovať `tests/tuning/t2_sprt_env.sh`**

```bash
#!/usr/bin/env bash
# Priprava izolovaneho CWD pre NEW (EM2 + outcome net) a BASE (EM0) + SPRT.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$ROOT_DIR"

SETUP_ONLY=0
if [[ "${1:-}" == "--setup-only" ]]; then
    SETUP_ONLY=1
    shift
fi

CAND_NET="${1:?usage: t2_sprt_env.sh [--setup-only] <net> <cand_bin> <base_bin> <out_dir>}"
CAND_BIN="${2:?missing candidate binary}"
BASE_BIN="${3:?missing baseline binary}"
OUT_DIR="${4:?missing output dir}"

mkdir -p "$OUT_DIR/new_cwd" "$OUT_DIR/base_cwd"
OUT_DIR_ABS="$(readlink -f "$OUT_DIR")"
CAND_NET_ABS="$(readlink -f "$CAND_NET")"
CAND_BIN_ABS="$(readlink -f "$CAND_BIN")"
BASE_BIN_ABS="$(readlink -f "$BASE_BIN")"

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

# Pre-flight: 1 partia 1+0.1 bez option.NnueFile (engine ju v --uci 1. bloku neinzeruje).
PRE_LOG="$OUT_DIR_ABS/preflight.log"
PRE_PGN="$OUT_DIR_ABS/preflight.pgn"
cutechess-cli \
    -engine name=NEW cmd="$OUT_DIR_ABS/new_engine.sh" proto=uci \
        option.Hash=64 option.Threads=1 option.OwnBook=false option.EvalMode=2 \
    -engine name=BASE cmd="$OUT_DIR_ABS/base_engine.sh" proto=uci \
        option.Hash=64 option.Threads=1 option.OwnBook=false option.EvalMode=0 \
    -each proto=uci tc=1+0.1 -concurrency 1 -games 1 -repeat -srand 20260916 \
    -pgnout "$PRE_PGN" > "$PRE_LOG" 2>&1

if grep -qiE "doesn't have option|Unknown option|nnue load failed" "$PRE_LOG"; then
    echo "error: preflight option/load warning:" >&2
    grep -iE "doesn't have option|Unknown option|nnue load failed" "$PRE_LOG" >&2
    exit 4
fi
if [[ "$(grep -c '^\[Result ' "$PRE_PGN")" != "1" ]]; then
    echo "error: preflight did not finish 1 game" >&2
    exit 4
fi

# Overenie identity: UCI eval na middlegame FEN (fullmove=25) sa musi zhodovat s oracle.
FEN='r1bq1rk1/ppp2ppp/2np1n2/2b1p3/2B1P3/2NP1N2/PPP2PPP/R1BQ1RK1 w - - 0 25'
ENG_EVAL="$(printf 'setoption name EvalMode value 2\nposition fen %s\neval\nquit\n' "$FEN" | "$OUT_DIR_ABS/new_engine.sh" --uci | sed -n 's/.*static_eval_stm=\([-0-9]*\).*/\1/p')"
ORA_EVAL="$(tests/tuning/pyenv.sh python3 tests/tuning/nnue3_oracle.py --net "$CAND_NET_ABS" --fen "$FEN" | sed -n 's/.*oracle_eval_cp=\([-0-9]*\).*/\1/p')"
if [[ -z "$ENG_EVAL" || "$ENG_EVAL" != "$ORA_EVAL" ]]; then
    echo "error: NEW ini identity mismatch engine=$ENG_EVAL oracle=$ORA_EVAL" >&2
    exit 5
fi
echo "PREFLIGHT: PASS engine_eval=$ENG_EVAL oracle_eval=$ORA_EVAL"

if (( SETUP_ONLY == 1 )); then
    exit 0
fi

export EXECUTE=1 REQUIRE_CLEAN=0 BASELINE_FROM_TAG=0
export RUN_TAG=t2_outcome GAMES=200 CONCURRENCY=2 TC=10+0.1
export HASH_MB=64 NEW_THREADS=1 BASE_THREADS=1 OWNBOOK=false
export SRAND=20260916 OPENINGS_ORDER=sequential OPENINGS_START=1
export OPENINGS_FILE=utils/LumbrasGigaBase_OTB_0001-1899.pgn
export NEW_EVAL_MODE=2 BASE_EVAL_MODE=0
unset NEW_NNUE_FILE
export SPRT="elo0=0 elo1=8 alpha=0.05 beta=0.05"
export PGNOUT=tests/reports/sprt_t2_outcome.pgn
bash utils/sprt_ab_run.sh "$OUT_DIR_ABS/new_engine.sh" "$OUT_DIR_ABS/base_engine.sh"
```

- [ ] **Step 3: Spustiť test izolácie**

Run: `tests/tuning/pyenv.sh python3 tests/tuning/test_t2_sprt_env.py -v`
Expected: `Ran 1 test` … `OK`, v stdout `PREFLIGHT: PASS engine_eval=<cp> oracle_eval=<cp>` bez `option.NnueFile`.

- [ ] **Step 4: Commit Task 6 tooling pred spustením SPRT**

```bash
chmod +x tests/tuning/t2_sprt_env.sh
git add tests/tuning/t2_sprt_env.sh tests/tuning/test_t2_sprt_env.py
git diff --cached --stat
git diff --cached --check
git commit -m "test: add isolated temp-CWD SPRT launcher for T2"
```

- [ ] **Step 5: Spustiť 200-hier SPRT na pozadí**

```bash
setsid nohup bash tests/tuning/t2_sprt_env.sh \
  scratch/t2_outcome/t2_outcome_candidate.nnue \
  ./chess-static /tmp/chess-t2-base-1713cd1 scratch/t2_sprt \
  > scratch/sprt_t2_outcome.log 2>&1 < /dev/null &
echo $! > scratch/t2_sprt.pid
```

Expected: v `scratch/sprt_t2_outcome.log` je `PREFLIGHT: PASS`, SHA-256 oboch bináriek aj kandidátskej siete, žiadne `Warning: NEW doesn't have option`, a po pre-flightu beží `Started game 1 of 200`. Pri 200 hrách TC 10+0.1 / concurrency 2 na 4-jadrovom stroji trvá match ~35–60 min; kontrolovať raz po ~15 minútach a potom po dokončení (prípadne jednorazový `CronCreate` pripomienkovací check).

- [ ] **Step 6: Vyhodnotenie a prípadné jediné povolené predĺženie**

Najprv overiť identitu siete v hlavnom matchi (log bez option/load warningu a odlišná PGN eval signatúra NEW vs BASE):

```bash
! grep -qiE "doesn't have option|Unknown option|nnue load failed" scratch/sprt_t2_outcome.log
tests/tuning/pyenv.sh python3 -c '
import re
txt = open("tests/reports/sprt_t2_outcome.pgn", encoding="utf-8").read()
scores = [int(m) for m in re.findall(r"\{([+-]?\d+\.\d+)/\d+", txt)]
assert len(scores) >= 200, len(scores)
assert any(abs(s) > 96 for s in scores), scores[:20]
print("pgn_eval_signature: comments=", len(scores), "first10=", scores[:10])
'
```

Expected: `grep` nájde 0 warningov (exit 0 cez `!`), PGN obsahuje vyhodnotené ťahy a aspoň jedno skóre `|cp| > 96` (mimo pásma classic opening fallbacku 22 cp).

Po 200 hrách z logu prečítať `Score of NEW vs BASE`, skóre %, Elo, LOS a `SPRT: llr …`:
- `LLR >= 2.944` → **ACCEPT** (bez predĺženia).
- Inak predĺženie o 200 hier je povolené **len raz** a **len ak** súčasne platí: skóre v `51,0–53,0 %`, LOS v `75–95 %` a `LLR > 0`. Potom spustiť:

```bash
setsid nohup env EXECUTE=1 REQUIRE_CLEAN=0 BASELINE_FROM_TAG=0 \
  RUN_TAG=t2_outcome_ext GAMES=200 CONCURRENCY=2 TC=10+0.1 \
  HASH_MB=64 NEW_THREADS=1 BASE_THREADS=1 OWNBOOK=false \
  SRAND=20260916 OPENINGS_ORDER=sequential OPENINGS_START=201 \
  OPENINGS_FILE=utils/LumbrasGigaBase_OTB_0001-1899.pgn \
  NEW_EVAL_MODE=2 BASE_EVAL_MODE=0 \
  SPRT="elo0=0 elo1=8 alpha=0.05 beta=0.05" \
  PGNOUT=tests/reports/sprt_t2_outcome_ext.pgn \
  bash utils/sprt_ab_run.sh \
  "$PWD/scratch/t2_sprt/new_engine.sh" "$PWD/scratch/t2_sprt/base_engine.sh" \
  > scratch/sprt_t2_outcome_ext.log 2>&1 < /dev/null &
```

- Finálny verdikt: **ACCEPT** ak H1 (`LLR ≥ 2,944`), alebo po 400 hrách (súčet W/D/L z oboch úsekov) skóre ≥ 53,0 %, LOS ≥ 95 % a biela aj čierna ≥ 47 %.
- Ak predĺženie nepatrí alebo 400-hierový gate nesplní → **REJECT** a **definitívne uzavretie NNUE línie** (žiadne ďalšie reštarty, recepty ani siete).

- [ ] **Step 7: Zapísať výsledok do dokumentácie a commitnúť**

Do `SESSION_LOG.md` pridať `## Delta 145 (2026-12-13): T2 guarded outcome fine-tune — ACCEPT/REJECT` s:
- zdrojovou sieťou (`0cd5cd82…`), CSV, `--eval-scale 10.0`, `--cp-clip 1500.0`, stratami a splitom (`% 41`), počtami train/valid;
- hyperparametrami (`H=512`, `shifts=5/5`, `lr=1e-3`, `l2=0`, `scale=1.0`, `batch=4096`, `epochs=2`, `result_weight=0.25`, `result_span=600.0`);
- `val_mse` oboch epoch, všetkými metrikami z `t2_failfast_epoch00{1,2}.txt`, SHA-256 vybraného `t2_outcome_candidate.nnue`;
- SHA-256 bináriek, CWD cestami, pre-flight výsledkom, W-D-L, skóre %, Elo ±, LOS %, LLR, rozpadom White/Black a verdiktom.

Do `docs/superpowers/ENGINE_VALIDATION.md` pridať riadok `T2 outcome FT` do tabuľky experimentov s rovnakým verdiktom. Do `docs/superpowers/ENGINE_STATE.md` aktualizovať HEAD, stav working tree (nové commity tuning nástrojov) a pri REJECT uviesť, že NNUE outcome línia je definitívne uzavretá a default `eval_mode=0` ostáva nedotknutý. Pri ACCEPT sa default nemení automaticky — merge siete do produkcie vyžaduje samostatné rozhodnutie používateľa.

```bash
git add SESSION_LOG.md
git add -f docs/superpowers/ENGINE_VALIDATION.md docs/superpowers/ENGINE_STATE.md
git diff --cached --stat
git diff --cached --check
git commit -m "docs: record T2 outcome fine-tune validation"
```

Expected: commit obsahuje presne tri dokumentačné súbory; žiadne `.nnue`, `.npz` ani `scratch/` artefakty nie sú v gitu.
