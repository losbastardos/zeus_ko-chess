# Task 43 Deep Non-PV RFP Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Pridať mate-safe reverse futility pruning pre depth 4–5 výhradne v null-window uzloch bez TT ťahu a prijať ho iba pri SPRT ACCEPT.

**Architecture:** Existujúci RFP blok v negamax sa doplní o prísnejšiu vetvu pre vyššiu hĺbku. Depth 1–3 pôjde pôvodnou cestou; nová vetva použije už vypočítaný statický eval, improving a TT stav bez nových globálov alebo rekurzie.

**Tech Stack:** x86-64 NASM, Makefile, chess-static, cutechess-cli, `utils/sprt_ab_run.sh`.

## Global Constraints

- Komentáre po slovensky, commit messages po anglicky.
- Pracovať v izolovanom worktree; baseline je aktuálny `master-baseline`.
- Žiadne ďalšie search/eval zmeny v tomto kandidátovi.
- Len SPRT H1 ACCEPT oprávňuje merge; inak úplný revert kandidáta.

### Task 43: Hlbší non-PV RFP

**Files:**
- Modify: `src/search/40_negamax_a.asm:359-381`
- Modify: `docs/superpowers/plans/TODO_OPEN.md`
- Modify: `SESSION_LOG.md`
- Test: `tests/regression.sh`, existujúce perft a strength gate

**Interfaces:**
- Consumes: `negamax(depth=rdi, alpha=rsi, beta=rdx, allow_null=rcx)`, `tt_move` v `r14`, statický eval a improving v lokálnych slotov.
- Produces: skorý návrat `eax = static_eval - margin` pre kvalifikované depth 4–5 null-window uzly; žiadne nové verejné rozhranie.

- [ ] **Step 1: Vytvoriť izolovaný worktree a potvrdiť baseline**

```bash
git worktree add .worktrees/task43-deep-rfp -b task43-deep-rfp master-baseline
cd .worktrees/task43-deep-rfp
make chess-static && make test
printf "2\nperft 5\nquit\n" | ./chess-static
```

Expected: `regression tests passed`, perft `4865609`.

- [ ] **Step 2: Implementovať minimálnu vetvu**

V RFP bloku ponechať pôvodnú depth 1–3 cestu a pred výpočet margin pridať:

```nasm
    mov ecx, dword [rbp - 56]
    mov rdx, [rbp - 8]
    cmp rdx, 4
    jl .rfp_margin
    cmp rdx, 5
    jg .rfp_done
    mov rax, [rbp - 24]
    sub rax, [rbp - 16]
    cmp rax, 1
    jne .rfp_done
    test r14d, r14d
    jnz .rfp_done
    cmp dword [singular_excl], 0
    jne .rfp_done
    mov rax, [rbp - 24]
    cmp rax, MATE_SCORE - 60
    jge .rfp_done
    cmp rax, -MATE_SCORE + 60
    jle .rfp_done
.rfp_margin:
    imul edx, edx, 120
```

Zvyšok existujúceho margin/improving a return kódu ostane nezmenený. Pôvodný limit `depth <= 3` sa nahradí touto disjunktnou kontrolou.

- [ ] **Step 3: Spustiť lokálnu korektnostnú bránu**

```bash
make chess-static && make test
printf "2\nperft 5\nquit\n" | ./chess-static
printf "uci\nisready\nposition startpos\ngo depth 8\nquit\n" | ./chess-static --uci
make strength-gate
```

Expected: regression PASS, perft `4865609`, legálne `bestmove`, BF min 1 a žiadny nový výrazný Arasan prepad.

- [ ] **Step 4: Spustiť nezávislý SPRT**

```bash
make sprt-ab CANDIDATE="$PWD/chess-static" EXECUTE=1 BASELINE_FROM_TAG=0
```

Ak wrapper neakceptuje tieto argumenty, použiť `utils/sprt_ab_run.sh` s explicitnou baseline binárkou zostavenou z `master-baseline`, `REQUIRE_CLEAN=0` a rovnakým časovým ovládaním pre oba engine. Expected pre merge: H1 ACCEPT. Inconclusive alebo H0 = REJECT a revert.

- [ ] **Step 5: Zapísať výsledok**

Do `TODO_OPEN.md` pridať Task 43 s W/D/L, Elo, LOS a verdiktom. Do `SESSION_LOG.md` pridať ďalšiu deltu s rozsahom zmeny, testami a rozhodnutím.

- [ ] **Step 6: Commit alebo úplný revert**

Iba pri ACCEPT:

```bash
git add src/search/40_negamax_a.asm docs/superpowers/plans/TODO_OPEN.md SESSION_LOG.md
git commit -m "search: extend reverse futility pruning in deep non-PV nodes"
```

Pri REJECT odstrániť kandidátsky worktree bez merge a v hlavnom strome zapísať len dokumentovaný výsledok.
