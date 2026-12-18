"""Regression cases for the native workflow path filters.

The matcher supports the literal paths, * and ** used in these workflows.
Unsupported pattern syntax fails so a filter change needs an explicit review.
GitHub itself evaluates the production filters.
"""

from pathlib import Path
import re
import unittest

import yaml


ROOT = Path(__file__).resolve().parents[2]


def matches(pattern, path):
    if any(character in pattern for character in "?+[]{}"):
        raise ValueError(f"Unsupported test pattern: {pattern}")
    expression = re.escape(pattern).replace(r"\*\*", ".*").replace(r"\*", "[^/]*")
    return re.fullmatch(expression, path) is not None


def selected(filters, paths):
    for path in paths:
        included = False
        for pattern in filters:
            if matches(pattern.lstrip("!"), path):
                included = not pattern.startswith("!")
        if included:
            return True
    return False


class WorkflowPathsTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.workflows = {}
        for name in ("lint", "specs", "image", "api-spec"):
            # BaseLoader preserves YAML's 'on' as a string.
            with (ROOT / f".github/workflows/{name}.yml").open() as source:
                cls.workflows[name] = yaml.load(source, Loader=yaml.BaseLoader)

    def checks(self, *paths):
        return {
            name for name, workflow in self.workflows.items()
            if selected(workflow["on"]["pull_request"]["paths"], paths)
        }

    def test_dependency_matrix(self):
        cases = {
            "README.md": set(),
            "docs/guides/migrate-from-kong.md": set(),
            "kyorux/dev/README.md": set(),
            "spec/fixtures/README.md": set(),
            "kong/README.md": set(),
            ".github/workflows/sync-web.yml": set(),
            ".github/workflows/upstream-release.yml": set(),
            "kyorux/ci/upstream/review.py": set(),
            "kyorux/public/export.sh": set(),
            "kyorux/k8s/values-auth.yaml": set(),
            "kyorux/perf/run.sh": set(),
            "kyorux/mcp-diagnostics/server.mjs": set(),
            "kyorux/mcp-diagnostics/package-lock.json": set(),
            ".github/workflows/mcp-diagnostics.yml": set(),
            "kyorux/perf/wrk/keys.lua": {"lint"},
            "kong/kyorux/admin_auth.lua": {"lint", "specs", "image"},
            "kong/api/routes/services.lua": {"lint", "specs", "image", "api-spec"},
            "spec/01-unit/32-kyorux/03-pg_tls_spec.lua": {"lint", "specs"},
            "spec/fixtures/test.yml": {"lint", "specs"},
            "t/01-pdk/test.t": {"lint", "specs"},
            ".luacheckrc": {"lint"},
            ".gitignore": {"lint"},
            "kyorux/dev/lint.sh": {"lint"},
            ".github/workflows/lint.yml": {"lint"},
            "Makefile": {"lint", "specs", "image"},
            "kyorux/kyorux.mk": {"lint", "specs", "image"},
            ".requirements": {"specs", "image"},
            "kong-3.9.4-0.rockspec": {"specs", "image"},
            "BUILD.bazel": {"specs", "image"},
            "build/openresty/patches/fix.patch": {"specs", "image"},
            "bin/kong": {"specs", "image"},
            "scripts/grep-kong-version.sh": {"specs", "image"},
            "kyorux/dev/Dockerfile.builder": {"specs", "image"},
            "kyorux/dev/run-specs.sh": {"specs"},
            "kyorux/dev/services.sh": {"specs"},
            "kyorux/dev/pg-tls-services.sh": {"specs"},
            "kyorux/dev/ci-specs.txt": {"specs"},
            "kyorux/dev/known-failures.txt": {"specs"},
            "kyorux/dev/check-specs.py": {"specs"},
            "kyorux/dev/integration-specs.py": {"specs"},
            "kyorux/dev/integration-exclusions.txt": {"specs"},
            ".busted": {"specs"},
            ".luacov": {"specs"},
            ".github/workflows/specs.yml": {"specs"},
            "kyorux/dev/build-image.sh": {"image"},
            "kyorux/dev/release-version.py": {"image"},
            "kyorux/docker/Dockerfile": {"image"},
            "kyorux/test/deck-e2e.sh": {"image"},
            "kyorux/test/deck-ro-write.yml": {"image"},
            "kyorux/test/go-plugin/main.go": {"image"},
            "kyorux/test/upgrade-rehearsal/rehearsal.sh": set(),
            ".github/actions/image-e2e/action.yml": {"image"},
            ".github/workflows/image.yml": {"image"},
            "docs/api/kyorux-admin-api.yaml": {"image", "api-spec"},
            "docs/api/kyorux-overlay.yaml": {"image", "api-spec"},
            "docs/api/upstream/SOURCE.md": {"api-spec"},
            "tools/api/check_endpoints.py": {"image", "api-spec"},
            "tools/api/build_spec.py": {"api-spec"},
            "tools/api/tests/test_build_spec.py": {"api-spec"},
        }
        for path, expected in cases.items():
            with self.subTest(path=path):
                self.assertEqual(self.checks(path), expected)

    def test_unknown_inputs_run_by_default(self):
        for path in (
            "new-directory/helper.py", "tools/new-tool/check.py",
            ".github/actions/new-shared-action/action.yml",
            ".github/workflows/new-validation.yml",
            "docs/new-helper/check.py",
            "kyorux/dev/new-helper.sh", "kyorux/test/new-check.sh",
        ):
            with self.subTest(path=path):
                self.assertEqual(self.checks(path), {"specs", "image"})
        self.assertEqual(
            self.checks("new-directory/module.lua"), {"lint", "specs", "image"}
        )

    def test_mixed_changes_keep_required_checks(self):
        self.assertEqual(
            self.checks("README.md", "kong/kyorux/encryption.lua"),
            {"lint", "specs", "image"},
        )
        self.assertEqual(
            self.checks("spec/01-unit/example.lua", "docs/api/kyorux-overlay.yaml"),
            {"lint", "specs", "image", "api-spec"},
        )

    def test_push_and_pr_filters_match(self):
        for name in ("lint", "image", "api-spec"):
            with self.subTest(workflow=name):
                events = self.workflows[name]["on"]
                self.assertEqual(events["push"]["paths"], events["pull_request"]["paths"])

    def test_release_and_manual_entry_points_remain(self):
        self.assertEqual(self.workflows["image"]["on"]["push"]["tags"], ["v*"])
        self.assertIn("schedule", self.workflows["image"]["on"])
        self.assertIn("workflow_dispatch", self.workflows["image"]["on"])
        for name in ("lint", "specs"):
            self.assertIn("workflow_call", self.workflows[name]["on"])
        self.assertIn("workflow_dispatch", self.workflows["specs"]["on"])
        self.assertNotIn("schedule", self.workflows["specs"]["on"])
        self.assertEqual(set(self.workflows["specs"]["jobs"]), {"specs"})


if __name__ == "__main__":
    unittest.main()
