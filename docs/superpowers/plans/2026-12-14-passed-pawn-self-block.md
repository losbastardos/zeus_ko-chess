# Passed pawn self-block fix Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Odstrániť z cesty passera jeho vlastné políčko, aby sa pešiak nepočítal ako blokér vo vlastnej ceste.

**Architecture:** V `eval_passed_scale` sa pred počítaním voľných políčok odstráni najvyšší bit cesty (aktuálny pešiak). Ostatné váhy a eval termy sa nemenia.

**Tech Stack:** x86-64 NASM, `src/eval.asm`, Python 3, UCI `evaldiff`.

## Global Constraints

- Jediná produkčná zmena je v `src/eval.asm` funkcii `eval_passed_scale`.
- Očakávanie pre čierny e2: cesta e1+e2 → e1, `blk 2 → 4`, `r 96 → 128`, bonus `45 → 60 cp`, MG `120 → 135`.
- Neprestavovať váhy ani ostatné eval/search časti.
- Najprv RED test, potom minimálna oprava a GREEN test; `make test`, perft 4/5 a strength gate.

---

### Task 1: TDD oprava self-blocku passera

**Files:**
- Create: `tests/test_passed_pawn_self_block.py`
- Modify: `src/eval.asm:446-460`

**Interfaces:**
- Consumes: `eval_passed_scale(rsi=path_mask, r8d=white_king)` a UCI `evaldiff`.
- Produces: opravená `blk` a MG pre FEN G29.

- [ ] **Step 1: Vytvoriť worktree**

```bash
git worktree add .worktrees/passed-pawn-self-block -b fix/passed-pawn-self-block
cd .worktrees/passed-pawn-self-block
make test
```

Expected: `regression tests passed`.

- [ ] **Step 2: Napísať červený test**

Vytvoriť `tests/test_passed_pawn_self_block.py`:

```python
#!/usr/bin/env python3
import re
import subprocess
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
ENGINE = ROOT / "chess-static"
FEN = "Qn2nrk1/2q2pbp/p5p1/1p4P1/3P3P/P3P3/1P1NpK2/R1B4R b - - 0 18"


class PassedPawnSelfBlockTest(unittest.TestCase):
    def test_black_e2_is_not_counted_as_path_blocker(self):
        proc = subprocess.run(
            [str(ENGINE), "--uci"],
            input=f"uci\nposition fen {FEN}\nevaldiff\nquit\n",
            text=True, capture_output=True, check=True, timeout=10,
        )
        match = re.search(r"score=(-?\d+) mg=(-?\d+) eg=(-?\d+) phase=(\d+)", proc.stdout)
        self.assertIsNotNone(match, proc.stdout)
        self.assertEqual(int(match.group(2)), 135, proc.stdout)


if __name__ == "__main__":
    unittest.main()
```

Spustiť `python3 tests/test_passed_pawn_self_block.py`.
Expected: FAIL, skutočné MG je 120 namiesto očakávaných 135.

- [ ] **Step 3: Minimálna produkčná oprava**

V `src/eval.asm` v `eval_passed_scale` po `push rdx` pridať:

```nasm
    bsr rax, rsi
    btr rsi, rax                ; aktualny pesiac nie je blocker vlastnej cesty
```

Tým sa z cesty odstráni najvyššia figúra (aktuálny pešiak). Pred tým `popcnt r11, rsi` a výpočet `blk` zostáva nezmenený.

- [ ] **Step 4: Spustiť GREEN a sanity**

```bash
python3 tests/test_passed_pawn_self_block.py
make test
printf '2\nperft 4\nperft 5\nquit\n' | ./chess-static
make strength-gate
```

Expected: test OK, regression PASS, perft 197281 a 4865609. Strength gate zaznamenať presný výsledok.

- [ ] **Step 5: Review a commit**

Nezávislý read-only review diffu: maska odstraňuje práve najvyšší bit, `bsr` je vždy na neprázdnej ceste, `blk` a `r8` zostávajú správne, žiadna zmena ostatných váh. Potom:

```bash
git add tests/test_passed_pawn_self_block.py src/eval.asm
git commit -m "fix: exclude current pawn from passed path"
```
