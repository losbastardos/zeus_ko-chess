#!/usr/bin/env python3
"""Kontrakt test t2_outcome_pipeline.sh (stdlib unittest)."""

import os
import shutil
import subprocess
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "tests/tuning/t2_outcome_pipeline.sh"
BASH = shutil.which("bash") or "/bin/bash"
MINIMAL_PATH = os.path.dirname(BASH) + ":/usr/bin:/bin:/run/current-system/sw/bin"


class TestPipelineScript(unittest.TestCase):
    def test_syntax_and_mandatory_parameters(self):
        subprocess.run([BASH, "-n", str(SCRIPT)], check=True)
        txt = SCRIPT.read_text(encoding="utf-8")
        for token in (
            "--mode outcome", "--eval-scale 10.0", "--cp-clip 1500.0",
            "--balance", "--valid-mod 41", "--fixed-shifts",
            "--target-mode outcome", "--lr 1e-3", "--l2 0", "--scale 1.0",
            "--result-weight 0.25", "--result-span 600.0", "--hidden 512",
            "SHARD_SIZE=2000000", "TRAIN_N=6000000", "VALID_N=150000",
            "avail_kb", "df --output=avail",
        ):
            self.assertIn(token, txt, token)

    def test_missing_source_csv_fails_before_writing(self):
        proc = subprocess.run(
            [BASH, str(SCRIPT), "prepare"],
            env={"PATH": MINIMAL_PATH, "SMOKE": "1", "CSV": "/nonexistent/t2.csv"},
            capture_output=True, text=True)
        self.assertNotEqual(proc.returncode, 0)
        self.assertIn("missing CSV", proc.stderr + proc.stdout)

    def test_missing_init_net_fails_before_writing(self):
        proc = subprocess.run(
            [BASH, str(SCRIPT), "train"],
            env={"PATH": MINIMAL_PATH, "SMOKE": "1",
                 "CSV": str(ROOT / "tests/tuning/pyenv.sh"),
                 "INIT_NNUE": "/nonexistent/init.nnue"},
            capture_output=True, text=True)
        self.assertNotEqual(proc.returncode, 0)
        self.assertIn("missing init net", proc.stderr + proc.stdout)

    def test_invalid_stage_fails(self):
        proc = subprocess.run(
            [BASH, str(SCRIPT), "bogus"],
            env={"PATH": MINIMAL_PATH, "SMOKE": "1"},
            capture_output=True, text=True)
        self.assertNotEqual(proc.returncode, 0)
        self.assertIn("invalid stage", proc.stderr + proc.stdout)


if __name__ == "__main__":
    unittest.main()
