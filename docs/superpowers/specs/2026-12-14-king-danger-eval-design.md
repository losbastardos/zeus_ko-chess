# King-danger eval v1 — útočníci a konzervatívne safe checks

## Kontext a cieľ

G29 ukázala, že classic eval nedostatočne hodnotí útok na odkrytého kráľa.
Na FEN po `33...Nd6 34.Kxe2` je ZEUS static +278 pre bieleho, SF static −125 a
SF d18 −370. Materiál a SEE sú správne; existujúci tropizmus kontroluje len polohu
figúry v `bb_king_zone2`, nie jej skutočné útoky.

Cieľom je doplniť malý MG king-danger model založený na skutočných útokoch N/B/R/Q
a konzervatívnych nebránených šachoch. Ide o eval experiment, nie o sľub Elo zisku
alebo napravenie celej search/horizon slabiny.

## Rozsah

V rozsahu:

- attacker count a weight z existujúcich attack bitboardov,
- aktivácia pri aspoň dvoch útočníkoch vrátane dámy,
- gated safe-check prechod,
- MG-only capped danger pred taperingom,
- compile-time `ENABLE_KING_DANGER` a presný regresný oracle.

Mimo rozsahu:

- offside/trapped queen,
- pešiaci ako king-zone útočníci, discovered checks a plná pin/legality analýza,
- zmeny shield, open-file, tropizmu, mobility alebo iných eval váh,
- zmeny searchu, NNUE a ladene konštánt podľa jedného SF skóre.

## Výpočet

Pre každú stranu a N/B/R/Q figúru:

- `hits = attacks & ~own & bb_king_zone2[enemy_king]`.
- Ak `hits != 0`, figúra pripočíta 1 do `count` a svoju váhu do `weight`, vždy najviac raz.
- Queen flag sa nastaví, ak je útočníkom aspoň jedna dáma.

Konštanty v `src/eval_tune.inc`:

```text
king_attack_weights = 0, 0, 2, 2, 3, 5, 0   ; indexované typom figúry
KD_MIN_ATTACKERS = 2
KD_ATTACK_SCALE = 4
KD_SAFE_SCALE = 4
KD_CAP = 160
```

Ak `count < 2` alebo útočníci nemajú dámu, danger je 0. Inak:

```text
attack_units = weight * (count - 1)
safe_units = súčet váh útočníkov s aspoň jedným konzervatívnym safe checkom
danger = min(KD_CAP, KD_ATTACK_SCALE * attack_units + KD_SAFE_SCALE * safe_units)
```

Biely danger proti čiernemu kráľovi sa pripočíta k MG, čierny sa odpočíta.
EG príspevok je 0. G29 po `Kxe2` má čiernych útočníkov Nd6, Bg7 a Qc7,
teda `count=3`, `weight=9` a attack časť 72 MG pred safe checks; nekalibrujeme
ju na SF výsledok.

## Dátový tok v `src/eval.asm`

1. V `MOB_BLOCK` zachováme raw attack masku pre `defended_by[color]`; raw maska
   zahŕňa aj vlastné obsadené ciele, ktoré sú bránené.
2. Po odstránení vlastných cieľov použijeme `hits` na count/weight/queen flag.
3. Po mobility doplníme `defended_by` o útoky kráľa a oba smery pešiačich útokov.
4. Safe-check prechod spustíme len pri splnenom prahu count/queen. Pre cieľového
   kráľa vypočítame N/B/R/Q check-square masky z rovnakých `bb_attacks_*` API.
5. Pre každého útočného kandidáta:
   `candidates = attacks & ~own & check[piece_type]`,
   `safe = candidates & ~defended_by[defender]`.
   Nenulové `safe` pripočíta váhu figúry najviac raz.
6. Danger aplikujeme po tropizme a pred EVAL_DEBUG_DUMP/tapering.

Nové dlhodobé hodnoty patria do lokálneho rámca, nie do caller-saved registrov cez
attack cally. Rámec rozšírime z 128 na 192 bajtov bez zmeny existujúcich offsetov.
`[rbp-96]` a `[rbp-104]` patria neskoršej pawn-hash logike. `rbx` je iteračná maska
mobility a nesmie sa zničiť. Stack pred call musí ostať 16B-aligned.

Danger nepatrí do pawn hash. `src/position.asm` ani generované bitboard tabuľky
sa nemenia.

## Význam safe checku

Safe check je aproximácia nebráneného šachu na aktuálnej occupancy:

- cieľ šachu nie je napadnutý obrancom,
- zahŕňa brania na cieľovom políčku,
- neodoberá útočníka z pôvodného poľa a nekontroluje jeho vlastnú odviazanosť,
- nezahŕňa discovered checks ani pešiacké šachy,
- obranu pinnutou figúrou môže započítať nesprávne, čím je model konzervatívny.

Dokumentácia ani testy ho nesmú označovať za plnú SF safe-check sémantiku.

## Regresné testy

Nový test zostaví `ENABLE_KING_DANGER=0/1` s `EVAL_DEBUG_DUMP=1` a cez UCI `evaldiff`
porovná MG. Python-chess oracle použije rovnakú definíciu a overí:

```text
mg_candidate - mg_disabled == signed_white_danger
```

Pokrytie:

- jeden útočník a dvaja bez dámy → 0,
- dáma + ďalší skutočný útočník → nenulové,
- figúra len v zone2 bez útoku → žiadny attacker,
- blokovaný slider → žiadny attack/check,
- nebránený šach vs. políčko bránené kráľom alebo pešiakom,
- vlastná figúra na check square vylúčená,
- farebne/rankovo zrkadlené FENy → opačné MG znamienko,
- G29 po `Kxe2` `count=3`, `weight=9`, attack časť 72 MG,
- pri oracle danger 0 je celý static eval bit-exakt zhodný s disabled buildom.

Test má zlyhať pred implementáciou a prejsť po nej. SF trend je len sekundárna
diagnostika, nie unit oracle ani dôkaz sily.

## Verifikácia

1. Cielené oracle/regresné testy a nulový-delta bit-exakt test.
2. `make test`, perft 4 = 197 281 a perft 5 = 4 865 609.
3. Nezávislý adversariálny review diffu a oracle testov.
4. `make bench-report RUNS=3` na voľnom stroji; sledovať cenu druhého prechodu.
5. `make strength-gate` a následne SPRT podľa projektového pravidla pre eval zmeny.
6. Merge až po korektnosti a predpísaných gate; žiadny záver o Elo len z G29.

## Limity a predpoklady

- `bb_king_zone2` je Chebyshevova vzdialenosť najviac 2 vrátane políčka kráľa.
- Model je zámerne malý, MG-only a capped. Nezahŕňa všetky king-danger mechanizmy.
- Search/horizon slabina z G29 ostáva mimo tejto zmeny.
- Offside queen sa bude riešiť osobitne až po vyhodnotení tejto zmeny.
