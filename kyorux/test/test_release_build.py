"""Exercise build policy with Bazel/dpkg boundaries mocked; no gateway build."""
import hashlib
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]


class ReleaseBuildTest(unittest.TestCase):
    def setUp(self):
        self.workspace = tempfile.TemporaryDirectory()
        self.addCleanup(self.workspace.cleanup)
        self.root = Path(self.workspace.name)
        (self.root / "kyorux/dev").mkdir(parents=True)
        (self.root / "bin").mkdir()
        for name in ("build-deb.sh", "release-version.py"):
            shutil.copyfile(ROOT / "kyorux/dev" / name, self.root / "kyorux/dev" / name)
        (self.root / ".requirements").write_text("KONG_PACKAGE_NAME=kyorux-oss\nKYORUX_VERSION=1.0.0-rc.1\n")
        self.binary("bazel", '''#!/usr/bin/env bash
printf '%s\n' "$*" >> "$CALL_LOG"
if [[ " $* " == *" :kong_deb "* ]]; then
  mkdir -p bazel-bin/pkg
  printf 'synthetic' > bazel-bin/pkg/kyorux-oss.amd64.deb
fi
''')
        self.binary("dpkg", "#!/bin/sh\nprintf 'amd64\\n'\n")
        self.binary("dpkg-deb", '#!/bin/sh\nprintf "%s\\n" "$PACKAGE_VERSION"\n')

    def binary(self, name, text):
        p = self.root / "bin" / name
        p.write_text(text)
        p.chmod(0o755)

    def build(self, candidate="false", ref="", package="1.0.0~rc.1"):
        env = {**os.environ, "PATH": str(self.root / "bin") + os.pathsep + os.environ["PATH"],
               "KYORUX_CANDIDATE": candidate, "GITHUB_REF": ref,
               "KYORUX_BAZEL_ROOT": "/warm-output-tree", "KYORUX_REPOSITORY_CACHE": "/warm-downloads",
               "TMPDIR": str(self.root), "CALL_LOG": str(self.root / "calls"),
               "PACKAGE_VERSION": package}
        result = subprocess.run(["bash", "kyorux/dev/build-deb.sh", "dist/package.deb"],
                                cwd=self.root, env=env, capture_output=True, text=True)
        calls = (self.root / "calls").read_text() if (self.root / "calls").exists() else ""
        return result, calls

    def test_development_refreshes_bindings_and_checks_package(self):
        result, calls = self.build()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("sync --only=kong_bindings --only=openresty", calls)
        self.assertIn("--output_user_root=/warm-output-tree", calls)
        self.assertIn("--repository_cache=/warm-downloads", calls)
        self.assertTrue((self.root / "dist/package.deb").exists())

    def test_candidate_ignores_warm_output_and_all_reusable_caches(self):
        for candidate, ref in (("true", ""), ("false", "refs/tags/v1.0.0-rc.1")):
            result, calls = self.build(candidate, ref)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertNotIn("/warm-output-tree", calls)
            self.assertNotIn("/warm-downloads", calls)
            for flag in ("--nosystem_rc", "--nohome_rc", "--repository_cache=",
                         "--disk_cache=", "--remote_cache=", "--remote_executor=",
                         "--noremote_accept_cached", "--noremote_upload_local_results"):
                self.assertIn(flag, calls)
            self.assertIn("kyorux-candidate-bazel.", calls)
            (self.root / "calls").write_text("")

    def test_stable_release_uses_unmodified_debian_version(self):
        (self.root / ".requirements").write_text("KONG_PACKAGE_NAME=kyorux-oss\nKYORUX_VERSION=1.0.0\n")
        result, calls = self.build(ref="refs/tags/v1.0.0", package="1.0.0")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("kyorux-candidate-bazel.", calls)
        self.assertTrue((self.root / "dist/package.deb").exists())

    def test_stale_package_stops_before_artifact_copy(self):
        result, _ = self.build(package="0.9.0")
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse((self.root / "dist/package.deb").exists())

    def test_bazel_failure_is_fatal(self):
        self.binary("bazel", "#!/bin/sh\nexit 2\n")
        result, _ = self.build("true")
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse((self.root / "dist/package.deb").exists())

    def test_invalid_candidate_mode_blocks(self):
        result, calls = self.build("yes")
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(calls, "")


