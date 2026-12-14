# Oprava self-blocking v eval_passed_scale

## Problém

`eval_passed_scale` počíta voľnosť cesty passera ako `blk = volné políčka / cena cesty`.
Vstupná maska `lo_rank_masks[rank] & file` zahŕňa aj políčko samotného pešiaka.
Preto je pešiak započítaný ako blokér vo svojej vlastnej ceste.

Pri čiernom pešiakovi e2 na FEN `Qn2nrk1/2q2pbp/p5p1/1p4P1/3P3P/P3P3/1P1NpK2/R1B4R b - - 0 18` je cesta e1+e2. Dnes `blk=2`, `r=96`, bonus 45 cp. Po vylúčení vlastného políčka je cesta len e1, `blk=4`, `r=128`, bonus 60 cp.

## Rozsah

- V `eval_passed_scale` odstrániť bit aktuálneho pešiaka z cesty pred počítaním obsadených políčok.
- Neprestavovať váhy, `PASSED_BASE`, `PASSED_STEP`, king distance ani ostatné eval termy.
- Nepoužívať túto zmenu ako dôkaz riešenia celej kompenzácie z G29.

## Overenie

- Najprv regresný test, ktorý ukáže starú hodnotu bonusu 45 a očakáva 60.
- Potom minimálna zmena v `eval_passed_scale` a GREEN test.
- `make test`, perft 4/5, G29 statický eval, nezávislý review a strength gate/SPRT podľa projektových pravidiel.
