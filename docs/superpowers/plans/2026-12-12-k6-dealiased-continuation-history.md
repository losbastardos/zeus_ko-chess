# K6 De-aliased Continuation History Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Odstrániť zamietnuté K1/K2 bez straty delta 129, uložiť overený speed pack a izolovane otestovať kompaktnú continuation history `[prev_piece][prev_to][cur_type][cur_to]`.

**Architecture:** Najprv sa vytvorí čistá, bit-exakt overená baseline HEAD + delta 129 + TAPERW. K6 potom zmení iba veľkosť, reset, lookup a cutoff update 1-ply continuation history; spoločné NASM makro zaručí rovnaký index pre lookup aj update. Dvoj-ply continuation history a všetky váhy zostanú nezmenené.

**Tech Stack:** x86-64 NASM, GNU Make, raw Linux syscall engine, cutechess-cli, Python SPRT wrapper.

## Global Constraints

- Komentáre a dokumentácia po slovensky, commit messages po anglicky.
- Žiadne nové knižnice ani libc volania.
- K1 a K2 sa necommitujú; K2 sa po 200 hrách nepredlžuje.
- `src/tt.asm` sa neobnovuje z HEAD, ale z `/tmp/main_dirty_backup/src_tt.asm`.
- K6 mení iba 1-ply continuation history; váha `sar 2` a 2-ply história zostávajú bez zmien.
- Revidovaná tabuľka má `12*64*6*64` dwordov = 1152 KiB (1,125 MiB). Pôvodná 192 KiB varianta bez `cur_type` zlyhala Arasan gate 13/200 a je nahradená touto revíziou.
- Neplatný `prev_move == 0` continuation lookup/update preskočí.
- Pred každým commitom skontrolovať `git diff --cached --stat` a staged diff.
- Silové zmeny sa prijímajú len podľa schváleného SPRT gate v špecifikácii.

---

### Task 1: Oddelenie K1/K2 od delta 129

**Files:**
- Modify: `src/search/00_header.asm`
- Modify: `src/search/41_negamax_b.asm`
- Modify: `src/tt.asm`
- Reference: `docs/superpowers/specs/2026-12-12-k6-dealiased-continuation-history-design.md`

**Interfaces:**
- Consumes: `/tmp/main_dirty_backup/src_tt.asm`, `/tmp/chess-base-nogravity`.
- Produces: pracovný strom HEAD + delta 129 + TAPERW bez K1/K2.

- [ ] **Step 1: Zachrániť presný predčistovací stav**

```bash
mkdir -p /tmp/k6-precleanup
cp src/search/00_header.asm /tmp/k6-precleanup/00_header.asm
cp src/search/41_negamax_b.asm /tmp/k6-precleanup/41_negamax_b.asm
cp src/tt.asm /tmp/k6-precleanup/tt.asm
sha256sum ./chess-static /tmp/chess-base-nogravity /tmp/chess-base-nottk2
```

Expected: zálohy existujú; `/tmp/chess-base-nottk2` má hash `e8ade0116e7de1e6bbce49db68c53e1885fa30b6ae1714ebff18d779c6425253`.

- [ ] **Step 2: Obnoviť K1-only súbory z HEAD a pred-K2 TT zo zálohy**

```bash
git checkout HEAD -- src/search/00_header.asm src/search/41_negamax_b.asm
cp /tmp/main_dirty_backup/src_tt.asm src/tt.asm
```

Tým sa obnoví pôvodné `add` + clamp 40000 v štyroch update miestach, odstráni sa `HISTORY_GRAVITY` a TT sa vráti na delta 129 verziu bez K2.

- [ ] **Step 3: Overiť rozsah diffu pred buildom**

```bash
git diff --stat
git diff -- src/search/00_header.asm src/search/41_negamax_b.asm
git diff -- src/tt.asm > /tmp/k6-tt-delta129.diff
```

