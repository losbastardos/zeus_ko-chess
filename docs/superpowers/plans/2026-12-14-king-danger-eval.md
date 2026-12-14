# King-danger eval v1 Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Doplniť do classic evalu MG-only king-danger výpočet z reálnych útokov N/B/R/Q a konzervatívnych safe checks s presným python-chess regresným oracle.

**Architecture:** `MOB_BLOCK` zachová raw defended masky a count/weight útočníkov do `bb_king_zone2`. Po oboch mobility farbách sa doplnia kráľovské a pešiacke obrany; safe-check prechod beží len pri count≥2 a queen. Danger sa aplikuje pred EVAL_DEBUG_DUMP/tapering.

**Tech Stack:** x86-64 NASM, `src/eval.asm`, `src/eval_tune.inc`, Python 3 + existujúci `tests/tuning/.venv/bin/python` s python-chess, UCI `evaldiff`, Make `variant-static`.

## Global Constraints

- Špecifikácia: `docs/superpowers/specs/2026-12-14-king-danger-eval-design.md`.
- N/B váha 2, R 3, Q 5; count≥2 a aspoň jedna dáma; `KD_ATTACK_SCALE=4`, `KD_SAFE_SCALE=4`, `KD_CAP=160`, MG-only.
- G29 po `Kxe2`: čierni Nd6/Bg7/Qc7, count=3, weight=9, safe=0, danger=72 MG; biely danger 0.
- Safe check je len aproximácia na aktuálnej occupancy, nie plná legálna/pin analýza.
- Žiadna offside dáma, zmeny ostatných váh, searchu alebo NNUE.
- Komentáre a dokumentácia po slovensky, commity po anglicky.
- `ENABLE_KING_DANGER` default 1; nulový danger musí byť bit-exakt s disabled buildom.
- Worktree sa vytvorí až pri execution cez `superpowers:using-git-worktrees`.

---

### Task 1: Python-chess oracle a červené regresné testy

**Files:**
- Create: `tests/test_king_danger.py`

**Interfaces:**
- Consumes: `make variant-static`, UCI `position fen ...`, `evaldiff`, python-chess `Board.attacks`, `BB_KING_ATTACKS`, `BB_PAWN_ATTACKS`.
- Produces: `danger_metrics(board, color) -> (count, weight, safe_units, danger)`, `signed_white_danger(board)`, MG delta testy pre kd0/kd1 buildy.

- [x] **Step 1: Vytvoriť worktree a overiť baseline**

```bash
git worktree add .worktrees/king-danger-eval -b feat/king-danger-eval
cd .worktrees/king-danger-eval
make test
```

Expected: `regression tests passed`.

- [x] **Step 2: Napísať kompletný test**

Vytvoriť `tests/test_king_danger.py` s týmto obsahom:

