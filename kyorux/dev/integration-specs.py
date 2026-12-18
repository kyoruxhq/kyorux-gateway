#!/usr/bin/env python3
"""Spec files and settings for the integration suites (#117).

spec/02-integration runs as two suites, defined in .ci/test_suites.json:
"integration" (PostgreSQL) and "dbless" (KONG_TEST_DATABASE=off), each with
its own excluded tags. This script reads that file and drops the spec files
listed in kyorux/dev/integration-exclusions.txt (each with its reason).

Usage (from the repository root):
  integration-specs.py list <suite>   spec files, one per line
  integration-specs.py env <suite>    shell exports for run-specs.sh
"""

import json
import shlex
import sys
from pathlib import Path

SUITES = ("integration", "dbless")
ROOT = Path(__file__).resolve().parents[2]
EXCLUSIONS = ROOT / "kyorux/dev/integration-exclusions.txt"


def suite(name):
    for entry in json.loads((ROOT / ".ci/test_suites.json").read_text()):
        if entry["name"] == name:
            return entry
    sys.exit(f"suite {name} not found in .ci/test_suites.json")


def exclusions():
    """Returns {path: reason}. Format: "<path> <reason>"; a path ending in "/"
    excludes a directory. Every line needs a reason."""
    excluded = {}
    for number, line in enumerate(EXCLUSIONS.read_text().splitlines(), 1):
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        path, _, reason = line.partition(" ")
        if not reason.strip():
            sys.exit(f"{EXCLUSIONS}:{number}: exclusion without a reason")
        if not (ROOT / path).exists():
            sys.exit(f"{EXCLUSIONS}:{number}: {path} does not exist")
        if (ROOT / path).is_dir() != path.endswith("/"):
            sys.exit(f"{EXCLUSIONS}:{number}: end a directory with \"/\" and only a directory")
        excluded[path] = reason.strip()
    return excluded


def matches(rel, entry):
    return rel == entry or (entry.endswith("/") and rel.startswith(entry))


def candidates(name):
    files = []
    for target in suite(name)["specs"]:
        path = ROOT / target
        if not path.exists():
            sys.exit(f".ci/test_suites.json: {target} ({name}) does not exist")
        found = sorted(path.rglob("*_spec.lua")) if path.is_dir() else [path]
        files += [spec.relative_to(ROOT).as_posix() for spec in found]
    return files


def spec_files(name):
    excluded = exclusions()
    # an exclusion that matches no file of any suite is stale
    every = [rel for suite_name in SUITES for rel in candidates(suite_name)]
    for entry in excluded:
        if not any(matches(rel, entry) for rel in every):
            sys.exit(f"{EXCLUSIONS}: {entry} matches no spec file of {', '.join(SUITES)}")
    return [rel for rel in candidates(name) if not any(matches(rel, e) for e in excluded)]


def main():
    if len(sys.argv) != 3 or sys.argv[1] not in ("list", "env") or sys.argv[2] not in SUITES:
        sys.exit(__doc__)
    command, name = sys.argv[1:]
    if command == "list":
        print("\n".join(spec_files(name)))
        return
    entry = suite(name)
    for key, value in entry.get("environment", {}).items():
        print(f"export {key}={shlex.quote(value)}")
    print(f"export BUSTED_ARGS={shlex.quote('--exclude-tags=' + entry['exclude_tags'])}")


if __name__ == "__main__":
    main()