Expected: prvé dva súbory nemajú diff voči HEAD. Diff obsahuje delta 129 iba v `README.md`, `src/eval.asm`, `src/legal.asm`, `src/nnue.asm`, `src/search/30_quiescence.asm`, `src/search/40_negamax_a.asm`, `src/tt.asm` a oddelene v existujúcom tuning/SPRT tooling-u. `00_header.asm` a `41_negamax_b.asm` v ňom nie sú.

- [ ] **Step 4: Spustiť základnú regresiu a perft**

```bash
make -j4 && make test
printf '2\nperft 4\nperft 5\nquit\n' | ./chess-static
```

Expected: `make test` PASS; perft 4 = 197 281; perft 5 = 4 865 609.

- [ ] **Step 5: Overiť EM0 node paritu voči známej baseline**

Pre každý z troch FENov spustiť oba binárky s rovnakým vstupom a porovnať posledný `info depth 12` riadok vrátane `nodes`, `score` a `pv`:

```bash
FEN='r1bqkb1r/pppp1ppp/2n2n2/4p3/2B1P3/5N2/PPPP1PPP/RNBQK2R w KQkq - 4 4'
printf 'uci\nsetoption name EvalMode value 0\nposition fen %s\ngo depth 12\nquit\n' "$FEN" | ./chess-static --uci > /tmp/k6-clean-new.txt
printf 'uci\nsetoption name EvalMode value 0\nposition fen %s\ngo depth 12\nquit\n' "$FEN" | /tmp/chess-base-nogravity --uci > /tmp/k6-clean-base.txt
diff -u /tmp/k6-clean-base.txt /tmp/k6-clean-new.txt
```

Ďalšie dva FENy:

```text
r3k2r/ppp2ppp/2n1bn2/3qp3/3P4/2N1PN2/PPQ2PPP/R3K2R w KQkq - 2 10
8/2p5/3p4/1P5r/1K5k/8/4P3/8 w - - 0 1
```

Expected: `diff` bez rozdielov pre všetky tri pozície. Pri rozdiele STOP; necommitovať.

### Task 2: Commit delta 129 speed packu

**Files:**
- Modify: `src/eval.asm`
- Modify: `src/legal.asm`
- Modify: `src/nnue.asm`
- Modify: `src/search/30_quiescence.asm`
- Modify: `src/search/40_negamax_a.asm`
- Modify: `src/tt.asm`

**Interfaces:**
- Consumes: overený strom z Task 1.
- Produces: samostatný speed-pack commit a čistý engine baseline pre K6.

- [ ] **Step 1: Zaznamenať baseline hash a benchmark**

```bash
sha256sum ./chess-static > /tmp/k6-delta129-binary.sha256
make bench-report RUNS=3
```

Expected: benchmark dokončí tri runy; report `tests/reports/bench_latest.txt` neobsahuje chybu ani pád. Výsledok zostane ako referencia pre K6.

- [ ] **Step 2: Stage iba šesť engine súborov**

```bash
git add src/eval.asm src/legal.asm src/nnue.asm \
  src/search/30_quiescence.asm src/search/40_negamax_a.asm src/tt.asm
git diff --cached --stat
git diff --cached --check
```

Expected: staged je presne šesť uvedených súborov; žiadny README, tuning, K1 ani K2 súbor navyše.

- [ ] **Step 3: Commit speed packu**

```bash
git commit -m "perf: apply verified search and NNUE speed pack"
```

Expected: jeden commit so šiestimi súbormi. `git status --short` nesmie ukázať žiadny zo šiestich commitnutých súborov.

### Task 3: K6 indexácia a tabuľka

**Files:**
- Modify: `src/search/00_header.asm`
- Modify: `src/search/40_negamax_a.asm`
- Modify: `src/search/41_negamax_b.asm`
- Modify: `src/search/50_root_search.asm`

**Interfaces:**
- Consumes: aktuálny ťah v `eax`, `prev_move` ako 16-bit move a `board` po predchádzajúcom ťahu.
- Produces: makro `CONT1_HISTORY_INDEX prev_move, out, tmp1, tmp2, base`, kde `out` je dword index do `cont_history`; prvé štyri parametre sú 32-bit registry, `base` je deštruktívny 64-bit register pre adresu `board`.

- [ ] **Step 1: Vytvoriť pred-zmenový search smoke záznam**