```python
#!/usr/bin/env python3
import chess
import re
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
PY = ROOT / "tests" / "tuning" / ".venv" / "bin" / "python"
WEIGHTS = {chess.KNIGHT: 2, chess.BISHOP: 2, chess.ROOK: 3, chess.QUEEN: 5}
G29 = "Qn3rk1/2q2pbp/p2n2p1/1p4P1/3P3P/P3P3/1P1NK3/R1B4R b - - 0 19"
SAFE = "7k/8/8/8/8/1r6/q7/4K3 b - - 0 1"
DEFENDED = "7k/8/8/8/8/1r6/q1P1P3/R3K3 b - - 0 1"
START = chess.STARTING_FEN
SINGLE = "7k/8/8/8/8/8/q7/4K3 b - - 0 1"
NO_QUEEN = "7k/8/8/8/8/1n6/r7/4K3 b - - 0 1"
BLOCKED = "4q2k/8/8/8/8/8/4p3/4K3 b - - 0 1"


def zone2(king):
    zone = int(chess.BB_KING_ATTACKS[king] | chess.BB_SQUARES[king])
    for sq in chess.scan_forward(chess.BB_KING_ATTACKS[king]):
        zone |= int(chess.BB_KING_ATTACKS[sq])
    return zone


def danger_metrics(board, color):
    enemy = not color
    king = board.king(enemy)
    zone = zone2(king)
    own = int(board.occupied_co[color])
    defended = []
    for side in (color, enemy):
        mask = 0
        for sq in board.pieces(chess.PAWN, side):
            mask |= int(chess.BB_PAWN_ATTACKS[side][sq])
        for piece_type in (chess.KNIGHT, chess.BISHOP, chess.ROOK, chess.QUEEN, chess.KING):
            for sq in board.pieces(piece_type, side):
                mask |= int(board.attacks(sq))
        defended.append(mask)
    checks = {}
    for piece_type in WEIGHTS:
        tmp = board.copy(stack=False)
        tmp.set_piece_at(king, chess.Piece(piece_type, enemy))
        checks[piece_type] = int(tmp.attacks(king))
    count = weight = safe_units = 0
    queen = False
    for piece_type, piece_weight in WEIGHTS.items():
        for sq in board.pieces(piece_type, color):
            attacks = int(board.attacks(sq))
            if attacks & ~own & zone:
                count += 1
                weight += piece_weight
                queen |= piece_type == chess.QUEEN
            if attacks & ~own & checks[piece_type] & ~defended[1]:
                safe_units += piece_weight
    danger = 0 if count < 2 or not queen else min(160, 4 * weight * (count - 1) + 4 * safe_units)
    return count, weight, safe_units, danger


def signed_white_danger(board):
    return danger_metrics(board, chess.WHITE)[3] - danger_metrics(board, chess.BLACK)[3]


def mirrored(fen):
    board = chess.Board(fen)
    board.apply_mirror()
    return board.fen()


def eval_mg(engine, fen):
    proc = subprocess.run(
        [str(engine), "--uci"], input=f"uci\nposition fen {fen}\nevaldiff\nquit\n",
        text=True, capture_output=True, timeout=10, check=True,
    )
    match = re.search(r"score=(-?\d+) mg=(-?\d+) eg=(-?\d+) phase=(\d+)", proc.stdout)
    if not match:
        raise AssertionError(proc.stdout)
    return int(match.group(2))


class KingDangerTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.TemporaryDirectory(prefix="king_danger_")
        tmp = Path(cls.tmp.name)
        cls.engines = {}
        for enabled in (0, 1):
            out = tmp / f"kd{enabled}"
            subprocess.run([
                "make", "variant-static", f"OUT={out}",
                f"DEFINES=-DENABLE_KING_DANGER={enabled} -DEVAL_DEBUG_DUMP=1",
                f"OBJDIR_VARIANT={tmp / ('obj' + str(enabled))}",
            ], cwd=ROOT, check=True, capture_output=True, text=True)
            cls.engines[enabled] = out

    @classmethod
    def tearDownClass(cls):
        cls.tmp.cleanup()

    def assert_delta(self, fen):
        expected = signed_white_danger(chess.Board(fen))
        disabled = eval_mg(self.engines[0], fen)
        enabled = eval_mg(self.engines[1], fen)
        self.assertEqual(enabled - disabled, expected, fen)

    def test_g29_oracle_metadata_and_delta(self):
        self.assertEqual(danger_metrics(chess.Board(G29), chess.BLACK), (3, 9, 0, 72))
        self.assert_delta(G29)
        self.assert_delta(mirrored(G29))

    def test_safe_and_defended_checks(self):
        self.assertEqual(danger_metrics(chess.Board(SAFE), chess.BLACK), (2, 8, 8, 64))
        self.assertEqual(danger_metrics(chess.Board(DEFENDED), chess.BLACK), (2, 8, 5, 52))
        self.assert_delta(SAFE)
        self.assert_delta(DEFENDED)

    def test_zero_cases_and_startpos(self):
        for fen in (START, SINGLE, NO_QUEEN, BLOCKED):
            self.assertEqual(signed_white_danger(chess.Board(fen)), 0, fen)
            self.assert_delta(fen)


if __name__ == "__main__":
    unittest.main()
```

- [x] **Step 3: Spustiť test a overiť RED**

