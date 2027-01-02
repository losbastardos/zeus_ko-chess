# Zeus — Chess Engine in Pure x86-64 Assembly (NASM, Linux)

[🇸🇰 Slovenská verzia](README.sk.md)

A chess engine written entirely in **x86-64 NASM assembly** for Linux — no libc,
direct syscalls. UCI-compatible (CoreChess, cutechess-cli, Arena), with both a
terminal interface (ASCII board + side panel) and a graphical mode
(framebuffer `/dev/fb0` or SDL2).

## Features

- **Search:** negamax + PVS, iterative deepening, aspiration windows,
  transposition table, null-move (zugzwang guard), LMR, ProbCut, singular
  extensions, razoring, futility/RFP/LMP, SEE pruning, killer/countermove/
  capture/continuation history, check extensions, Lazy SMP (Threads 1-8).
- **Evaluation:** tapered MG/EG classical eval (material, PST, pawn structure,
  mobility, king safety, outposts, tropism, tempo) — currently the default.
  Experimental **NNUE** (HalfKP, incremental lazy per-ply accumulator,
  `EvalMode 0/1/2` + `NnueFile` UCI options) — still in training, not yet
  stronger than the classical eval.
- **Syzygy tablebases:** own mmap loader + WDL/DTZ probe (3/4-piece decode,
  oracle-validated).
- **Opening book** (own compact format) + **ECO opening names** display.
- **PGN export**, perft, built-in test suite runner, benchmark.
- **GUI modes:** text board with panel (move history, captured pieces, book
  moves), SDL2 graphics with mouse and keyboard cursor input.

## Build

```bash
./build.sh     # wrapper (NixOS-aware: nasm, SDL2, gcc)
# or
make           # builds ./chess (text+gfx, dynamic SDL2) and ./chess-static
```

`./chess-static` is a fully static, text-only build — recommended for
benchmarks and engine-vs-engine testing.

## Run

```bash
./chess            # interactive menu (1 player / 2 players / puzzle / UCI ...)
./chess --uci      # straight into UCI mode
```

Moves are entered in long algebraic notation (`e2e4`, `g1f3`). Useful
commands: `new`, `go`, `flip`, `list`, `perft N`, `bench`, `suite <file>`,
`analyze <FEN|bm>`, `gfx` / `text`, `exit`. Non-standard UCI helpers:
`eval` (pure static evaluation of the current position, printed from both
White's and the side-to-move perspective — no search), `evalstate` /
`evaldiff` (NNUE accumulator diagnostics), `tbtest` / `ecotest` /
`bbtest` (tablebase / opening-code / bitboard diagnostics).

Configuration via `chess.ini` (language, search depth, book, eval mode,
NNUE file, Syzygy path, graphics).

## UCI options

`Hash`, `Threads` (Lazy SMP 1-8, persistent worker pool), `OwnBook`, `Ponder`, `MoveOverhead`,
`EvalMode` (0=classic, 1=linear NNUE, 2=HalfKP NNUE, 3=Stockfish 12 HalfKP net — default 3, s fallbackom na 0 pri chýbajúcej sieti), `NnueFile` (path to
the NNUE net), `SyzygyPath`, `SyzygyProbeDepth`.

### Using `EvalMode=3` with a Stockfish 12 net

`EvalMode=3` runs Stockfish 12's HalfKP network natively (bit-exact forward
pass), but the network file is **not bundled** in this repository or its
releases: it comes from GPL-3.0 Stockfish, whereas Zeus code is MIT-licensed.
Download `nn-82215d0fd0df.nnue` yourself from the official Stockfish release
(or Stockfish 12 source) and point Zeus to it. When using UCI, set `NnueFile`
**before** `EvalMode`:

```
setoption name NnueFile value /absolute/path/nn-82215d0fd0df.nnue
setoption name EvalMode value 3
```

Or in `chess.ini`: `eval_mode=3` and `nnue_file=/absolute/path/nn-82215d0fd0df.nnue`.
Default `EvalMode` is `3`. If no path is configured, Zeus tries `nn-82215d0fd0df.nnue`
in the working directory and next to the executable (`/proc/self/exe` directory). If the
net cannot be loaded, Zeus prints `info string evalmode: nnue load failed, fallback classic`
and runs with `EvalMode=0` (classic) — set `EvalMode 0` or `eval_mode=0` explicitly when you
want classic eval intentionally. `Threads=2` gives an additional measured SPRT gain over
`Threads=1` with EvalMode=3.

Example match with cutechess-cli:

```bash
cutechess-cli \
  -engine name=zeus cmd=./chess-static \
  -engine name=opponent cmd=./other-engine \
  -each proto=uci tc=10+0.1 \
  -openings file=openings.pgn format=pgn order=random plies=8 \
  -rounds 100 -games 2 -sprt elo0=0 elo1=8 alpha=0.05 beta=0.05
```

## Strength & speed

Measured on the `v0.1.0` static build, single thread, TC 10+0.1:

- **Speed:** ~700-870k NPS classical eval (bench depth 13, Intel i5-3450);
  ~118k NPS with the experimental H512 NNUE (incremental accumulator,
  SSE4.1 delta updates).
- **Strength (honest, externally calibrated):** far below Arasan 26 (~3350+):
  0-3.5 % in gauntlets. Against **Arasan 19.2 (2016, classical HCE era)**:
  2 % (0-96-4, 100 games, TC 10+0.1) — i.e. an estimated ~2400-2500 Elo
  (CCRL-like scale). Earlier "2600-2700 on the Stockfish `UCI_Elo` scale"
  numbers were calibrated against Stockfish strength-limit levels, which
  turned out to be a soft reference.

Every strength-affecting change is validated with **SPRT** (sequential
probability ratio test, Fishtest-style) or fixed 200-400 game matches — no
merge without a passing verdict. Classical eval is currently the strongest
configuration; the NNUE path is being rebuilt via **distillation from our own
classical eval** (outcome-only training from game results was tested and
rejected — the signal is too weak/noisy at our data scale).

## Screenshots

Text mode with side panel:

![Text mode](screenshots/text_mode.png)

SDL graphics mode:

![SDL mode](screenshots/sdl_mode.png)

## Acknowledgements / references

- Search heuristics: [Chess Programming Wiki](https://www.chessprogramming.org/Main_Page),
  [Stockfish](https://github.com/official-stockfish/Stockfish) as reference.
- NNUE format/training: [nodchip's NNUE branch](https://github.com/nodchip/Stockfish),
  HalfKP feature set.
- Tuning: [Texel's Tuning Method](https://www.chessprogramming.org/Texel%27s_Tuning_Method).
- Tablebases: Syzygy format by Ronald de Man (Fathom `probe.c` semantics),
  validated via [python-chess](https://python-chess.readthedocs.io/).
- Testing: [cutechess-cli](https://github.com/cutechess/cutechess),
  [Fishtest](https://github.com/glinscott/fishtest) SPRT conventions,
  LumbrasGigaBase opening database.