class ImageBuildPolicyTest(unittest.TestCase):
    binary = ReleaseBuildTest.binary

    def setUp(self):
        ReleaseBuildTest.setUp(self)
        shutil.copyfile(ROOT / "kyorux/dev/build-image.sh", self.root / "kyorux/dev/build-image.sh")
        (self.root / "build/dockerfiles").mkdir(parents=True)
        (self.root / "build/dockerfiles/entrypoint.sh").write_text("synthetic")
        self.binary("git", "#!/bin/sh\nprintf 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\\n'\n")
        self.binary("docker", r'''#!/usr/bin/env bash
printf '%s\n' "$*" >> "$CALL_LOG"
if [[ "$*" == *"build-deb.sh"* ]]; then
  printf 'synthetic' > kyorux-oss.deb
fi
''')

    def test_candidate_image_has_no_warm_mount_or_layer_reuse(self):
        result = subprocess.run(["bash", "kyorux/dev/build-image.sh", "synthetic:candidate"],
                                cwd=self.root, capture_output=True, text=True,
                                env={**os.environ, "PATH": str(self.root / "bin") + os.pathsep + os.environ["PATH"],
                                     "KYORUX_CANDIDATE": "true", "GITHUB_REF": "", "GITHUB_SHA": "a" * 40,
                                     "CALL_LOG": str(self.root / "calls"), "KYORUX_BAZEL_VOLUME": "warm-test-volume"})
        self.assertEqual(result.returncode, 0, result.stderr)
        calls = (self.root / "calls").read_text()
        self.assertNotIn("warm-test-volume", calls)
        self.assertIn("build --no-cache", calls)
        self.assertIn("KYORUX_BUILD_CACHE=isolated", calls)
        self.assertIn("VERSION=1.0.0-rc.1", calls)
        self.assertNotIn("-dev+", calls)


class BazeliskInstallTest(unittest.TestCase):
    def setUp(self):
        workspace = tempfile.TemporaryDirectory()
        self.addCleanup(workspace.cleanup)
        self.root = Path(workspace.name)
        curl = self.root / "curl"
        curl.write_text('#!/bin/sh\n[ "$2" = "-o" ] || exit 2\nprintf "synthetic bazelisk" > "$3"\n')
        curl.chmod(0o755)
        self.destination = self.root / "bazel"
        self.checksum = hashlib.sha256(b"synthetic bazelisk").hexdigest()

    def install(self, version, arch, checksum=""):
        env = {**os.environ, "PATH": str(self.root) + os.pathsep + os.environ["PATH"],
               "BAZELISK_SHA256": checksum, "TMPDIR": str(self.root)}
        return subprocess.run(
            ["bash", str(ROOT / "kyorux/dev/install-bazelisk.sh"), version, arch,
             str(self.destination)], env=env, capture_output=True, text=True)

    def test_pinned_release_rejects_modified_downloads(self):
        for arch in ("amd64", "arm64"):
            with self.subTest(arch=arch):
                result = self.install("v1.20.0", arch, self.checksum)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("FAILED", result.stdout)
                self.assertFalse(self.destination.exists())

    def test_custom_release_requires_checksum(self):
        result = self.install("v1.99.0", "amd64")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("pinned SHA-256 checksum", result.stderr)
        self.assertFalse(self.destination.exists())

    def test_matching_checksum_installs_executable(self):
        result = self.install("v1.99.0", "arm64", self.checksum)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.destination.read_bytes(), b"synthetic bazelisk")
        self.assertTrue(os.access(self.destination, os.X_OK))


if __name__ == "__main__":
    unittest.main()