Run: `tests/tuning/.venv/bin/python tests/test_king_danger.py`
Expected: FAIL. G29 metadata prejde, ale MG delta je `0 != -72`; safe prípady tiež zlyhajú, pretože kd0 a kd1 sú zatiaľ rovnaké.

- [x] **Step 4: Commit iba testu**

```bash
git add tests/test_king_danger.py
git commit -m "test: add king danger eval oracle"
```

---

### Task 2: Attack count/weight a defended masky

**Files:**
- Modify: `src/eval_tune.inc`
- Modify: `src/eval.asm:163-279,502-513,610-640,845-876,1062-1082`
- Test: `tests/test_king_danger.py`

**Interfaces:**
- Consumes: `WEIGHTS` a oracle z Task 1.
- Produces: `KD_MOB_HOOK` (raw defended + count/weight/queen), `KD_DEFEND_COLOR` (kráľ+pešiaci), MG danger zatiaľ bez safe časti.

- [x] **Step 1: Pridať konštanty a lokálny layout**

Do `src/eval_tune.inc` za tropizmus:

```nasm
king_attack_weights: db 0, 0, 2, 2, 3, 5, 0
KD_MIN_ATTACKERS equ 2
KD_ATTACK_SCALE equ 4
KD_SAFE_SCALE equ 4
KD_CAP equ 160
```

Do `src/eval.asm` za `%define EVAL_DEBUG_DUMP 0` a k `extern` deklaráciám:

```nasm
%ifndef ENABLE_KING_DANGER
%define ENABLE_KING_DANGER 1
%endif
```

V `evaluate` zmeniť `sub rsp, 128` na `sub rsp, 192`. Nové offsety:

```text
-136/-144 defended W/B qword
-152/-148 count W/B dword
-160/-156 weight W/B dword
-164/-163 queen flag W/B byte
-172/-168 safe W/B dword
-184 dočasná check maska qword
```

Za inicializáciu tropizmu pridať:

```nasm
%if ENABLE_KING_DANGER
    lea rdi, [rbp - 192]
    mov ecx, 7
    xor eax, eax
    rep stosq
%endif
```

- [x] **Step 2: Zachovať raw útoky a count/weight v mobility**

Pred `MOB_BLOCK` pridať a v ňom nahradiť `and rcx, [rbp - 112]` za `KD_MOB_HOOK`:

```nasm
%macro KD_MOB_HOOK 0
%if ENABLE_KING_DANGER
    mov rdi, [rbp - 128]
    lea rsi, [rbp - 136]
    or [rsi + rdi*8], rcx
    and rcx, [rbp - 112]
    mov rax, rcx
    lea rsi, [rbp - 88]
    mov rdx, [rsi + rdi*8]
    and rax, rdx
    jz %%done
    lea rsi, [rbp - 152]
    inc dword [rsi + rdi*4]
    lea rsi, [king_attack_weights]
    movzx eax, byte [rsi + r14]
    lea rsi, [rbp - 160]
    add [rsi + rdi*4], eax
    cmp r14d, QUEEN
    jne %%done
    mov byte [rbp - 164 + rdi], 1
%%done:
%else
    and rcx, [rbp - 112]
%endif
%endmacro
```

`rcx` ostane filtrovaná attack maska pre pôvodný `popcnt`; `r12/r13/rbx` sa nemenia.

- [x] **Step 3: Doplniť obranu kráľa a pešiakov po každej mobility farbe**

Pridať `extern bb_king_attacks` a pred `MOB_BLOCK` makrá tento helper. Vložiť `KD_DEFEND_COLOR` po štyroch `MOB_BLOCK` pred `lea rbx, [board]`:

