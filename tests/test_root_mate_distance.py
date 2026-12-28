#!/usr/bin/env python3
"""Regresne testy root ply: matova vzdialenost a child PV."""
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
INFO_RE = re.compile(
    r"^info depth (\d+) score (?:cp|mate) (-?\d+) nodes (\d+) time (\d+) pv (.*)$"
)
MINIMAL_INI = """[engine]
language=en
book=
eco=
eval_mode=0
threads=1
syzygy=
debug=0
"""


def run_search(fen, depth):
    with tempfile.TemporaryDirectory(prefix="root_mate_distance_") as tmp:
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
            proc.stdin.write(f"uci\nposition fen {fen}\ngo depth {depth}\n")
            proc.stdin.flush()
            if not bestmove_seen.wait(timeout=10):
                proc.kill()
                output_reader.join(timeout=5)
                raise AssertionError("Timeout waiting for bestmove:\n" + "\n".join(lines[-30:]))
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
    return lines


class TestRootMateDistance(unittest.TestCase):
    def test_mate_in_one_is_one_ply_from_root(self):
        lines = run_search("7k/8/5KQ1/8/8/8/8/8 w - - 0 1", 1)
        scores = [
            int(match.group(2))
            for line in lines
            if (match := INFO_RE.match(line)) and match.group(1) == "1"
        ]
        bestmoves = [line.split()[1] for line in lines if line.startswith("bestmove ")]
        self.assertEqual(bestmoves, ["g6g7"], lines)
        # `score mate 1` zodpoveda internemu MATE_SCORE - 1 = 49999 (terminal ply 1).
        self.assertEqual(
            scores,
            [1],
            "Mate delivered by the root move is at child ply 1, not ply 0",
        )
        self.assertTrue(
            any(l.startswith("info depth 1 score mate 1 ") for l in lines),
            lines,
        )

    def test_root_pv_includes_child_line(self):
        lines = run_search(
            "rnbqkbnr/pppppppp/8/8/8/8/PPPPPPPP/RNBQKBNR w KQkq - 0 1", 3
        )
        infos = [match for line in lines if (match := INFO_RE.match(line))]
        depth3 = [match for match in infos if match.group(1) == "3"]
        bestmoves = [line.split()[1] for line in lines if line.startswith("bestmove ")]

        self.assertEqual(len(depth3), 1, lines)
        pv = depth3[0].group(5).split()
        self.assertGreaterEqual(len(pv), 2, f"Root PV lost child line: {pv}")
        self.assertEqual(bestmoves, [pv[0]], lines)


if __name__ == "__main__":
    if not ENGINE.is_file():
        raise SystemExit(f"Missing engine binary: {ENGINE}")
    sys.exit(unittest.main())
