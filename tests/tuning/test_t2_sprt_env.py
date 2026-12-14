#!/usr/bin/env python3
"""Kontrakt testy izolacie SPRT CWD a ini suborov (stdlib unittest, bez matchov)."""

from __future__ import annotations

import configparser
import hashlib
import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "tests/tuning/t2_sprt_env.sh"
NET = ROOT / "scratch/distill_h512_ep2_cp.nnue"
CAND_BIN = ROOT / "chess-static"
BASE_BIN = Path("/tmp/chess-t2-base-1713cd1")
BASH = shutil.which("bash") or "/bin/bash"

# Zivy preflight (1-hierovy match + oracle) je opt-in, aby testy nikdy
# nezatazovali stroj pocas treningu ani nespustili match bez vyslovneho prikazu.
LIVE_PREFLIGHT = os.environ.get("T2_SPRT_LIVE_PREFLIGHT") == "1"


def _read_ini(path: Path) -> dict[str, str]:
    parser = configparser.ConfigParser()
    parser.read(path, encoding="utf-8")
    return dict(parser.items("engine"))


class TestSprtEnvContract(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory(prefix="t2 sprt env ")
        self.addCleanup(self._tmp.cleanup)
        self.tmp = Path(self._tmp.name)
        self.net = self.tmp / "candidate net.nnue"
        self.net.write_bytes(b"NNUE\x03\x00\x00\x00contract-fixture")
        self.cand = self._make_fake_engine("cand engine.sh", "NEW")
        self.base = self._make_fake_engine("base engine.sh", "BASE")
        self.out = self.tmp / "out dir"

    def _make_fake_engine(self, name: str, label: str) -> Path:
        path = self.tmp / name
        path.write_text(
            '#!/bin/sh\nprintf "%s|cwd=%s|args=%s\\n" "' + label + '" "$PWD" "$*"\n',
            encoding="utf-8",
        )
        path.chmod(0o755)
        return path

    def _run(self, *args: str, cwd: Path | None = None, env: dict | None = None):
        return subprocess.run(
            [BASH, str(SCRIPT), *(str(a) for a in args)],
            cwd=str(cwd or ROOT),
            env=env,
            capture_output=True,
            text=True,
            timeout=15,
        )

    def test_syntax_and_brief_contract_tokens(self):
        subprocess.run([BASH, "-n", str(SCRIPT)], check=True)
        txt = SCRIPT.read_text(encoding="utf-8")
        for token in (
            "--prepare-only", "--setup-only", "readlink -f",
            'new_cwd/chess.ini', 'base_cwd/chess.ini',
            'new_engine.sh', 'base_engine.sh',
            "eval_mode=2", "eval_mode=0", "nnue_file=$CAND_NET_ABS",
            "PREFLIGHT: PASS", "option.EvalMode=2", "option.EvalMode=0",
            "doesn't have option|Unknown option|nnue load failed",
            "nnue3_oracle.py", "utils/sprt_ab_run.sh",
            "RUN_TAG=t2_outcome", "GAMES=200", "CONCURRENCY=2", "TC=10+0.1",
            "SRAND=20260916", "OPENINGS_START=1",
            "PGNOUT=tests/reports/sprt_t2_outcome.pgn",
        ):
            self.assertIn(token, txt, token)

    def test_prepare_only_creates_isolated_ini_and_wrappers_without_match(self):
        bin_dir = self.tmp / "fake bin"
        bin_dir.mkdir()
        marker = self.tmp / "cutechess_called"
        fake_cc = bin_dir / "cutechess-cli"
        fake_cc.write_text(f'#!/bin/sh\ntouch "{marker}"\nexit 99\n', encoding="utf-8")
        fake_cc.chmod(0o755)
        env = dict(os.environ, PATH=f"{bin_dir}:{os.environ.get('PATH', '')}")

        proc = self._run("--prepare-only", self.net, self.cand, self.base, self.out, env=env)
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertFalse(marker.exists(), "--prepare-only nesmie spustit cutechess-cli match")

        new_cwd = self.out / "new_cwd"
        base_cwd = self.out / "base_cwd"
        new_ini = _read_ini(new_cwd / "chess.ini")
        base_ini = _read_ini(base_cwd / "chess.ini")

        self.assertEqual(new_ini["eval_mode"], "2")
        self.assertEqual(new_ini["nnue_file"], str(self.net.resolve()))
        self.assertEqual(base_ini["eval_mode"], "0")
        self.assertEqual(base_ini["nnue_file"], "")
        for ini in (new_ini, base_ini):
            self.assertEqual(ini["language"], "en")
            self.assertEqual(ini["threads"], "1")
            self.assertEqual(ini["book"], "")
            self.assertEqual(ini["eco"], "")
            self.assertEqual(ini["syzygy"], "")
            self.assertEqual(ini["debug"], "0")

        net_sha = hashlib.sha256(self.net.read_bytes()).hexdigest()
        self.assertIn(f"candidate_net_sha256: {net_sha}", proc.stdout)
        self.assertIn(f"new_cwd:  {new_cwd.resolve()}", proc.stdout)
        self.assertIn(f"base_cwd: {base_cwd.resolve()}", proc.stdout)

        for wrapper, cwd_dir, binary, label, args in (
            (self.out / "new_engine.sh", new_cwd, self.cand, "NEW", ("--uci",)),
            (self.out / "base_engine.sh", base_cwd, self.base, "BASE", ("go", "depth", "1")),
        ):
            self.assertTrue(os.access(wrapper, os.X_OK), f"{wrapper} nie je spustitelny")
            text = wrapper.read_text(encoding="utf-8")
            self.assertIn(f'cd "{cwd_dir.resolve()}"', text)
            self.assertIn(f'exec "{binary.resolve()}" "$@"', text)
            run = subprocess.run(
                [str(wrapper), *args], capture_output=True, text=True, timeout=5, check=True
            )
            self.assertEqual(
                run.stdout.strip(),
                f"{label}|cwd={cwd_dir.resolve()}|args={' '.join(args)}",
            )

        created = sorted(p.relative_to(self.out).as_posix() for p in self.out.rglob("*") if p.is_file())
        self.assertEqual(created, [
            "base_cwd/chess.ini", "base_engine.sh", "new_cwd/chess.ini", "new_engine.sh",
        ])

    def test_deterministic_paths_from_foreign_cwd_and_symlinks(self):
        link_dir = self.tmp / "links"
        link_dir.mkdir()
        net_link = link_dir / "net_link.nnue"
        cand_link = link_dir / "cand_link"
        base_link = link_dir / "base_link"
        net_link.symlink_to(self.net)
        cand_link.symlink_to(self.cand)
        base_link.symlink_to(self.base)

        rel_out = Path("relative out")
        proc_rel = self._run(
            "--prepare-only", "links/net_link.nnue", "links/cand_link",
            "links/base_link", rel_out, cwd=self.tmp,
        )
        self.assertEqual(proc_rel.returncode, 0, proc_rel.stdout + proc_rel.stderr)

        abs_out = self.tmp / "absolute out"
        proc_abs = self._run(
            "--prepare-only", self.net.resolve(), self.cand.resolve(),
            self.base.resolve(), abs_out.resolve(), cwd=ROOT,
        )
        self.assertEqual(proc_abs.returncode, 0, proc_abs.stdout + proc_abs.stderr)

        nested_out = self.tmp / "new parent" / "nested" / "out"
        proc_nested = self._run(
            "--prepare-only", self.net, self.cand, self.base, nested_out, cwd=self.tmp,
        )
        self.assertEqual(proc_nested.returncode, 0, proc_nested.stdout + proc_nested.stderr)
        self.assertTrue((nested_out / "new_cwd/chess.ini").is_file())
        self.assertTrue((nested_out / "base_cwd/chess.ini").is_file())

        rel_root = (self.tmp / rel_out).resolve()
        abs_root = abs_out.resolve()
        for sub in ("new_cwd/chess.ini", "base_cwd/chess.ini"):
            self.assertEqual(
                (rel_root / sub).read_text(encoding="utf-8"),
                (abs_root / sub).read_text(encoding="utf-8"),
            )
        for wrapper in ("new_engine.sh", "base_engine.sh"):
            rel_txt = (rel_root / wrapper).read_text(encoding="utf-8")
            abs_txt = (abs_root / wrapper).read_text(encoding="utf-8")
            self.assertEqual(rel_txt.replace(str(rel_root), "<OUT>"),
                             abs_txt.replace(str(abs_root), "<OUT>"))
            self.assertNotIn("..", rel_txt)
            self.assertIn(str(self.net.resolve()),
                          (rel_root / "new_cwd/chess.ini").read_text(encoding="utf-8"))

    def test_guards_reject_invalid_inputs_before_writing(self):
        cases = [
            ((), "usage"),
            (("--bogus", self.net, self.cand, self.base, self.out), "--bogus"),
            (("--prepare-only", self.tmp / "missing.nnue", self.cand, self.base, self.out), "net"),
            (("--prepare-only", self.net, self.tmp / "missing_cand", self.base, self.out), "candidate"),
            (("--prepare-only", self.net, self.cand, self.tmp / "missing_base", self.out), "baseline"),
            (("--prepare-only", self.net, self.cand, self.base, "/"), "out_dir"),
            (("--prepare-only", self.net, self.cand, self.base, ROOT), "out_dir"),
        ]
        empty_net = self.tmp / "empty.nnue"
        empty_net.touch()
        cases.append((("--prepare-only", empty_net, self.cand, self.base, self.out), "net"))

        noexec = self.tmp / "noexec_bin"
        noexec.write_text("#!/bin/sh\n", encoding="utf-8")
        noexec.chmod(0o644)
        cases.append((("--prepare-only", self.net, noexec, self.base, self.out), "candidate"))
        cases.append((("--prepare-only", self.net, self.cand, noexec, self.out), "baseline"))

        for args, needle in cases:
            with self.subTest(args=args):
                proc = self._run(*args)
                self.assertNotEqual(proc.returncode, 0, proc.stdout)
                self.assertIn(needle, (proc.stderr + proc.stdout).lower())
                self.assertFalse(self.out.exists(), "pri chybnom vstupe nesmie vzniknut out_dir")

    def test_guard_rejects_file_collision_in_out_dir(self):
        self.out.mkdir()
        (self.out / "new_cwd").write_text("obsadené", encoding="utf-8")
        proc = self._run("--prepare-only", self.net, self.cand, self.base, self.out)
        self.assertNotEqual(proc.returncode, 0)
        self.assertIn("new_cwd", proc.stderr + proc.stdout)
        self.assertFalse((self.out / "base_cwd").exists())


@unittest.skipUnless(
    LIVE_PREFLIGHT
    and NET.exists()
    and CAND_BIN.exists()
    and BASE_BIN.exists()
    and (ROOT / "tests/tuning/.venv/bin/python").exists(),
    "live preflight vypnuty (T2_SPRT_LIVE_PREFLIGHT=1 + net/binarky/venv)",
)
class TestSprtEnvLivePreflight(unittest.TestCase):
    def test_setup_only_creates_isolated_ini_and_passes_preflight(self):
        with tempfile.TemporaryDirectory() as tmp:
            proc = subprocess.run([
                BASH, str(SCRIPT), "--setup-only", str(NET),
                str(CAND_BIN), str(BASE_BIN), tmp,
            ], capture_output=True, text=True, timeout=120)
            self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
            self.assertIn("PREFLIGHT: PASS", proc.stdout)
            new_ini = (Path(tmp) / "new_cwd/chess.ini").read_text(encoding="utf-8")
            base_ini = (Path(tmp) / "base_cwd/chess.ini").read_text(encoding="utf-8")
            self.assertIn(f"nnue_file={NET}", new_ini)
            self.assertIn("eval_mode=2", new_ini)
            self.assertIn("eval_mode=0", base_ini)
            self.assertNotIn("option.NnueFile", proc.stdout)


if __name__ == "__main__":
    unittest.main()
