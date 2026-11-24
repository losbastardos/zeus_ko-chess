# Task 43: Hlbší RFP v non-PV uzloch

## Cieľ

Preskúmať, či reverse futility pruning na depth 4–5 ušetrí neperspektívne podstromy bez straty sily. Existujúce správanie na depth 1–3 ostane bit-exakt nezmenené.

## Návrh

V `src/search/40_negamax_a.asm` sa existujúci RFP rozšíri o samostatnú vetvu pre depth 4–5. Vetva sa aktivuje iba vtedy, keď súčasne platia tieto podmienky:

- uzol nie je v šachu;
- ide o null-window uzol: `beta - alpha == 1`;
- TT neposkytlo ťah (`tt_move == 0`);
- beta nie je blízko mate skóre (`abs(beta) < MATE_SCORE - 60`);
- `static_eval - margin >= beta`.

Margin ostane `120 * depth`; pri improving sa zníži o 120 rovnako ako v existujúcom RFP. Vetva vráti `static_eval - margin`. Nezapisuje TT a nespúšťa ďalší rekurzívny search. Neplatí v singular sub-searche.

Implementácia použije existujúce lokály `[rbp-8]` (depth), `[rbp-16]` (alpha), `[rbp-24]` (beta), `[rbp-44]` (in_check), `[rbp-56]` (static eval), `[rbp-64]` (improving) a register `r14` (TT ťah). Nebudú sa meniť žiadne eval váhy ani ďalšie search heuristiky.

## Rozsah a stop pravidlá

- Jeden kandidát, jeden samostatný commit až po úspešnej validácii.
- Bez zásahu do root search, qsearch, movegen, make/unmake alebo TT formátu.
- Pri zlyhaní regresie, perft, strength gate alebo bez SPRT ACCEPT sa kandidát úplne revertne.
- Neopakujú sa zamietnuté varianty dynamického LMR, TT cutoffov ani singular extensions.

## Overenie

1. `make chess-static && make test`.
2. `printf "2\nperft 5\nquit\n" | ./chess-static` → `4865609`.
3. 40-FEN search smoke na detekciu padov a nelegálnych ťahov; depth-1 až 3 výsledky ostanú identické s baseline.
4. `make strength-gate`; známy Arasan baseline pod prahom sa zaznamená, ale nový výrazný prepad je stop.
5. Samostatný SPRT proti aktuálnemu `master-baseline` s baseline z aktuálneho masteru. Len H1 ACCEPT znamená merge.

Výsledok a prípadný revert sa zapíšu do `SESSION_LOG.md` a `docs/superpowers/plans/TODO_OPEN.md`.
