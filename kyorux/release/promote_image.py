#!/usr/bin/env python3
"""Copy the reviewed OCI index bytes to a version tag without rebuilding."""
import base64
import hashlib
import json
import os
import re
import sys
from urllib.error import HTTPError
from urllib.request import Request, urlopen

from check_rehearsal import require

MEDIA = ", ".join(("application/vnd.oci.image.index.v1+json",
                   "application/vnd.docker.distribution.manifest.list.v2+json"))


ATTESTATION = "attestation-manifest"


def check_index(payload, digest, platforms):
    require("sha256:" + hashlib.sha256(payload).hexdigest() == digest, "index digest mismatch")
    manifests = json.loads(payload)["manifests"]
    actual, attestations = {}, []
    for item in manifests:
        annotations = item.get("annotations") or {}
        if annotations.get("vnd.docker.reference.type") == ATTESTATION:
            # Buildx provenance/SBOM entries (platform unknown/unknown): they
            # must describe one of the reviewed platform images, nothing else.
            attestations.append(annotations.get("vnd.docker.reference.digest"))
            continue
        platform = item["platform"]
        require(platform["os"] == "linux" and platform["architecture"] not in actual,
                "unexpected/duplicate platform")
        actual[platform["architecture"]] = item["digest"]
    require(actual == platforms, "index platform digests differ from reviewed evidence")
    require(all(ref in actual.values() for ref in attestations),
            "attestation refers to an image outside the reviewed platforms")


def main():
    repo = os.environ["GITHUB_REPOSITORY"].lower()
    image = os.environ["REVIEWED_IMAGE"]
    require(image.startswith(f"ghcr.io/{repo}@sha256:"), "unexpected registry")
    digest = image.split("@")[1]
    tag = os.environ["GITHUB_REF_NAME"]
    require(re.fullmatch(r"v\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?", tag), "invalid release tag")
    credentials = base64.b64encode(
        f"{os.environ['GITHUB_ACTOR']}:{os.environ['GH_TOKEN']}".encode()).decode()
    request = Request(f"https://ghcr.io/token?service=ghcr.io&scope=repository:{repo}:pull,push",
                      headers={"Authorization": f"Basic {credentials}"})
    with urlopen(request, timeout=60) as response:
        token = json.load(response)["token"]

    def request_manifest(ref, method="GET", data=None, media=None):
        headers = {"Authorization": f"Bearer {token}", "Accept": MEDIA}
        if media:
            headers["Content-Type"] = media
        return urlopen(Request(f"https://ghcr.io/v2/{repo}/manifests/{ref}",
                               headers=headers, data=data, method=method), timeout=60)

    with request_manifest(digest) as response:
        payload, media = response.read(), response.headers["Content-Type"]
    check_index(payload, digest, {a: os.environ[a.upper() + "_DIGEST"] for a in ("amd64", "arm64")})
    if "--promote" not in sys.argv:
        print(f"Verified index {digest}")
        return
    try:
        with request_manifest(tag[1:]) as response:
            require("sha256:" + hashlib.sha256(response.read()).hexdigest() == digest,
                    "release tag already points elsewhere; refusing overwrite")
    except HTTPError as exc:
        if exc.code != 404:
            raise
    with request_manifest(tag[1:], "PUT", payload, media) as response:
        require(response.headers["Docker-Content-Digest"] == digest, "promotion digest mismatch")
    with request_manifest(tag[1:]) as response:
        require("sha256:" + hashlib.sha256(response.read()).hexdigest() == digest,
                "published tag digest mismatch")
    print(f"Promoted {image} to {tag[1:]}")


if __name__ == "__main__":
    main()