```nasm
%macro KD_DEFEND_COLOR 0
%if ENABLE_KING_DANGER
    mov rdi, [rbp - 128]
    mov rdx, rdi
    shl rdx, 2
    lea rsi, [rbp - 64]
    sub rsi, rdx
    mov eax, [rsi]
    lea rdx, [bb_king_attacks]
    mov rax, [rdx + rax*8]
    lea rsi, [rbp - 136]
    or [rsi + rdi*8], rax
    mov rdx, rdi
    shl rdx, 3
    lea rsi, [rbp - 8]
    sub rsi, rdx
    mov rax, [rsi]
    test r13d, r13d
    jnz %%black
    mov rcx, rax
    shl rcx, 7
    mov rdx, [file_masks]
    not rdx
    and rcx, rdx
    shl rax, 9
    mov rdx, [file_masks + 56]
    not rdx
    and rax, rdx
    jmp %%save
%%black:
    mov rcx, rax
    shr rcx, 7
    mov rdx, [file_masks + 56]
    not rdx
    and rcx, rdx
    shr rax, 9
    mov rdx, [file_masks]
    not rdx
    and rax, rdx
%%save:
    or rcx, rax
    mov rdi, [rbp - 128]
    lea rsi, [rbp - 136]
    or [rsi + rdi*8], rcx
%endif
%endmacro
```

- [x] **Step 4: Aplikovať attack danger pred debug dump**

Vložiť po tropizmus pred `%if EVAL_DEBUG_DUMP = 1`:

```nasm
%if ENABLE_KING_DANGER
    mov ecx, [rbp - 152]
    cmp ecx, KD_MIN_ATTACKERS
    jl .kd_white_done
    cmp byte [rbp - 164], 0
    je .kd_white_done
    mov eax, [rbp - 160]
    dec ecx
    imul eax, ecx
    imul eax, KD_ATTACK_SCALE
    cmp eax, KD_CAP
    jle .kd_white_cap
    mov eax, KD_CAP
.kd_white_cap:
    add r15d, eax
.kd_white_done:
    mov ecx, [rbp - 148]
    cmp ecx, KD_MIN_ATTACKERS
    jl .kd_black_done
    cmp byte [rbp - 163], 0
    je .kd_black_done
    mov eax, [rbp - 156]
    dec ecx
    imul eax, ecx
    imul eax, KD_ATTACK_SCALE
    cmp eax, KD_CAP
    jle .kd_black_cap
    mov eax, KD_CAP
.kd_black_cap:
    sub r15d, eax
.kd_black_done:
%endif
```

- [x] **Step 5: Overiť attack časť**

Run: `tests/tuning/.venv/bin/python tests/test_king_danger.py KingDangerTest.test_g29_oracle_metadata_and_delta KingDangerTest.test_zero_cases_and_startpos`
Expected: PASS; G29 má safe=0, takže 72 MG sedí. Safe test zatiaľ nesmie byť súčasť tohto kroku.

- [x] **Step 6: Commit**

```bash
git add src/eval.asm src/eval_tune.inc tests/test_king_danger.py
git commit -m "feat: evaluate king zone attackers"
```

---

### Task 3: Gated safe-check prechod

**Files:**
- Modify: `src/eval.asm:163-279,845-876,1062-1082`
- Test: `tests/test_king_danger.py`

**Interfaces:**
- Consumes: defended W/B, count/weight/queen a lokál `-184`.
- Produces: `KD_SAFE_BLOCK` a safe W/B príspevok do existujúceho danger výpočtu.

- [x] **Step 1: Pridať safe-check makro**

Pred `MOB_BLOCK` pridať:

```nasm
%macro KD_SAFE_BLOCK 3
%if ENABLE_KING_DANGER
    mov r14d, %2
    mov rdi, [rbp - 128]
    lea rsi, [rbp - 68]
    mov eax, [rsi + rdi*4]
%if %3 == 0
    lea rdx, [bb_knight_attacks]
    mov rax, [rdx + rax*8]
%else
    mov rdx, [bb_occ]
  %if %3 == 1
    call bb_attacks_bishop
  %elif %3 == 2
    call bb_attacks_rook
  %else
    call bb_attacks_queen
  %endif
%endif
    mov [rbp - 184], rax
    mov rax, [rbp - 120]
    mov rbx, [rax + %1]
%%loop:
    test rbx, rbx
    jz %%done
    bsf r12, rbx
    lea rax, [rbx - 1]
    and rbx, rax
%if %3 == 0
    lea rax, [bb_knight_attacks]
    mov rcx, [rax + r12*8]
%else
    mov eax, r12d
    mov rdx, [bb_occ]
  %if %3 == 1
    call bb_attacks_bishop
  %elif %3 == 2
    call bb_attacks_rook
  %else
    call bb_attacks_queen
  %endif
    mov rcx, rax
%endif
    and rcx, [rbp - 112]
    and rcx, [rbp - 184]
    mov rdi, [rbp - 128]
    xor edi, 1
    lea rsi, [rbp - 136]
    mov rdx, [rsi + rdi*8]
    not rdx
    and rcx, rdx
    jz %%loop
    mov rdi, [rbp - 128]
    lea rsi, [king_attack_weights]
    movzx eax, byte [rsi + r14]
    lea rsi, [rbp - 172]
    add [rsi + rdi*4], eax
%%done:
%endif
%endmacro
```

