#!/usr/bin/env python3
"""Fail-closed review and evidence validation for immutable release promotion."""
import base64
from datetime import date
import hashlib
import itertools
import json
import os
from pathlib import Path, PurePosixPath
import re
import subprocess
import sys

MAINTAINERS = {"aitormendivil", "alvarorc959"}
SHA = re.compile(r"[0-9a-f]{40}")
DIGEST = re.compile(r"sha256:[0-9a-f]{64}")
COMMON = {"baseline", "configuration", "proxy", "valid-invalid-credentials",
          "upstream-tls", "recovery", "change-reconciliation"}
POSTGRES = {"migrations-up", "blue-green", "migrations-finish", "deck-sync",
            "backup-restore", "post-backup-revocation", "credential-encryption"}
DBLESS = {"declarative-load", "declarative-update", "restart-persistence",
          "previous-image-config"}


def require(condition, message):
    if not condition:
        raise ValueError(message)


def api(path):
    return json.loads(subprocess.check_output(["gh", "api", path], text=True))


def raw(path):
    # The contents API only inlines base64 content up to 1 MB; the raw media
    # type returns the file bytes up to 100 MB (rehearsal logs exceed 1 MB).
    return subprocess.check_output(
        ["gh", "api", "-H", "Accept: application/vnd.github.raw", path])


def content(repo, path, ref):
    p = PurePosixPath(path)
    require(str(p) == path and not p.is_absolute() and ".." not in p.parts,
            "unsafe evidence path")
    require(re.fullmatch(r"[A-Za-z0-9_./-]+", path), "invalid evidence path")
    endpoint = f"repos/{repo}/contents/{path}?ref={ref}"
    obj = api(endpoint)
    require(isinstance(obj, dict) and obj.get("type") == "file",
            "evidence must be a committed file")
    if obj.get("encoding") == "base64" and obj.get("content"):
        payload = base64.b64decode(obj["content"], validate=False)
    else:
        payload = raw(endpoint)
    require(len(payload) == obj.get("size"), "evidence size differs from the committed file")
    return payload


def validate(data, candidate, repo, read):
    require(data["schema"] == 1 and data["candidate_sha"] == candidate,
            "candidate/schema mismatch")
    image = data["image"]
    prefix = f"ghcr.io/{repo.lower()}@"
    require(image.startswith(prefix) and DIGEST.fullmatch(image[len(prefix):]),
            "candidate must pin this repository's image index")
    platforms = data["platforms"]
    require(set(platforms) == {"amd64", "arm64"}, "both platform digests required")
    for digest in platforms.values():
        require(DIGEST.fullmatch(digest), "invalid platform digest")
    files = data["files"]
    require(files and isinstance(files, dict), "reports/logs required")
    for path, checksum in files.items():
        payload = read(path)
        require(payload and hashlib.sha256(payload).hexdigest() == checksum,
                f"missing/modified evidence: {path}")
    expected = set(itertools.product(("3.8", "3.9"), ("postgres", "dbless"),
                                     ("amd64", "arm64")))
    actual = set()
    for row in data["runs"]:
        key = (row["source_series"], row["mode"], row["arch"])
        require(key in expected and key not in actual, "unknown/duplicate matrix row")
        actual.add(key)
        series, mode, arch = key
        require(re.fullmatch(re.escape(series) + r"\.\d+", row["source_patch"]),
                "exact source patch required")
        require(re.fullmatch(r"[^\s@]+@sha256:[0-9a-f]{64}", row["source_image"]),
                "source digest required")
        require(row["recovery_image"] == row["source_image"], "recovery source mismatch")
        require(row["target_digest"] == platforms[arch], "wrong target platform")
        require(row["execution"] in {"native", "emulated"}, "execution type required")
        require(arch != "arm64" or row["execution"] == "native", "ARM64 must be native")
        require(row["delivery"] == ("deck-sync" if mode == "postgres" else "declarative-file"),
                "unsupported configuration delivery")
        required = COMMON | (POSTGRES if mode == "postgres" else DBLESS)
        require(set(row["scenarios"]) == required and
                all(v == "pass" for v in row["scenarios"].values()),
                "missing, pending or failed scenario")
        require(type(row["passed"]) is int and row["passed"] > 0 and
                type(row["failed"]) is int and row["failed"] == 0, "invalid result")
        for field in ("report", "log"):
            require(row[field] in files, "report/log must be checksum-bound")
        for field in ("environment", "commands", "restrictions", "harness_sha"):
            require(isinstance(row[field], str) and row[field].strip(), f"missing {field}")
        require(SHA.fullmatch(row["harness_sha"]), "exact harness commit required")
    require(actual == expected, "incomplete eight-row matrix")
    return image


