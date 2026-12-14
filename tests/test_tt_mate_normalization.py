#!/usr/bin/env python3
"""Regresny test: TT konvertuje matove skore medzi ply a root referenciou."""
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


class TestTtMateNormalization(unittest.TestCase):
    def test_mate_scores_are_normalized_across_ply(self):
        with tempfile.TemporaryDirectory(prefix="tt_unit_") as tmp:
            tmp = Path(tmp)
            test_obj = tmp / "tt_unit.o"
            tt_obj = tmp / "tt.o"
            executable = tmp / "tt_unit"
            subprocess.run(
                [
                    "nasm", "-f", "elf64", "-I", str(ROOT / "src") + "/",
                    str(ROOT / "tests" / "tt_unit.asm"), "-o", str(test_obj),
                ],
                check=True,
                capture_output=True,
                text=True,
            )
            subprocess.run(
                [
                    "nasm", "-f", "elf64", "-I", str(ROOT / "src") + "/",
                    str(ROOT / "src" / "tt.asm"), "-o", str(tt_obj),
                ],
                check=True,
                capture_output=True,
                text=True,
            )
            subprocess.run(
                ["ld", str(test_obj), str(tt_obj), "-o", str(executable)],
                check=True,
                capture_output=True,
                text=True,
            )
            result = subprocess.run(
                [str(executable)], capture_output=True, text=True, timeout=10
            )

        self.assertEqual(
            result.returncode,
            0,
            "TT unit test failed "
            "(1=positive mate, 2=negative mate, 3=regular score); "
            f"stdout={result.stdout!r} stderr={result.stderr!r}",
        )


if __name__ == "__main__":
    sys.exit(unittest.main())