- [x] **Step 2: Spustiť druhý prechod až po oboch defended mapách**

Po `.mob_color` slučke a pred `KING SAFETY` pridať:

```nasm
%if ENABLE_KING_DANGER
    mov qword [rbp - 128], 0
.kd_safe_color:
    mov rdi, [rbp - 128]
    cmp dword [rbp - 152 + rdi*4], KD_MIN_ATTACKERS
    jl .kd_safe_next
    cmp byte [rbp - 164 + rdi], 0
    je .kd_safe_next
    mov r12, rdi
    mov r13d, r12d
    shl r13d, 3
    lea rax, [bb_side]
    mov rax, [rax + r12*8]
    not rax
    mov [rbp - 112], rax
    lea rax, [r12 + r12*2]
    shl rax, 4
    lea rdx, [bb_pieces]
    add rax, rdx
    add rax, BB_KNIGHT_SLOT_OFF
    mov [rbp - 120], rax
    KD_SAFE_BLOCK 0, KNIGHT, 0
    KD_SAFE_BLOCK 8, BISHOP, 1
    KD_SAFE_BLOCK 16, ROOK, 2
    KD_SAFE_BLOCK 24, QUEEN, 3
.kd_safe_next:
    inc qword [rbp - 128]
    cmp qword [rbp - 128], 2
    jl .kd_safe_color
    lea rbx, [board]
%endif
```

Po bloku pokračuje existujúci king safety s `[rbp-128]=2`; tento index už ďalej nepoužíva.

- [x] **Step 3: Pripočítať safe_units v danger**

V bielej vetve pred cap pridať:

```nasm
    mov edx, [rbp - 172]
    imul edx, KD_SAFE_SCALE
    add eax, edx
```

V čiernej vetve pred cap pridať:

```nasm
    mov edx, [rbp - 168]
    imul edx, KD_SAFE_SCALE
    add eax, edx
```

- [x] **Step 4: Spustiť kompletný oracle**

Run: `tests/tuning/.venv/bin/python tests/test_king_danger.py`
Expected: 3 testy PASS: G29 + mirror, safe/defended, zero cases.

- [x] **Step 5: Commit**

```bash
git add src/eval.asm tests/test_king_danger.py
git commit -m "feat: add conservative safe checks to king danger"
```

---

### Task 4: Build, perft, review a silové gate

**Files:**
- Modify: `AGENTS.md`
- Modify: `docs/superpowers/ENGINE_STATE.md`
- Modify: `docs/superpowers/ENGINE_VALIDATION.md`
- Modify: `SESSION_LOG.md`

**Interfaces:**
- Consumes: Task 1–3 commity.
- Produces: zdokumentovaný, reviewnutý kandidát na merge; SPRT rozhodnutie.

- [x] **Step 1: Základná verifikácia**

```bash
make test
printf '2\nperft 4\nperft 5\nquit\n' | ./chess-static
```

Expected: regression PASS, 197281, 4865609. `git diff --check` bez chýb.

- [x] **Step 2: Nezávislý review**

Povoliť read-only adversariálny review `git diff master...HEAD`. Kontrola: raw vs filtered attacks, oba pawn smery, queen flag, safe defended strana, cap/znamienka, `rbx` a stack alignment, nulový-delta test. Ak je nález, vrátiť sa k príslušnému TDD tasku.

- [x] **Step 3: Benchmark a strength gate**

```bash
make bench-report RUNS=3
make strength-gate
```

