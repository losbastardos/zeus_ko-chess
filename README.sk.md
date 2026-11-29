# Zeus — šachový engine v čistom x86-64 assembly (NASM, Linux)

[🇬🇧 English version](README.md)

Šachový engine napísaný kompletne v **x86-64 NASM assembly** pre Linux — bez
libc, priame syscally. UCI kompatibilný (CoreChess, cutechess-cli, Arena),
s textovým rozhraním (ASCII šachovnica + bočný panel) aj grafickým módom
(framebuffer `/dev/fb0` alebo SDL2).

## Čo vie

- **Search:** negamax + PVS, iteratívne prehlbovanie, aspiration okná,
  transposition table, null-move (zugzwang guard), LMR, ProbCut, singular
  extension, razoring, futility/RFP/LMP, SEE pruning, killer/countermove/
  capture/continuation history, check extension, Lazy SMP (Threads 1-8).
- **Eval:** klasický tapered MG/EG (materiál, PST, pešiaková štruktúra,
  mobilita, king safety, outposty, tropizmus, tempo) — aktuálne default.
  Experimentálne **NNUE** (HalfKP, inkrementálny lazy per-ply akumulátor,
  UCI options `EvalMode 0/1/2` + `NnueFile`) — ešte v tréningu, zatiaľ
  nesilnejšie než klasický eval.
- **Syzygy tablebases:** vlastný mmap loader + WDL/DTZ probe (3/4-piece
  decode, oracle-validované).
- **Opening book** (vlastný kompaktný formát) + zobrazenie **ECO** názvov
  otvorení.
- **PGN export**, perft, vstavaná test suita, benchmark.
- **Grafika:** textová šachovnica s panelom (história, zajaté figúrky,
  knižné ťahy), SDL2 grafika s myšou a klávesnicovým kurzorom.

## Kompilácia

```bash
./build.sh     # wrapper (NixOS: nasm, SDL2, gcc cez nix-shell)
# alebo
make           # ./chess (text+gfx, dynamické SDL2) a ./chess-static
```

`./chess-static` je plne statický text-only build — odporúčaný na benchmarky
a engine-vs-engine testy.

## Spustenie

```bash
./chess            # interaktívne menu (1 hráč / 2 hráči / puzzle / UCI ...)
./chess --uci      # rovno UCI režim
```

Ťahy v algebraickej notácii (`e2e4`, `g1f3`). Užitočné príkazy: `new`, `go`,
`flip`, `list`, `perft N`, `bench`, `suite <súbor>`, `analyze <FEN|bm>`,
`gfx` / `text`, `exit`.

Konfigurácia cez `chess.ini` (jazyk, hĺbka, kniha, eval mód, NNUE súbor,
Syzygy cesta, grafika).

## UCI options

`Hash`, `Threads` (Lazy SMP 1-8), `OwnBook`, `Ponder`, `MoveOverhead`,
`EvalMode` (0=classic, 1=lineárne NNUE, 2=HalfKP NNUE), `NnueFile` (cesta
k NNUE sieti), `SyzygyPath`, `SyzygyProbeDepth`.

Príklad zápasu cez cutechess-cli:

```bash
cutechess-cli \
  -engine name=zeus cmd=./chess-static \
  -engine name=súper cmd=./other-engine \
  -each proto=uci tc=10+0.1 \
  -openings file=openings.pgn format=pgn order=random plies=8 \
  -rounds 100 -games 2 -sprt elo0=0 elo1=8 alpha=0.05 beta=0.05
```

## Sila a rýchlosť

Merané na statickom builde `v0.1.0`, 1 vlákno, TC 10+0.1:

- **Rýchlosť:** ~720k NPS klasický eval (bench depth 13, Intel i5-3450);
  ~87k NPS s experimentálnym H512 NNUE (lazy inkrementálny akumulátor).
- **Sila:** ~2600-2700 Elo na škále Stockfish `UCI_Elo` (po 100 hrách:
  +308 vs SF-2200 [84-13-3], +100 ± 72 vs SF-2600 [64-36], LOS 99.7 %).
  Výrazne pod Arasanom 26 (~3350+): 0-3.5 % v gauntletoch.

Každá zmena ovplyvňujúca silu sa validuje cez **SPRT** (sequential probability
ratio test, Fishtest štýl) a fixnú strength gate — žiadny merge bez verdiktu.
Najsilnejšia konfigurácia je klasický eval; NNUE siete sa trénujú z výsledkov
majstrovských partí (LumbrasGigaBase) a self-play dát, prvé výsledky sú blízko
parity.

## Screenshoty

Textový mód s bočným panelom:

![Textový mód](screenshots/text_mode.png)

Grafický SDL mód:

![SDL mód](screenshots/sdl_mode.png)

## Zdroje a odkazy

- Search heuristiky: [Chess Programming Wiki](https://www.chessprogramming.org/Main_Page),
  referenčná implementácia [Stockfish](https://github.com/official-stockfish/Stockfish).
- NNUE formát/tréning: [nodchip NNUE branch](https://github.com/nodchip/Stockfish),
  HalfKP feature set.
- Tuning váh: [Texelova metóda](https://www.chessprogramming.org/Texel%27s_Tuning_Method).
- Tablebases: Syzygy formát (Ronald de Man, Fathom `probe.c`), validácia cez
  [python-chess](https://python-chess.readthedocs.io/).
- Testovanie: [cutechess-cli](https://github.com/cutechess/cutechess),
  [Fishtest](https://github.com/glinscott/fishtest) SPRT konvencie,
  LumbrasGigaBase opening databáza.
