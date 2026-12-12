# K6: De-aliased kompaktná continuation history

Dátum: 2026-12-12
Stav: schválený návrh, čaká implementačný plán

## Kontext a cieľ

K1 history gravity skončil po 200 hrách so skóre 49,0 % (−6,9 ± 30,1 Elo) a je
zamietnutý. K2 4-way TT bucket skončil po 200 hrách so skóre 48,5 %
(−10,4 ± 34,5 Elo, LOS 27,6 %, LLR −0,375). K2 sa nepredlžuje: zmena nemá
nezávislú korekčnostnú hodnotu a bodový odhad je záporný. Oba kandidátske kódy
zostávajú zatiaľ len v pracovnom strome.

Ďalším kandidátom je odstránenie miešania signálov rôznych figúr v 1-ply
continuation history. Súčasná tabuľka `[prev_to][from][to]` nepozná typ a farbu
predchádzajúcej figúry. Figúry prichádzajúce na rovnaké `prev_to` tak zdieľajú
rovnakú časť tabuľky a môžu si rušiť ordering signály.

Cieľom je zlepšiť kvalitu move orderingu bez zmeny ostatných search heuristík.
Nejde o garantovaný Elo zisk; kandidát sa prijme len po úspešnej validácii.

## Rozsah

1. Bezpečne odstrániť K1 a K2 a zachovať overený delta 129 speed pack.
2. Samostatne uložiť bit-exakt overený delta 129 speed pack do Gitu.
3. Nahradiť indexáciu 1-ply continuation history kompaktnou tabuľkou
   `[prev_piece][prev_to][cur_to]`.
4. Nemeniť váhy continuation history, 2-ply continuation history ani iné search
   heuristiky.
5. Overiť korektnosť, výkon a silu izolovaným A/B testom.

NNUE zmeny, SPSA a ďalšie search parametre nie sú súčasťou tohto návrhu.

## Upratanie a baseline

Pracovný strom obsahuje okrem K1/K2 aj necommitnutý delta 129 speed pack v
`eval.asm`, `nnue.asm`, `tt.asm`, `legal.asm`, `30_quiescence.asm` a
`40_negamax_a.asm`. Preto sa `src/tt.asm` nesmie obnoviť priamo z HEAD; takýto
checkout by odstránil aj delta 129. Obnoví sa pred-K2 verzia zo zálohy
`/tmp/main_dirty_backup`. K1 sa odstráni chirurgicky z `00_header.asm` a zo
štyroch update miest v `41_negamax_b.asm`.

Po uprataní sa diff skontroluje voči očakávanému zoznamu delta 129 súborov.
Baseline binárka `/tmp/chess-base-nogravity` predstavuje HEAD + delta 129 +
TAPERW bez K1/K2. Vyžaduje sa `make test`, perft 5 a EM0 node parita na troch
FENoch proti tejto binárke. Až po úspešnej kontrole sa delta 129 commitne
samostatne a zostaví sa čistá baseline pre K6.

## Návrh continuation history

Nová tabuľka má dvanásť kódov figúr (šesť typov pre každú farbu), 64 hodnôt
`prev_to` a 64 hodnôt `cur_to`:

```text
cont_history[12][64][64] = 12 × 64 × 64 × 4 B = 192 KiB
```

Pôvodná tabuľka `[64][64][64]` zaberá 1 MiB. Nový index používa typ a farbu
figúry, ktorá vykonala predchádzajúci ťah, jej cieľové políčko a cieľové políčko
aktuálneho ťahu. Aktuálne `from` už pokrýva hlavná history tabuľka, preto sa v
kompaktnej variante neopakuje.

Lookup a update musia používať identickú funkciu/makro na výpočet indexu. Kód
figúry sa odvodí z jej bajtu na políčku `prev_to` po vykonaní predchádzajúceho
ťahu; farba je súčasťou kódu. Pri implementácii sa overí reprezentácia `prev_move` po
null-move a na root. Neplatný alebo chýbajúci predchádzajúci ťah sa nesmie
indexovať ako skutočná figúra; použije sa rovnaký guard vzor ako pri countermove.

Zmena sa obmedzí na 1-ply continuation history. Dvoj-ply história, hlavná
history, capture history, killery, countermove a všetky váhy zostávajú bez
zmien. Resetovanie tabuľky pri novej hre a správanie Lazy SMP sa zachová podľa
existujúcich konvencií enginu.

## Alternatívy

Plná tabuľka `[prev_piece][prev_to][from][to]` by zachovala viac kontextu, ale
mala by približne 12 MiB a horšiu cache lokalitu. Použitie pôvodnej tabuľky a
iba úprava váh by bolo jednoduchšie, ale nerieši zdieľanie záznamov rôznymi
figúrami. Kompaktný variant preto ponúka najlepší pomer nového signálu,
spotreby pamäte a rozsahu zmeny.

## Chybové stavy a obmedzenia

Pri neplatnom `prev_move` sa continuation bonus/update vynechá. Lookup a update
nesmú čítať mimo tabuľky alebo mimo `board[64]`. Ak kompaktná varianta zníži NPS
o viac než 3 % bez dostatočného poklesu počtu nodov, kandidát sa zastaví pred
SPRT. Žiadne zlyhanie validácie sa nebude maskovať súbežnou úpravou váh alebo
ďalšou heuristikou.

## Verifikácia a rozhodovací gate

Pred SPRT musia prejsť:

- `make && make test`;
- perft 4 = 197 281 a perft 5 = 4 865 609;
- `go depth 16` na piatich middlegame a piatich endgame FENoch bez pádu a s
  legálnym bestmove, vrátane pokrytia root a null-move ciest;
- `make strength-gate` s minimami z `tests/suites/strength_baseline.env`;
- `make bench-report RUNS=3` na voľnom stroji.

SPRT porovná čistý HEAD po uložení delta 129 s HEAD + iba K6. Nastavenie:
200 hier najprv, TC 10+0.1, concurrency 2, Hash 64, Threads 1, OwnBook false,
LumbrasGigaBase 0001-1899 sequential, 8 plies, seed 20260916 a SPRT
`elo0=0 elo1=8 alpha=0.05 beta=0.05`.

Po 200 hrách sa kandidát zamietne pri skóre pod 50,5 % alebo LOS pod 65 %.
Pozitívny a stále neistý výsledok 51,0–53,0 %, LOS 75–95 % a LLR > 0 možno
jedenkrát predĺžiť o 200 hier od opening 201. Merge vyžaduje prekročenie H1,
alebo po 400 hrách aspoň 53,0 %, LOS aspoň 95 % a žiadnu farbu pod 47 %.
Výsledok a prípadný reject sa zapíšu do session a validačnej dokumentácie.
