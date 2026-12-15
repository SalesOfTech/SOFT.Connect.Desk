import argparse
import io
from contextlib import redirect_stdout
from pathlib import Path
import subprocess
import unittest
from unittest import mock

import preprocess


class PackageMetadataTests(unittest.TestCase):
    bundle = Path("Build workspace") / "Desk Operator"
    executable = bundle / "SOFT.Connect.Desk.exe"

    def setUp(self):
        globals_patch = mock.patch.multiple(
            preprocess, g_display_version="", g_version="", g_build_date=""
        )
        globals_patch.start()
        self.addCleanup(globals_patch.stop)

    def init(self, version=""):
        with redirect_stdout(io.StringIO()):
            return preprocess.init_global_vars(
                self.bundle, "SOFT.Connect.Desk", argparse.Namespace(version=version)
            )

    def runner_call(self, flag):
        return mock.call(
            [str(self.executable), flag], cwd=self.bundle, capture_output=True,
            check=True, encoding="utf-8", timeout=30
        )

    @mock.patch.object(preprocess.subprocess, "run")
    def test_reads_version_and_date_as_separate_arguments(self, run):
        run.side_effect = [
            subprocess.CompletedProcess([], 0, "1.5.5-soft.1\r\n", "non-fatal warning\n"),
            subprocess.CompletedProcess([], 0, "2026-12-15 13:15\r\n", ""),
        ]
        self.assertTrue(self.init())
        self.assertEqual(run.call_args_list, [
            self.runner_call("--version"), self.runner_call("--build-date")
        ])
        self.assertEqual(preprocess.g_display_version, "1.5.5-soft.1")
        self.assertEqual(preprocess.g_version, "1.5.501")
        self.assertEqual(preprocess.g_build_date, "2026-12-15 13:15")

    @mock.patch.object(preprocess.subprocess, "run")
    def test_explicit_version_still_checks_build_date(self, run):
        run.return_value = subprocess.CompletedProcess([], 0, "2026-12-15 13:15\n", "")
        self.assertTrue(self.init("1.5.5-soft.1-preview.2"))
        self.assertEqual(run.call_args_list, [self.runner_call("--build-date")])
        self.assertEqual(preprocess.g_version, "1.5.501")

    @mock.patch.object(preprocess.subprocess, "run")
    def test_nonzero_process_cannot_supply_a_version(self, run):
        run.side_effect = subprocess.CalledProcessError(1, ["desk", "--version"], "1.5.5-soft.1")
        self.assertFalse(self.init())
        self.assertEqual(preprocess.g_version, "")

    @mock.patch.object(preprocess.subprocess, "run")
    def test_timeout_or_invalid_date_fails_closed(self, run):
        run.side_effect = subprocess.TimeoutExpired(["desk", "--build-date"], 30)
        self.assertFalse(self.init("1.5.5-soft.1"))
        run.side_effect = None
        run.return_value = subprocess.CompletedProcess([], 0, "2026-12-15 13:15\nextra", "")
        self.assertFalse(self.init("1.5.5-soft.1"))
        self.assertEqual(preprocess.g_build_date, "")


if __name__ == "__main__":
    unittest.main()