```bash
printf 'uci\nposition startpos moves e2e4 e7e5 g1f3 b8c6\ngo depth 16\nquit\n' | ./chess-static --uci > /tmp/k6-before-search.txt
```

Expected: jeden legálny `bestmove`, žiadny segfault/hang. Tento záznam slúži ako kontrola, že baseline pokrýva continuation lookup aj update pred K6; nevyžaduje sa node parita po zmene heuristiky.

- [ ] **Step 2: Pridať spoločné indexové makro a zmeniť tabuľku**

Do `src/search/00_header.asm` pred `UNDO_ENTRY_SIZE` pridať:

```nasm
; Index [prev_piece][prev_to][cur_type][cur_to] (revizia po K6 gate FAIL).
; Vstup: eax = aktualny tah, %1 = prev_move, %2 = edi/edx index,
; %3 = r9d, %4 = docasny 32-bit register, %5 = 64-bit board base.
%macro CONT1_HISTORY_INDEX 5
    mov %2, %1
    shr %2, 6
    and %2, 0x3F                ; prev_to
    lea %5, [board]
%ifidn %2, edi
    movzx %4, byte [%5 + rdi]
%elifidn %2, edx
    movzx %4, byte [%5 + rdx]
%else
    %error "CONT1_HISTORY_INDEX out must be edi or edx"
%endif
    mov %3, %4
    dec %3
    and %3, 7
    and %4, 8
    imul %4, 3
    shr %4, 2
    add %3, %4                  ; prev_piece: biela 0..5, cierna 6..11
    shl %3, 6                   ; prev_piece * 64
    add %2, %3                  ; + prev_to
    imul %2, %2, 384            ; * cur_type(6) * cur_to(64)
    mov %3, eax
    and %3, 0x3F                ; cur_from
%ifidn %3, r9d
    movzx %4, byte [%5 + r9]
%else
    %error "CONT1_HISTORY_INDEX tmp1 must be r9d"
%endif
    and %4, 7
    dec %4                      ; cur_type 0..5, farba je v prev_piece
    shl %4, 6
    add %2, %4
    mov %3, eax
    shr %3, 6
    and %3, 0x3F
    add %2, %3                  ; + cur_to
%endmacro
```

V `.bss` nahradiť riadok `cont_history`:

```nasm
cont_history:   resd 12*64*6*64 ; [prev_piece][prev_to][cur_type][cur_to]
```

`cont_history2` ponechať `resd 64*64*64`.

- [ ] **Step 3: Nahradiť lookup index v `40_negamax_a.asm`**

Blok `.key_cont_history` až po načítanie hodnoty nahradiť:

```nasm
.key_cont_history:
    ; 1-ply continuation history bonus: [prev_piece][prev_to][cur_type][cur_to]
    movzx edi, word [rbp - 60]
    CONT1_HISTORY_INDEX edi, edi, r9d, r10d, r11
    lea r9, [cont_history]
    mov esi, dword [r9 + rdi*4]
    sar esi, 2                   ; 1/4 vahy, nech neprebije history/killer/CM
    add edx, esi
```

Existujúci `prev_move == 0` guard v `.key_countermove` zostáva pred touto cestou. Kód `.key_cont_history2` od komentára `2-ply continuation history bonus` sa nemení.

- [ ] **Step 4: Nahradiť cutoff update index v `41_negamax_b.asm`**

1-ply blok od `shr edx, 6` po `add edx, edi` nahradiť tak, aby celý blok bol:

```nasm
    ; continuation history [prev_piece][prev_to][cur_type][cur_to] += depth^2
    mov r9, [search_ply]
    test r9, r9
    jz .cutoff_cont_done
    lea rdx, [move_stack]
    movzx edx, word [rdx + r9*2 - 2]
    test edx, edx
    jz .cutoff_cont_done
    CONT1_HISTORY_INDEX edx, edx, r9d, r10d, r11
    lea r9, [cont_history]
    mov esi, dword [r9 + rdx*4]
    mov edi, dword [rbp - 8]
    imul edi, edi
    add esi, edi
    cmp esi, 40000
    jle .cutoff_cont_store
    mov esi, 40000
.cutoff_cont_store:
    mov dword [r9 + rdx*4], esi
.cutoff_cont_done:
```

