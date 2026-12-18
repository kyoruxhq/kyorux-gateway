#!/usr/bin/env python3
"""Read and validate the Kyorux OSS version without publishing artifacts."""

import argparse
import os
from pathlib import Path
import re
import subprocess
import sys


ROOT = Path(__file__).resolve().parents[2]
VERSION_PATTERN = r"(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(?:-(?:alpha|beta|rc)\.(0|[1-9][0-9]*))?"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--check", action="store_true", help="validate and show release identity")
    parser.add_argument("--tag", help="require this Git tag to match the source version")
    parser.add_argument("--image-version", action="store_true", help="OCI version: development unless tag/candidate")
    parser.add_argument("--candidate", action="store_true", help="explicit candidate preparation (not release approval)")
    parser.add_argument("--check-deb", type=Path, help="verify the built Debian package version")
    args = parser.parse_args()
    requirements = dict(re.findall(r"^([A-Z_]+)=([^\s#]+)", (ROOT / ".requirements").read_text(), re.M))
    version = requirements.get("KYORUX_VERSION", "")
    if not re.fullmatch(VERSION_PATTERN, version):
        parser.error("KYORUX_VERSION must be x.y.z or x.y.z-(alpha|beta|rc).N")
    if requirements.get("KONG_PACKAGE_NAME") != "kyorux-oss":
        parser.error("KONG_PACKAGE_NAME must be kyorux-oss")
    tag = args.tag
    if os.environ.get("GITHUB_REF", "").startswith("refs/tags/"):
        tag = tag or os.environ["GITHUB_REF"].removeprefix("refs/tags/")
    if tag is not None and tag != "v" + version:
        parser.error(f"tag {tag!r} must match v{version}")
    if args.check_deb:
        try:
            actual = subprocess.check_output(
                ["dpkg-deb", "-f", str(args.check_deb), "Version"], text=True
            ).strip()
        except (OSError, subprocess.CalledProcessError) as exc:
            parser.error(f"cannot inspect Debian package: {exc}")
        expected = version.replace("-", "~", 1)
        if actual != expected:
            parser.error(f"Debian version {actual!r} must match {expected!r}")
        print(f"Verified Debian version: {actual}")
    if args.image_version:
        image_version = version
        if tag is None and not args.candidate:
            revision = os.environ.get("GITHUB_SHA")
            if not revision:
                revision = subprocess.check_output(
                    ["git", "rev-parse", "HEAD"], cwd=ROOT, text=True
                ).strip()
            if not re.fullmatch(r"[0-9a-f]{40}", revision):
                parser.error("image metadata requires a full source SHA")
            image_version += "-dev+" + revision[:12]
        print(image_version)
    elif args.check:
        print(f"Kyorux OSS {version}")
        print(f"Git tag: v{version}")
        print("Package: kyorux-oss")
        print("CI Debian artifact: kyorux-oss-deb-amd64")
        print("Validation only")
    elif not args.check_deb:
        print(version)


if __name__ == "__main__":
    sys.exit(main())