def validate_waiver(waiver, repo, pr):
    require(isinstance(waiver, dict), "review waiver must be an object")
    login, reason, waiver_date = (waiver.get(key) for key in ("approved_by", "reason", "date"))
    require(isinstance(login, str) and login and login == (pr.get("merged_by") or {}).get("login"),
            "review waiver approver must have merged the evidence PR")
    require(isinstance(reason, str) and reason.strip(), "review waiver reason required")
    require(isinstance(waiver_date, str) and re.fullmatch(r"[0-9]{4}-[0-9]{2}-[0-9]{2}", waiver_date),
            "review waiver date must be YYYY-MM-DD")
    date.fromisoformat(waiver_date)
    permission = api(f"repos/{repo}/collaborators/{login}/permission")
    require(permission.get("permission") == "admin", "review waiver approver must be a repository admin")


def gate(repo, candidate):
    require(SHA.fullmatch(candidate), "exact candidate SHA required")
    path = f"docs/release-evidence/{candidate}.json"
    current = content(repo, path, "main")
    data = json.loads(current)
    number = data["review_pr"]
    require(type(number) is int and number > 0, "review PR required")
    pr = api(f"repos/{repo}/pulls/{number}")
    require(pr["merged_at"] and pr["base"]["ref"] == "main" and
            pr["base"]["repo"]["full_name"] == repo and
            pr["head"]["repo"]["full_name"] == repo, "merged same-repository PR required")
    head, merge = pr["head"]["sha"], pr["merge_commit_sha"]
    require(current == content(repo, path, head) == content(repo, path, merge),
            "main evidence differs from reviewed evidence")
    page = 1
    while True:
        files = api(f"repos/{repo}/pulls/{number}/files?per_page=100&page={page}")
        if any(f["filename"] == path and f["status"] in {"added", "modified"} for f in files):
            break
        require(len(files) == 100, "evidence PR must add or modify the manifest")
        page += 1
    latest = {}
    page = 1
    while True:
        reviews = api(f"repos/{repo}/pulls/{number}/reviews?per_page=100&page={page}")
        for review in reviews:
            if review["state"] != "COMMENTED":
                latest[review["user"]["login"]] = review
        if len(reviews) < 100:
            break
        page += 1
    approvals = [r for login, r in latest.items() if login in MAINTAINERS and
                 login != pr["user"]["login"] and r["state"] == "APPROVED" and
                 r["commit_id"] == head]
    waived = "review_waiver" in data
    if waived:
        validate_waiver(data["review_waiver"], repo, pr)
    else:
        require(approvals, "other maintainer must approve final evidence PR head")
    require(not any(r["state"] == "CHANGES_REQUESTED" for login, r in latest.items()
                    if login in MAINTAINERS), "maintainer requested changes")
    image = validate(data, candidate, repo, lambda p: content(repo, p, merge))
    if waived:
        print(f"Evidence PR #{number} head {head}; admin review waiver")
    else:
        print(f"Reviewed evidence PR #{number} head {head}; review {approvals[0]['id']}")
    print(f"Candidate {candidate}; promote {image}")
    return data


def record_waiver(data, evidence_hash, path):
    waiver = data["review_waiver"]
    reason = " ".join(waiver["reason"].splitlines()).strip()
    warning = f"Release review waived by {waiver['approved_by']}: {reason}"
    print("::warning::" + warning.replace("%", "%25"))
    with open(os.environ["GITHUB_STEP_SUMMARY"], "a", encoding="utf-8") as summary:
        summary.write(f"\n    {warning}\n\n")

    record = {key: data[key] for key in ("candidate_sha", "image", "platforms", "review_pr", "review_waiver")}
    record.update(tag=os.environ["GITHUB_REF_NAME"], evidence_sha256=evidence_hash)
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(record, indent=2) + "\n", encoding="utf-8")


if __name__ == "__main__":
    try:
        result = gate(os.environ["GITHUB_REPOSITORY"], os.environ["GITHUB_SHA"])
        evidence_hash = hashlib.sha256(json.dumps(result, sort_keys=True).encode()).hexdigest()
        require(not os.environ.get("EXPECTED_EVIDENCE") or
                os.environ["EXPECTED_EVIDENCE"] == evidence_hash, "evidence changed during publication")
        if "review_waiver" in result and os.environ.get("RELEASE_WAIVER_RECORD"):
            record_waiver(result, evidence_hash, Path(os.environ["RELEASE_WAIVER_RECORD"]))
        with open(os.environ["GITHUB_OUTPUT"], "a", encoding="utf-8") as out:
            out.write(f"evidence_sha256={evidence_hash}\n")
            out.write(f"image={result['image']}\n")
            for architecture, value in result["platforms"].items():
                out.write(f"{architecture}={value}\n")
    except (ValueError, KeyError, TypeError, OSError, subprocess.CalledProcessError) as exc:
        sys.exit(f"Release blocked: {exc}")
