# T2: Guarded outcome fine-tune z distill H512

Dátum: 2026-12-13
Stav: schválený rozsah, čaká implementačný plán

## Cieľ

Overiť jediný povolený NNUE outcome pokus: warm-start z existujúcej distill H512
siete a jemné doučenie na kombinácii static eval učiteľa a výsledkov partií.
Cieľom je pridať obsahový signál nad rámec classic evalu, nie ďalšia čistá
distillácia. Výsledkom je jeden kandidát, ktorý prejde fail-fast sondami a až
potom izolovaným SPRT. Pri zlyhaní sa NNUE línia uzavrie bez nových reštartov.

## Východiská

- `scratch/distill_h512_ep2_cp.nnue` je v cp škále a dosiahol paritu s classic.
- `scratch/distill_merged.labeled.csv` obsahuje FEN, výsledok a eval label pre
  približne 69,26M pozícií. Jeho eval labely sú historicky v cp/10; pri príprave
  nového subsetu sa preto musia explicitne prenásobiť 10.
- Staré `distill_shard*.npz` a valid NPZ s cp/10 labelmi sa nepoužijú.
- Engine ASM zostáva nezmenený. Kandidát sa testuje s `NnueFile` pred `EvalMode`.

## Príprava datasetu

Rozšíriť `tests/tuning/halfkp_prepare_cp.py` tak, aby nový outcome subset ukladal
oddelene `y_cp` v skutočných centipawnoch (clip do ±1500) a `y_res` v perspektíve
strany na ťahu. Pre čierneho na ťahu je výsledok `1 - rv`. Subset má približne
4–8M pozícií a vyvážené farby na ťahu aj výsledky. Validácia sa oddelí od
tréningu deterministicky a bez prekryvu FENov.

Nové artefakty majú jednoznačný názov s `outcome` a metadata o zdrojovom CSV,
scale x10, clip, počte pozícií a split-e. Diskové miesto sa overí pred prípravou;
pri nedostatku sa netrhajú staré dáta bez schválenia.

## Warm-start a tréning

Rozšíriť `tests/tuning/nnue_train3_halfkp.py` o `--init-nnue`. Loader dequantizuje
existujúci v3 formát podľa `export_v3` a oracle: W1 a b1 používajú shift_acc,
W2 a b2 shift_out. Oba shifty zostanú fixné na hodnotách zdrojovej siete
(očakávané 5/5, overiť zo súboru); nepoužije sa nový automatický výber shiftu.

Cieľ v cp priestore:

```text
y = 0.75 * y_cp + 0.25 * ((y_res - 0.5) * 600)
```

Tréning: learning rate 1e-3, L2 = 0 (prípadne najviac 1e-6 pri zdokumentovanom
dôvode), batch 4096, jedna až dve epochy a checkpoint po každej epoche. Export
zachová v3 formát, H=512 a cp škálu. Checkpoint sa vyberie podľa validačnej
kombinovanej loss a následných sond, nie len podľa najnižšej loss.

## Zistenia z prieskumu infraštruktúry

- Zdrojová sieť má H=512, shift_acc=5, shift_out=5 a platnú v3 veľkosť.
- Výsledok v CSV je reťazec `1-0`, `0-1` alebo `1/2-1/2`; príprava ho musí
  explicitne mapovať, nie cez `float()`.
- Nový subset bude mať 6M tréningových pozícií v shardoch najviac 2M a novú
  validáciu približne 150k. Split použije hash pozície bez halfmove/fullmove
  counterov. Odhad nového miesta je približne 0,45 GB; pri 4,2 GB voľných sa
  žiadne existujúce dáta nemažú.
- Tréning použije `--scale 1.0`; shifty pri warm-starte a každom exporte zostanú
  fixné 5/5.
- UCI `eval` má opening classic fallback a ďalšie eval obaly. RMSE a surový
  startpos sa merajú cez `nnue3_oracle.py`, nie cez obalený UCI eval. Zdrojový
  raw startpos je 59 cp.
- Cutechess text→UCI režim neposkytuje `NnueFile`; starý distill match obsahoval
  warning a preto nepotvrdzuje identitu distill siete. T2 SPRT sa spustí z
  dočasného CWD s vlastným `chess.ini`, kde `nnue_file` ukazuje na kandidáta.
  Identita sa overí PGN eval signatúrou a logom bez option warningu.

## Fail-fast validácia

Pred SPRT musí vybraný checkpoint prejsť všetkým:

1. Materiálová sonda: KQvK aspoň 400 cp, KRvK aspoň 200 cp, mate1 aspoň 300 cp.
2. Surový oracle startpos eval v intervale +59 ± 30 cp; UCI fallback 22 cp sa
   nepoužije ako dôkaz NNUE hodnoty.
3. RMSE voči classic static eval na 100k tichých validačných pozíciách najviac
   46 cp (1,5-násobok základných 30,6 cp).
4. `w1_nonzero` aspoň 50 %, žiadne významné saturačné zlyhanie a platný v3 export.
5. Zhoda engine evalu s `nnue3_oracle.py`, `tests/nnue_acc_fuzz.sh` PASS a
   nedotknutý EM0 engine s node paritou voči baseline.
6. Základný UCI smoke a hĺbková kontrola s explicitným NnueFile pred EvalMode.

Zlyhanie ktorejkoľvek sondy znamená STOP bez SPRT. Ak prvý checkpoint zlyhá,
druhý checkpoint z tej istej tréningovej série sa môže otestovať; nevzniká nová
séria ani nový tréningový recept.

## SPRT a rozhodnutie

Baseline je čistý EM0 build zo stromu `1713cd1` (binárna identita overená hashom).
Kandidát je EM2 s explicitným outcome súborom. Nastavenie: 200 hier, TC 10+0.1,
concurrency 2, Hash 64, Threads 1, OwnBook false, LumbrasGigaBase 0001-1899
sequential 8 plies, seed 20260916 a SPRT `elo0=0 elo1=8 alpha=0.05 beta=0.05`.

Predĺženie o 200 hier je povolené jedinýkrát len pri skóre 51,0–53,0 %, LOS
75–95 % a LLR > 0, s openings start 201. ACCEPT vyžaduje prekročenie H1, alebo po
400 hrách aspoň 53,0 %, LOS aspoň 95 % a obe farby aspoň 47 %. Inak REJECT a
definitívne uzavretie NNUE línie.

Výsledok, hash siete, tréningové parametre, sondy a match sa zapíšu do
`SESSION_LOG.md`, `ENGINE_VALIDATION.md` a `ENGINE_STATE.md`.
