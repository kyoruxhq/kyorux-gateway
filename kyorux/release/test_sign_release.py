"""Exercise the signing workflow's version and digest check without a registry."""
import hashlib
import os
from pathlib import Path
import subprocess
import tempfile
import textwrap
import unittest


ROOT = Path(__file__).resolve().parents[2]
WORKFLOW = (ROOT / ".github/workflows/sign-release.yml").read_text()
MANIFEST = '{"schemaVersion":2,"manifests":[]}'
DIGEST = "sha256:" + hashlib.sha256(MANIFEST.encode()).hexdigest()


class SigningTargetTest(unittest.TestCase):
    def setUp(self):
        workspace = tempfile.TemporaryDirectory()
        self.addCleanup(workspace.cleanup)
        self.root = Path(workspace.name)
        skopeo = self.root / "skopeo"
        skopeo.write_text('''#!/bin/sh
[ "$*" = "inspect --raw docker://ghcr.io/kyoruxhq/kyorux-gateway:$VERSION" ] || exit 2
printf '%s' "$MANIFEST"
exit "$REGISTRY_STATUS"
''')
        skopeo.chmod(0o755)
        # Execute the actual workflow step, using the same Bash environment as CI.
        step = WORKFLOW.split("      - name: Validate the published release\n", 1)[1]
        self.check = textwrap.dedent(step.split("        run: |\n", 1)[1].split("\n\n", 1)[0])

    def validate(self, version="1.0.1", digest=DIGEST, registry_status="0"):
        env = {**os.environ, "PATH": str(self.root) + os.pathsep + os.environ["PATH"],
               "IMAGE": "ghcr.io/kyoruxhq/kyorux-gateway", "VERSION": version,
               "DIGEST": digest, "MANIFEST": MANIFEST, "REGISTRY_STATUS": registry_status}
        return subprocess.run(["bash", "-c", self.check], env=env,
                              capture_output=True, text=True)

    def test_published_version_matches_digest(self):
        for version in ("1.0.1", "2.0.0-beta.1"):
            with self.subTest(version=version):
                result = self.validate(version=version)
                self.assertEqual(result.returncode, 0, result.stderr)

    def test_other_digest_is_rejected(self):
        result = self.validate(digest="sha256:" + "a" * 64)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("published version digest differs", result.stdout)

    def test_registry_failure_is_rejected(self):
        self.assertNotEqual(self.validate(registry_status="1").returncode, 0)

    def test_invalid_inputs_are_rejected(self):
        for kwargs in ({"version": "main"}, {"version": "sha-1234"}, {"version": "2.0.0-beta"},
                       {"digest": "1.0.1"}):
            with self.subTest(kwargs=kwargs):
                self.assertNotEqual(self.validate(**kwargs).returncode, 0)

    def test_signing_job_requires_main(self):
        self.assertIn("github.ref == 'refs/heads/main'", WORKFLOW)


if __name__ == "__main__":
    unittest.main()
