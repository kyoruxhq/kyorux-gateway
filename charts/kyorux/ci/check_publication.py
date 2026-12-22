#!/usr/bin/env python3
"""Check release artifacts before uploading a chart or signing its digest."""

import base64
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import tarfile
from tempfile import TemporaryDirectory
from urllib.error import HTTPError
from urllib.parse import urlencode
from urllib.request import Request, urlopen


REGISTRY = "https://ghcr.io"
CHART = "kyoruxhq/charts/kyorux"
GATEWAY = "kyoruxhq/kyorux-gateway"
MANIFEST_TYPES = ", ".join((
    "application/vnd.oci.image.manifest.v1+json",
    "application/vnd.oci.image.index.v1+json",
    "application/vnd.docker.distribution.manifest.v2+json",
    "application/vnd.docker.distribution.manifest.list.v2+json",
))


def manifest(repository, version, authorization=None):
    actions = "pull,push" if authorization else "pull"
    query = urlencode({"service": "ghcr.io", "scope": f"repository:{repository}:{actions}"})
    headers = {"Authorization": authorization} if authorization else {}
    with urlopen(Request(f"{REGISTRY}/token?{query}", headers=headers), timeout=30) as response:
        token = json.load(response)["token"]
    request = Request(f"{REGISTRY}/v2/{repository}/manifests/{version}", headers={
        "Authorization": f"Bearer {token}",
        "Accept": MANIFEST_TYPES,
    })
    try:
        with urlopen(request, timeout=30) as response:
            return response.read()
    except HTTPError as exc:
        with exc:
            if exc.code == 404:
                errors = json.load(exc)["errors"]
                if errors and all(error["code"] in ("MANIFEST_UNKNOWN", "NAME_UNKNOWN") for error in errors):
                    return None
        raise


def chart_contents(path):
    # Helm timestamps archive entries on each package run.
    contents = {}
    with tarfile.open(path, "r:gz") as archive:
        for member in archive:
            if not member.isfile() or member.name in contents:
                raise ValueError(f"Unexpected chart archive entry: {member.name!r}")
            with archive.extractfile(member) as entry:
                contents[member.name] = (member.mode, hashlib.sha256(entry.read()).digest())
    return contents


def check_publication(version, package, authorization):
    # Use anonymous pull access because consumers need to pull the release image.
    image = manifest(GATEWAY, version)
    if image is None:
        raise ValueError(f"Publish ghcr.io/{GATEWAY}:{version} before publishing the chart")
    image_metadata = json.loads(image)
    if image_metadata.get("schemaVersion") != 2 or not image_metadata.get("manifests"):
        raise ValueError(f"ghcr.io/{GATEWAY}:{version} is missing the release image index")

    chart = manifest(CHART, version, authorization)
    if chart is None:
        return ""
    digest = "sha256:" + hashlib.sha256(chart).hexdigest()
    with TemporaryDirectory() as directory:
        result = subprocess.check_output([
            "helm", "pull", f"oci://ghcr.io/{CHART}", "--version", version,
            "--destination", directory,
        ], stderr=subprocess.STDOUT, text=True)
        if f"Digest: {digest}" not in result.splitlines():
            raise ValueError(f"Chart {version} changed during verification")
        if chart_contents(package) != chart_contents(Path(directory) / package.name):
            raise ValueError(f"Chart {version} already exists with different content")
    return digest


def main():
    version, package = sys.argv[1:]
    credentials = f"{os.environ['GITHUB_ACTOR']}:{os.environ['GITHUB_TOKEN']}"
    authorization = "Basic " + base64.b64encode(credentials.encode()).decode()
    try:
        print(check_publication(version, Path(package), authorization))
    except (OSError, ValueError, tarfile.TarError, subprocess.CalledProcessError) as exc:
        sys.exit(f"Chart publication check failed: {exc}")


if __name__ == "__main__":
    main()