Dvoj-ply blok vrátane `.cutoff_cont2_store` ponechať identický s baseline.

- [ ] **Step 5: Upraviť reset v `50_root_search.asm`**

```nasm
    lea rdi, [cont_history]
    mov rcx, 12*64*6*64
    rep stosd
```

Reset `cont_history2` ponechať `64*64*64`.

- [ ] **Step 6: Skontrolovať, že K6 nemení nič navyše**

```bash
git diff --check
git diff --stat
git diff -- src/search/00_header.asm src/search/40_negamax_a.asm \
  src/search/41_negamax_b.asm src/search/50_root_search.asm
```

Expected: K6 diff obsahuje iba tieto štyri súbory; v `41_negamax_b.asm` sa nemení 2-ply update a v `40_negamax_a.asm` zostáva `sar esi, 2`.

### Task 4: Fail-fast validácia K6

**Files:**
- Test: `tests/regression.sh`
- Test: `tests/suites/strength_baseline.env`
- Output: `tests/reports/bench_latest.txt`

**Interfaces:**
- Consumes: K6 z Task 3.
- Produces: binárka `./chess-static`, ktorej hash sa použije pre SPRT, alebo STOP bez matchu.

- [ ] **Step 1: Build, regression a perft**

```bash
make -j4 && make test
printf '2\nperft 4\nperft 5\nquit\n' | ./chess-static
```

Expected: build bez NASM chyby, regression PASS, perft 4 = 197 281, perft 5 = 4 865 609.

- [ ] **Step 2: Depth-16 search na desiatich pozíciách**

Pre každý FEN spustiť:

```bash
printf 'uci\nposition fen %s\ngo depth 16\nquit\n' "$FEN" | ./chess-static --uci
```

Middlegame FENy:

```text
r1bqkb1r/pppp1ppp/2n2n2/4p3/2B1P3/5N2/PPPP1PPP/RNBQK2R w KQkq - 4 4
r3k2r/ppp2ppp/2n1bn2/3qp3/3P4/2N1PN2/PPQ2PPP/R3K2R w KQkq - 2 10
r1bq1rk1/ppp2ppp/2np1n2/2b1p3/2B1P3/2NP1N2/PPP2PPP/R1BQ1RK1 w - - 0 8
r2q1rk1/pp1bbppp/2n1pn2/2pp4/3P4/2PBPN2/PP1N1PPP/R2Q1RK1 w - - 0 10
r1bqk2r/pppp1ppp/2n2n2/2b1p3/2B1P3/2N2N2/PPPP1PPP/R1BQK2R w KQkq - 4 5
```

Endgame FENy:

```text
8/2p5/3p4/1P5r/1K5k/8/4P3/8 w - - 0 1
8/8/2k5/3p4/3P4/2K5/8/8 w - - 0 1
6k1/5ppp/8/8/8/8/5PPP/3R2K1 w - - 0 1
4k3/8/8/8/8/8/4P3/4K3 w - - 0 1
8/8/1k6/8/8/2K5/1R6/8 w - - 0 1
```

Expected: každý run vráti práve jeden legálny `bestmove`, bez segfaultu, hangnutia alebo `info string warning` o sanitizácii. Kvôli time/input pollingu použiť existujúci UCI runner, ak pipe nepočká na bestmove; neobchádzať zlyhanie zmenou engine kódu.

- [ ] **Step 3: Strength gate a benchmark**

```bash
make strength-gate
make bench-report RUNS=3
sha256sum ./chess-static | tee /tmp/k6-candidate.sha256
```

Expected: BF depth 14 aspoň 1 hit a Arasan depth 6 aspoň 14/200 podľa `tests/suites/strength_baseline.env`. NPS pokles nad 3 % bez primeraného poklesu nodov znamená STOP. Pri zlyhaní gate sa K6 necommituje a SPRT sa nespúšťa.

