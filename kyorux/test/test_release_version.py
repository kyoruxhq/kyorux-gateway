"""Regression checks for the version/tag publication guard."""

import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest


SOURCE = Path(__file__).resolve().parents[1] / "dev/release-version.py"


class ReleaseVersionTest(unittest.TestCase):
    def setUp(self):
        self.workspace = tempfile.TemporaryDirectory()
        self.addCleanup(self.workspace.cleanup)
        self.root = Path(self.workspace.name)
        self.script = self.root / "kyorux/dev/release-version.py"
        self.script.parent.mkdir(parents=True)
        shutil.copyfile(SOURCE, self.script)
        self.requirements("1.0.0-rc.1")

    def requirements(self, version):
        (self.root / ".requirements").write_text(
            f"KONG_PACKAGE_NAME=kyorux-oss\nKYORUX_VERSION={version}\n"
        )

    def run_guard(self, *arguments, ref=""):
        return subprocess.run(
            [sys.executable, str(self.script), *arguments],
            env={**os.environ, "GITHUB_REF": ref, "GITHUB_SHA": "a" * 40,
                 "PATH": str(self.root / "bin") + os.pathsep + os.environ["PATH"]},
            text=True, capture_output=True, check=False,
        )

    def test_stable_and_prerelease_versions(self):
        for version in ("1.0.0", "1.0.0-rc.1", "2.1.3-beta.2", "1.0.0-alpha.0"):
            with self.subTest(version=version):
                self.requirements(version)
                result = self.run_guard("--check", "--tag", "v" + version)
                self.assertEqual(result.returncode, 0, result.stderr)

    def test_rejects_malformed_versions(self):
        for version in ("01.0.0", "3.9.4.1", "1.0.0-rc.01", "1.0", "1.0.0;echo"):
            with self.subTest(version=version):
                self.requirements(version)
                self.assertNotEqual(self.run_guard().returncode, 0)

    def test_checks_actions_tag_even_without_tag_argument(self):
        self.assertEqual(
            self.run_guard("--check", ref="refs/tags/v1.0.0-rc.1").returncode, 0
        )
        self.assertNotEqual(
            self.run_guard("--check", ref="refs/tags/v1.0.0").returncode, 0
        )

    def test_checks_explicit_tag(self):
        self.assertNotEqual(self.run_guard("--tag", "1.0.0-rc.1").returncode, 0)
        self.assertNotEqual(self.run_guard("--tag", "v9.0.0").returncode, 0)

    def test_development_ref_and_version_output(self):
        result = self.run_guard(ref="refs/heads/main")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.strip(), "1.0.0-rc.1")

    def test_non_tag_images_have_development_identity(self):
        for ref in ("refs/heads/main", "refs/pull/1/merge", ""):
            result = self.run_guard("--image-version", ref=ref)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(result.stdout.strip(), "1.0.0-rc.1-dev+" + "a" * 12)
        self.requirements("1.0.0")
        self.assertEqual(self.run_guard("--image-version").stdout.strip(),
                         "1.0.0-dev+" + "a" * 12)

    def test_explicit_candidate_and_matching_tag_use_source_version(self):
        for args, ref in ((("--image-version", "--candidate"), "refs/heads/main"),
                          (("--image-version",), "refs/tags/v1.0.0-rc.1")):
            result = self.run_guard(*args, ref=ref)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(result.stdout.strip(), "1.0.0-rc.1")
        self.assertNotEqual(self.run_guard("--image-version", "--candidate",
                                          ref="refs/tags/v9.0.0").returncode, 0)

    def test_actual_package_version_must_match_source(self):
        binary = self.root / "bin/dpkg-deb"
        binary.parent.mkdir()
        for version, accepted in (("1.0.0~rc.1", True), ("0.9.0", False),
                                  ("1.0.0-rc.1", False), ("", False)):
            binary.write_text("#!/bin/sh\nprintf '%s\\n' '" + version + "'\n")
            binary.chmod(0o755)
            result = self.run_guard("--check-deb", "candidate.deb")
            self.assertEqual(result.returncode == 0, accepted, result.stderr)
        binary.write_text("#!/bin/sh\nexit 2\n")
        self.assertNotEqual(self.run_guard("--check-deb", "corrupt.deb").returncode, 0)

    def test_missing_identity_fails(self):
        (self.root / ".requirements").write_text("KONG_PACKAGE_NAME=kong\n")
        self.assertNotEqual(self.run_guard("--check").returncode, 0)


if __name__ == "__main__":
    unittest.main()
