#!/usr/bin/env python3
"""Compare the paths documented in the Admin API spec with the routes a running
Kyorux serves (GET /endpoints). Fails if the spec documents a path Kyorux does
not serve (except overlay `expected_unserved`); reports served paths the spec
does not document.

Usage: check_endpoints.py <spec.yaml> <endpoints.json|-> [--overlay <overlay.yaml>]
("-" reads the GET /endpoints JSON from stdin.)
"""
import argparse
import json
import re
import sys

PARAM = re.compile(r"\{[^}/]*\}|:[^/]+")


def normalize(path):
    path = PARAM.sub("{}", path)
    return path.rstrip("/") or "/"


def compare(spec_paths, served, expected_unserved):
    served_norm = {normalize(p) for p in served}
    expected = {normalize(p) for p in expected_unserved}
    spec_norm = {normalize(p) for p in spec_paths}
    unserved = sorted(p for p in spec_paths if normalize(p) not in served_norm and normalize(p) not in expected)
    undocumented = sorted(p for p in served if normalize(p) not in spec_norm)
    return unserved, undocumented


def main(argv=None):
    import yaml

    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("spec")
    parser.add_argument("endpoints")
    parser.add_argument("--overlay")
    args = parser.parse_args(argv)

    with open(args.spec) as f:
        spec_paths = list(yaml.safe_load(f)["paths"])
    if args.endpoints == "-":
        served = json.load(sys.stdin)["data"]
    else:
        with open(args.endpoints) as f:
            served = json.load(f)["data"]
    expected = []
    if args.overlay:
        with open(args.overlay) as f:
            expected = yaml.safe_load(f).get("expected_unserved", []) or []

    unserved, undocumented = compare(spec_paths, served, expected)
    print(f"{len(spec_paths)} documented paths, {len(served)} served routes")
    if undocumented:
        print(f"served but not documented ({len(undocumented)}):")
        for path in undocumented:
            print(f"  {path}")
    if unserved:
        print(f"ERROR: documented but not served ({len(unserved)}):")
        for path in unserved:
            print(f"  {path}")
        return 1
    print("OK: every documented path is served")
    return 0


if __name__ == "__main__":
    sys.exit(main())