Zapísať median NPS, spread a strength výsledok. NPS meriť na voľnom stroji.

- [x] **Step 4: SPRT podľa eval pravidla**

```bash
make sprt-ab CANDIDATE=./chess-static BASELINE=./chess-static-before-kd EXECUTE=1
```

`chess-static-before-kd` vytvoriť z čistého parent buildu pred kandidátom a overiť jeho identitu EM0. Neinterpretovať G29 ako Elo dôkaz; rozhodovať podľa SPRT a projektového prahu.

- [x] **Step 5: Aktualizovať dokumentáciu a commit**

Do `AGENTS.md` doplniť nové KD konštanty a safe-check limit; do `ENGINE_STATE.md` MG model a lokálne defended mapy; do `ENGINE_VALIDATION.md` presné test/bench/gate/SPRT výsledky; do `SESSION_LOG.md` G29 oracle 72 MG, safe prípady 64/52 MG a finálny verdikt.

```bash
git add AGENTS.md docs/superpowers/ENGINE_STATE.md docs/superpowers/ENGINE_VALIDATION.md SESSION_LOG.md
git commit -m "docs: record king danger validation"
```

Ak sú niektoré ignorované dokumenty už trackované, použiť `git add -f` iba na ne. Nespracovať predexistujúce dirty README/tuning/SPRT súbory.

---

## Výsledok validácie (Task 4, 2026-12-14) — REJECT

- **Commity:** `f14717b` (oracle), `f626d16` (attack count/weight + defended mapy), `1535a5e` (fix pešiackych masiek), `7a5a491` (gated safe checks), `6719b3e` (fix skórovania všetkých figúr rovnakého typu po whole-branch review).
- **Build identity:** kandidát `./chess-static` `6719b3e` (`81541e88d02d55373c9087fe7d37ab8c550449686efe6573e716e158a20b3eaf`); baseline `./chess-static-before-kd` z čistého `git archive 477ad00` (`25c63557676327add0d5d5cc6e0fe1344af4d3539b7f6c93a3fb0e48cc09cb1e`). EM0 identita overená 100 % zhodou score/nodes/PV/bestmove voči buildu `6719b3e` s `ENABLE_KING_DANGER=0` (startpos d1–12, G29 d12, midgame d12; Arasan d6 18/200).
- **Korektnosť:** `tests/test_king_danger.py` 4/4 PASS (G29 72 MG, SAFE 64 MG, DEFENDED 52 MG, TWO_ROOKS_SAFE 132 MG, zero cases 0 MG); `make test` PASS; perft 4 = 197 281, perft 5 = 4 865 609; `git diff --check` čistý.
- **Bench (`make bench-report RUNS=3`):** kandidát median 784 361 NPS (spread 0,38 %, `spread_pct=0`, nodes 1 876 193) vs baseline 863 310 NPS (nodes 2 535 544) → −9,14 % NPS.
- **Strength gate (`make strength-gate`): FAIL** — BF d14 1/3 (min 1), Arasan d6 13/200 (min 14); baseline `477ad00` aj kd0 build 18/200.
- **SPRT:** `make sprt-ab CANDIDATE=./chess-static BASELINE=./chess-static-before-kd BASELINE_FROM_TAG=0 OPENINGS_FILE=/var/www/html/chess/utils/LumbrasGigaBase_OTB_0001-1899.pgn EXECUTE=1` → 200 hier **63–54–83** (52,25 %), Elo **+15,6 ± 36,9**, LOS **79,7 %**, **LLR 0,263** (hranice ±2,94). `BASELINE_FROM_TAG=0` bolo nutné, pretože default `1` by nahradil `BASELINE=` starším tagom `master-baseline` (`4e7898d`).
- **Verdikt: REJECT — nemergovať do `master`.** H1 nebolo dosiahnuté a strength gate zlyhal. `AGENTS.md`, `ENGINE_STATE.md`, `ENGINE_VALIDATION.md` a `SESSION_LOG.md` (lokálne gitignored súbory v hlavnom checkouti, netrackované v gite) sú aktualizované v mieste; do gitu sa commituje iba tento trackovaný plán.
