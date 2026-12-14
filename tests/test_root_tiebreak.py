#!/usr/bin/env python3
"""Regresny test root tie-breaku: root skore musi sediet s maximom root_top.

Spustenie: tests/tuning/pyenv.sh tests/test_root_tiebreak.py
Interaktivne UCI (quit az po bestmove), izolovane temp CWD s minimalnym chess.ini.
"""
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

TRIGGER_FEN = "r1b1k2r/p1p2ppp/2Nb1n2/3p4/3Q4/P3PqP1/1PP2P1P/RNB1K2R w KQkq - 1 11"
SEARCH_DEPTH = 12
TIMEOUT_S = 30

INFO_RE = re.compile(r"^info depth (\d+) score (cp|mate) (-?\d+)\b")
ROOT_TOP_RE = re.compile(r"^info string root_top(?:\s+(.*))?$")
ROOT_DIAG_RE = re.compile(
    r"^info string root_diag move=(\S+) score=(-?\d+) alpha=(-?\d+) "
    r"beta=(-?\d+) flag=(\S+) nodes=(\d+) pv=(\S+)"
)
BESTMOVE_RE = re.compile(r"^bestmove (\S+)")
TOP_ENTRY_RE = re.compile(r"^([a-h][1-8][a-h][1-8][qrbn]?)/(-?\d+)$")

MINIMAL_INI = """[engine]
language=en
search_depth=12
book=
eco=
book_mode=0
eval_mode=0
threads=1
syzygy=
debug=0
"""


def parse_search_output(lines):
    iterations = []
    current = None
    bestmove = None
    for line in lines:
        m = INFO_RE.match(line)
        if m:
            if current is not None:
                iterations.append(current)
            current = {
                "depth": int(m.group(1)),
                "score": int(m.group(3)) if m.group(2) == "cp" else None,
                "top": [],
                "diag": [],
            }
            continue
        m = ROOT_TOP_RE.match(line)
        if m and current is not None:
            for token in (m.group(1) or "").split():
                entry = TOP_ENTRY_RE.match(token)
                if entry:
                    current["top"].append((entry.group(1), int(entry.group(2))))
            continue
        m = ROOT_DIAG_RE.match(line)
        if m and current is not None:
            current["diag"].append((m.group(1), int(m.group(2))))
            continue
        m = BESTMOVE_RE.match(line)
        if m:
            bestmove = m.group(1)
    if current is not None:
        iterations.append(current)
    return iterations, bestmove


class TestRootTiebreakScore(unittest.TestCase):
    def _run_interactive_uci(self, fen, depth):
        self.assertTrue(ENGINE.is_file(), f"Missing engine binary: {ENGINE}")
        with tempfile.TemporaryDirectory(prefix="root_tiebreak_") as tmp:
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

            def _reader():
                for line in proc.stdout:
                    lines.append(line.rstrip("\r\n"))
                    if line.startswith("bestmove "):
                        bestmove_seen.set()

            reader = threading.Thread(target=_reader, daemon=True)
            reader.start()
            try:
                proc.stdin.write(
                    "uci\n"
                    "setoption name OwnBook value false\n"
                    "setoption name Threads value 1\n"
                    "setoption name Hash value 64\n"
                    "rootdiag\n"
                    f"position fen {fen}\n"
                    f"go depth {depth}\n"
                )
                proc.stdin.flush()
                if not bestmove_seen.wait(timeout=TIMEOUT_S):
                    proc.kill()
                    reader.join(timeout=5)
                    self.fail(
                        f"Timeout {TIMEOUT_S}s waiting for bestmove; output tail:\n"
                        + "\n".join(lines[-40:])
                    )
                # quit az po bestmove, aby check_time neprerusil search
                proc.stdin.write("quit\n")
                proc.stdin.flush()
                proc.wait(timeout=10)
                reader.join(timeout=5)
            finally:
                if proc.poll() is None:
                    proc.kill()
                    proc.wait()
                if proc.stdin:
                    proc.stdin.close()
                if proc.stdout:
                    proc.stdout.close()
                if proc.stderr:
                    proc.stderr.close()
            return proc.returncode, lines

    def test_tied_root_score_matches_root_top_maximum(self):
        rc, lines = self._run_interactive_uci(TRIGGER_FEN, SEARCH_DEPTH)
        iterations, bestmove = parse_search_output(lines)

        self.assertEqual(rc, 0, "Engine exited non-zero:\n" + "\n".join(lines[-40:]))
        self.assertIsNotNone(bestmove, "Missing bestmove before quit")
        self.assertEqual(
            [it["depth"] for it in iterations],
            list(range(1, SEARCH_DEPTH + 1)),
            "Not all ID iterations completed:\n" + "\n".join(lines[-40:]),
        )

        has_root_tie = any(
            len({s for _, s in it["diag"]}) < len(it["diag"])
            for it in iterations
        )
        self.assertTrue(has_root_tie, "Test precondition failed: no tied root scores")

        for it in iterations:
            if it["score"] is None:
                continue
            depth = it["depth"]
            self.assertTrue(it["top"], f"depth {depth}: missing root_top")
            self.assertTrue(it["diag"], f"depth {depth}: missing root_diag")

            top_max = max(s for _, s in it["top"])
            diag_max = max(s for _, s in it["diag"])
            self.assertEqual(
                it["score"],
                top_max,
                f"depth {depth}: root score cp {it['score']} != root_top max {top_max}; "
                f"root_top={it['top']} bestmove={bestmove}",
            )
            self.assertEqual(
                it["score"],
                diag_max,
                f"depth {depth}: root score cp {it['score']} != root_diag max {diag_max}",
            )

        final = iterations[-1]
        best_scores = [s for m, s in final["diag"] if m == bestmove]
        self.assertTrue(
            best_scores,
            f"bestmove {bestmove} missing in depth {final['depth']} root_diag",
        )
        self.assertEqual(
            final["score"],
            best_scores[0],
            f"bestmove {bestmove} score {best_scores[0]} "
            f"!= depth {final['depth']} root score cp {final['score']}; "
            f"root_top={final['top']}",
        )


if __name__ == "__main__":
    sys.exit(unittest.main())