- [ ] **Step 4: Commit funkčného kandidáta pred SPRT**

```bash
git add src/search/00_header.asm src/search/40_negamax_a.asm \
  src/search/41_negamax_b.asm src/search/50_root_search.asm
git diff --cached --stat
git diff --cached --check
git commit -m "search: de-alias 1-ply continuation history by piece"
```

Expected: staged/commitnuté sú presne štyri K6 súbory. Toto je kandidátsky commit, nie rozhodnutie o silovom merge do upstreamu.

### Task 5: SPRT a rozhodnutie

**Files:**
- Output: `scratch/sprt_k6_cont_history.log`
- Output: `tests/reports/sprt_k6_cont_history.pgn`
- Modify po výsledku: `SESSION_LOG.md`
- Modify po výsledku: `docs/superpowers/ENGINE_VALIDATION.md`
- Modify po výsledku: `docs/superpowers/ENGINE_STATE.md`

**Interfaces:**
- Consumes: K6 commit z Task 4 a jeho rodič ako baseline.
- Produces: ACCEPT/REJECT rozhodnutie a reprodukovateľné artefakty.

- [ ] **Step 1: Vytvoriť baseline binárku z rodiča K6 commitu**

Použiť izolovaný worktree cez `superpowers:using-git-worktrees`, checkout rodiča K6 a build `chess-static`. Binárku uložiť ako `/tmp/chess-base-k6` a overiť, že jej hash je iný než `/tmp/k6-candidate.sha256`. Nebuildovať baseline v dirty hlavnom strome.

- [ ] **Step 2: Spustiť 200-hier SPRT na pozadí**

```bash
setsid nohup env EXECUTE=1 REQUIRE_CLEAN=0 BASELINE_FROM_TAG=0 \
  RUN_TAG=k6_cont_history GAMES=200 CONCURRENCY=2 TC=10+0.1 \
  HASH_MB=64 SRAND=20260916 OPENINGS_ORDER=sequential OPENINGS_START=1 \
  PGNOUT=tests/reports/sprt_k6_cont_history.pgn \
  bash utils/sprt_ab_run.sh ./chess-static /tmp/chess-base-k6 \
  > scratch/sprt_k6_cont_history.log 2>&1 < /dev/null &
```

Expected: log obsahuje oba SHA-256 hashe, začína game 1 a PGN je nový súbor. Kontrola najprv približne po 10 minútach, potom podľa tempa; nie dvakrát denne pre ~30-minútový match.

- [ ] **Step 3: Vyhodnotiť presne podľa schváleného gate**

Po 200 hrách použiť W-D-L, skóre, Elo, LOS a LLR z logu. Skóre pod 50,5 % alebo LOS pod 65 % = REJECT bez predĺženia. Rozsah 51,0–53,0 %, LOS 75–95 % a LLR > 0 = jediné povolené predĺženie o 200 hier s `OPENINGS_START=201`. H1 (`LLR >= 2.944`) = ACCEPT. Po 400 hrách ACCEPT len pri skóre aspoň 53,0 %, LOS aspoň 95 % a oboch farbách aspoň 47 %. Iný výsledok = REJECT/necommitovať do silovej línie, nie ďalšie predlžovanie.

- [ ] **Step 4: Zapísať výsledok a uzavrieť stav**

Do `SESSION_LOG.md` pridať novú deltu s hashmi, W-D-L, Elo, LOS, LLR a rozhodnutím. Do `ENGINE_VALIDATION.md` doplniť K1/K2/K6 výsledky a do `ENGINE_STATE.md` odstrániť zastaraný otvorený TAPERW stav a uviesť aktuálny HEAD. Pri REJECT vrátiť štyri K6 súbory na rodiča kandidátskeho commitu a znovu spustiť `make test`; pri ACCEPT ponechať K6 a spustiť finálny regression. Dokumentáciu commitnúť oddelene:

```bash
git add SESSION_LOG.md docs/superpowers/ENGINE_VALIDATION.md docs/superpowers/ENGINE_STATE.md
git diff --cached --stat
git commit -m "docs: record K6 continuation history validation"
```
