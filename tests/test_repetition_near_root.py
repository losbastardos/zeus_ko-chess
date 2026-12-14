#!/usr/bin/env python3
"""Regresny test: tretia repeticia z historie hry plati aj na ply 1."""
import os
import re
import subprocess
import sys
import tempfile
import threading
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
ENGINE = Path(os.environ.get("ENGINE_PATH", str(ROOT / "chess-static"))).resolve()
MOVES = (
    "g2g4 e7e5 d2d3 d7d5 f1g2 c7c6 g4g5 f8d6 e2e4 g8e7 "
    "e4d5 c6d5 b1c3 c8e6 a2a3 b8c6 g1e2 d8b6 e1g1 e8g8 "
    "c3a4 b6c7 b2b4 c6d4 e2d4 e5d4 a4c5 d6h2 g1h1 h2d6 "
    "c5e6 f7e6 d1g4 e7f5 a1a2 a7a5 b4b5 c7d7 a3a4 d7f7 "
    "f1e1 d6b4 e1e2 b4c5 c1f4 a8c8 a2a1 f8d8 f4d2 c5b6 "
    "h1g1 g8h8 d2f4 b6c5 f4d2 c5b6 d2f4 b6c5 f4d2"
)
DEPTH = 12
TIMEOUT_S = 30
ROOT_DIAG_RE = re.compile(
    r"^info string root_diag move=c5b6 score=(-?\d+) "
    r"alpha=(-?\d+) beta=(-?\d+) flag=(\S+)"
)
MINIMAL_INI = """[engine]
language=en
book=
eco=
book_mode=0
eval_mode=0
threads=1
syzygy=
debug=0
"""


def run_game_history_search():
    with tempfile.TemporaryDirectory(prefix="repetition_near_root_") as tmp:
        Path(tmp, "chess.ini").write_text(MINIMAL_INI, encoding="utf-8")
        proc = subprocess.Popen(
            [str(ENGINE), "--uci"],
            cwd=tmp,
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            bufsize=1,
        )
        lines = []
        bestmove_seen = threading.Event()

        def reader():
            for line in proc.stdout:
                lines.append(line.rstrip("\r\n"))
                if line.startswith("bestmove "):
                    bestmove_seen.set()

        output_reader = threading.Thread(target=reader, daemon=True)
        output_reader.start()
        try:
            proc.stdin.write(
                "uci\nsetoption name Threads value 1\nrootdiag\n"
                f"position startpos moves {MOVES}\ngo depth {DEPTH}\n"
            )
            proc.stdin.flush()
            if not bestmove_seen.wait(timeout=TIMEOUT_S):
                proc.kill()
                output_reader.join(timeout=5)
                raise AssertionError(
                    "Timeout waiting for bestmove; output tail:\n"
                    + "\n".join(lines[-40:])
                )
            proc.stdin.write("quit\n")
            proc.stdin.flush()
            proc.wait(timeout=10)
            output_reader.join(timeout=5)
        finally:
            if proc.poll() is None:
                proc.kill()
                proc.wait()
            for stream in (proc.stdin, proc.stdout, proc.stderr):
                if stream:
                    stream.close()

    if proc.returncode != 0:
        raise AssertionError(
            f"Engine exited with {proc.returncode}:\n" + "\n".join(lines[-40:])
        )
    return lines


class TestRepetitionNearRoot(unittest.TestCase):
    def test_third_occurrence_after_root_move_scores_draw(self):
        lines = run_game_history_search()
        scores = [
            int(match.group(1))
            for line in lines
            if (match := ROOT_DIAG_RE.match(line))
        ]

        self.assertTrue(scores, "Missing root_diag entries for c5b6")
        self.assertEqual(
            scores,
            [0] * len(scores),
            "c5b6 creates the third occurrence of the position after 25...Bb6 "
            "and 27...Bb6, so every search iteration must score it as a draw",
        )


if __name__ == "__main__":
    if not ENGINE.is_file():
        raise SystemExit(f"Missing engine binary: {ENGINE}")
    sys.exit(unittest.main())
