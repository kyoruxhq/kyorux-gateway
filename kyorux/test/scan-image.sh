#!/usr/bin/env bash
# Apply the same Trivy gate to a loaded image in CI and local release checks.
set -euo pipefail

image="${1:?usage: $0 <local-image>}"
trivy=aquasec/trivy:0.76.2@sha256:8f6bb947dbc528902e11f2f5be52f7b519f6a39d5d148f41166f2040499768fb
docker run --rm -v /var/run/docker.sock:/var/run/docker.sock "$trivy" image \
  --image-src docker --scanners vuln --severity CRITICAL,HIGH --ignore-unfixed --exit-code 1 "$image"
