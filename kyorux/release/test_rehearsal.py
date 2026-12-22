"""Contract tests: synthetic evidence never qualifies as actual release evidence."""
import base64
from contextlib import redirect_stdout
import copy
import hashlib
import itertools
import json
import io
import os
from pathlib import Path
from tempfile import TemporaryDirectory
from urllib.error import HTTPError
import unittest
from unittest.mock import patch

import check_rehearsal as gate
import promote_image
from promote_image import check_index

REPO = "kyoruxhq/kyorux-gateway"
CANDIDATE = "a" * 40
HEAD = "b" * 40
MERGE = "c" * 40
D = "sha256:" + "d" * 64
E = "sha256:" + "e" * 64
PAYLOAD = b"Synthetic test report/log, not release evidence."
MERGER = "aitormendivil"
WAIVER = {"approved_by": MERGER, "reason": "Second maintainer unavailable", "date": "2026-11-23"}


def fixture():
    data = {"schema": 1, "candidate_sha": CANDIDATE, "review_pr": 999,
            "image": f"ghcr.io/{REPO}@{D}", "platforms": {"amd64": D, "arm64": E},
            "files": {"evidence/report.md": hashlib.sha256(PAYLOAD).hexdigest()}, "runs": []}
    for series, mode, arch in itertools.product(("3.8", "3.9"), ("postgres", "dbless"), ("amd64", "arm64")):
        source = f"kong:{series}.0@{D}"
        data["runs"].append({"source_series": series, "source_patch": series + ".0",
                            "mode": mode, "arch": arch, "source_image": source,
                            "recovery_image": source, "target_digest": data["platforms"][arch],
                            "execution": "native", "delivery": "deck-sync" if mode == "postgres" else "declarative-file",
                            "scenarios": dict.fromkeys(gate.COMMON | (gate.POSTGRES if mode == "postgres" else gate.DBLESS), "pass"),
                            "passed": 100, "failed": 0, "report": "evidence/report.md", "log": "evidence/report.md",
                            "environment": "synthetic", "commands": "synthetic",
                            "restrictions": "synthetic", "harness_sha": HEAD})
    return data


class EvidenceTests(unittest.TestCase):
    def test_valid_complete_contract(self):
        data = fixture()
        self.assertEqual(gate.validate(data, CANDIDATE, REPO, lambda p: PAYLOAD), data["image"])

    def test_invalid_contracts_block(self):
        mutations = [
            lambda d: d.update(candidate_sha=HEAD),
            lambda d: d.update(schema=2),
            lambda d: d.update(image="ghcr.io/other/image@" + D),
            lambda d: d["runs"].pop(),
            lambda d: d["runs"].append(copy.deepcopy(d["runs"][0])),
            lambda d: d["runs"][0].update(failed=1),
            lambda d: d["runs"][0].update(passed=True),
            lambda d: d["runs"][0].update(delivery="admin-api"),
            lambda d: d["runs"][1].update(execution="emulated"),
            lambda d: d["runs"][0].update(target_digest=E),
            lambda d: d["runs"][0].update(source_image="kong:3.8"),
            lambda d: d["runs"][0].update(recovery_image="kong:3.9"),
            lambda d: d["runs"][0]["scenarios"].update(recovery="pending"),
            lambda d: d["runs"][0]["scenarios"].pop("baseline"),
            lambda d: d["runs"][0].update(log="unbound.log"),
            lambda d: d["runs"][0].update(commands=""),
            lambda d: d.update(files={}),
        ]
        for mutate in mutations:
            data = fixture()
            mutate(data)
            with self.subTest(mutation=mutate), self.assertRaises((ValueError, KeyError)):
                gate.validate(data, CANDIDATE, REPO, lambda p: PAYLOAD)

    def test_changed_or_empty_files_block(self):
        for payload in (b"changed", b""):
            with self.assertRaises(ValueError):
                gate.validate(fixture(), CANDIDATE, REPO, lambda p: payload)

    def run_gate(self, *, review=None, pr_change=None, changed=False, missing=False,
                 large=False, raw_payload=None, data_change=None, permission="admin",
                 file_pages=None):
        data = fixture()
        if data_change:
            data.update(data_change)
        pr = {"merged_at": "2026-11-23", "base": {"ref": "main", "repo": {"full_name": REPO}},
              "head": {"sha": HEAD, "repo": {"full_name": REPO}}, "merge_commit_sha": MERGE,
              "user": {"login": MERGER}, "merged_by": {"login": MERGER}}
        if pr_change:
            pr.update(pr_change)
        reviews = [{"user": {"login": "alvarorc959"}, "state": "APPROVED", "commit_id": HEAD, "id": 1}] if review is None else review

        def api(path):
            if "/files?" in path:
                pages = file_pages if file_pages is not None else [[
                    {"filename": f"docs/release-evidence/{CANDIDATE}.json", "status": "added"}
                ]]
                page = int(path.rsplit("=", 1)[1])
                return pages[page - 1] if page <= len(pages) else []
            if "/reviews?" in path:
                return reviews
            if "/contents/" in path:
                if missing:
                    raise ValueError("404")
                payload = json.dumps(data).encode() if CANDIDATE + ".json" in path else PAYLOAD
                if changed and "ref=" + HEAD in path:
                    payload += b" "
                if large and CANDIDATE + ".json" not in path:
                    # over 1 MB the contents API returns metadata only
                    raw_files[path] = payload if raw_payload is None else raw_payload
                    return {"type": "file", "encoding": "none", "content": "", "size": len(payload)}
                return {"type": "file", "encoding": "base64", "size": len(payload),
                        "content": base64.b64encode(payload).decode()}
            if path == f"repos/{REPO}/collaborators/{MERGER}/permission":
                self.assertIn("review_waiver", data)
                return {"permission": permission}
            self.assertEqual(path, f"repos/{REPO}/pulls/999")
            return pr
        raw_files = {}
        with patch.object(gate, "api", side_effect=api), \
                patch.object(gate, "raw", side_effect=lambda path: raw_files[path]):
            return gate.gate(REPO, CANDIDATE)

    def test_real_review_boundary_valid(self):
        self.assertEqual(self.run_gate()["candidate_sha"], CANDIDATE)

    def test_manifest_must_be_changed_by_evidence_pr(self):
        manifest = f"docs/release-evidence/{CANDIDATE}.json"
        for files in ([], [{"filename": "README.md", "status": "modified"}],
                      [{"filename": manifest, "status": "renamed"}]):
            for data_change in (None, {"review_waiver": WAIVER}):
                with self.subTest(files=files, waiver=data_change), self.assertRaisesRegex(
                        ValueError, "evidence PR must add or modify the manifest"):
                    self.run_gate(file_pages=[files], data_change=data_change)

    def test_manifest_change_on_later_files_page(self):
        files = [{"filename": f"evidence/{i}.log", "status": "added"} for i in range(100)]
        pages = [files, [{"filename": f"docs/release-evidence/{CANDIDATE}.json",
                          "status": "modified"}]]
        self.assertEqual(self.run_gate(file_pages=pages)["candidate_sha"], CANDIDATE)

    def test_admin_merger_can_waive_review(self):
        data = self.run_gate(review=[], data_change={"review_waiver": WAIVER})
        self.assertEqual(data["review_waiver"], WAIVER)

    def test_non_admin_cannot_waive_review(self):
        with self.assertRaisesRegex(ValueError, "must be a repository admin"):
            self.run_gate(review=[], data_change={"review_waiver": WAIVER}, permission="write")

    def test_waiver_approver_must_be_the_merger(self):
        with self.assertRaisesRegex(ValueError, "must have merged the evidence PR"):
            self.run_gate(review=[], data_change={"review_waiver": WAIVER},
                          pr_change={"merged_by": {"login": "alvarorc959"}})

    def test_waiver_requires_nonempty_reason(self):
        for reason in ("", " \t\n"):
            with self.subTest(reason=reason), self.assertRaisesRegex(ValueError, "waiver reason required"):
                self.run_gate(review=[], data_change={"review_waiver": dict(WAIVER, reason=reason)})

    def test_waiver_cannot_override_a_platform_digest_mismatch(self):
        with self.assertRaisesRegex(ValueError, "wrong target platform"):
            self.run_gate(review=[], data_change={"review_waiver": WAIVER, "platforms": {"amd64": E, "arm64": D}})

    def test_waiver_requires_a_valid_date_even_with_approval(self):
        for waiver in (None, dict(WAIVER, date="20261123"), dict(WAIVER, date="2026-02-29")):
            with self.subTest(waiver=waiver), self.assertRaises(ValueError):
                self.run_gate(data_change={"review_waiver": waiver})

    def test_waiver_cannot_override_merge_or_changes_requested(self):
        reviews = [{"user": {"login": "alvarorc959"}, "state": "CHANGES_REQUESTED", "commit_id": HEAD, "id": 1}]
        for kwargs, message in (({"pr_change": {"merged_at": None}}, "merged same-repository PR required"),
                                ({"review": reviews}, "maintainer requested changes")):
            with self.subTest(kwargs=kwargs), self.assertRaisesRegex(ValueError, message):
                self.run_gate(data_change={"review_waiver": WAIVER}, **kwargs)

    def test_waiver_is_reported_and_recorded(self):
        data = dict(fixture(), review_waiver=dict(WAIVER, reason="Unavailable\n100% confirmed"))
        with TemporaryDirectory() as tmp, redirect_stdout(io.StringIO()) as log:
            summary = Path(tmp) / "summary.md"
            record = Path(tmp) / "release-check-logs" / "release-review-waiver.json"
            with patch.dict(os.environ, GITHUB_STEP_SUMMARY=str(summary), GITHUB_REF_NAME="v1.0.1"):
                gate.record_waiver(data, "synthetic-hash", record)
            warning = f"Release review waived by {MERGER}: Unavailable 100% confirmed"
            self.assertEqual(log.getvalue(), "::warning::" + warning.replace("%", "%25") + "\n")
            self.assertEqual(summary.read_text(encoding="utf-8").strip(), warning)
            self.assertEqual(json.loads(record.read_text(encoding="utf-8")), {
                "tag": "v1.0.1", "candidate_sha": CANDIDATE, "evidence_sha256": "synthetic-hash",
                "review_pr": 999, "review_waiver": data["review_waiver"],
                "image": data["image"], "platforms": data["platforms"],
            })

    def test_missing_unreviewed_stale_or_dismissed_blocks(self):
        for kwargs in ({"missing": True}, {"changed": True}, {"review": []},
                       {"pr_change": {"merged_at": None}},
                       *({"review": [{"user": {"login": who}, "state": state,
                                      "commit_id": commit, "id": 1}]}
                         for who, state, commit in (("aitormendivil", "APPROVED", HEAD),
                                                    ("outsider", "APPROVED", HEAD),
                                                    ("alvarorc959", "APPROVED", CANDIDATE),
                                                    ("alvarorc959", "DISMISSED", HEAD),
                                                    ("alvarorc959", "CHANGES_REQUESTED", HEAD)))):
            with self.subTest(kwargs=kwargs), self.assertRaises(ValueError):
                self.run_gate(**kwargs)

    def test_large_evidence_is_read_raw(self):
        self.assertEqual(self.run_gate(large=True)["candidate_sha"], CANDIDATE)

    def test_large_evidence_size_mismatch_blocks(self):
        with self.assertRaises(ValueError):
            self.run_gate(large=True, raw_payload=PAYLOAD + b"truncated?")

    def test_later_changes_requested_blocks(self):
        reviews = [{"user": {"login": "alvarorc959"}, "state": state, "commit_id": HEAD, "id": i}
                   for i, state in enumerate(("APPROVED", "CHANGES_REQUESTED"))]
        with self.assertRaises(ValueError):
            self.run_gate(review=reviews)

    def test_registry_index_binding(self):
        payload = json.dumps({"manifests": [{"platform": {"os": "linux", "architecture": a}, "digest": d}
                                          for a, d in (("amd64", D), ("arm64", E))]}).encode()
        digest = "sha256:" + hashlib.sha256(payload).hexdigest()
        check_index(payload, digest, {"amd64": D, "arm64": E})
        for expected_digest, platforms in ((D, {"amd64": D, "arm64": E}),
                                           (digest, {"amd64": E, "arm64": D})):
            with self.assertRaises(ValueError):
                check_index(payload, expected_digest, platforms)


    def test_buildx_attestations_are_accepted_only_for_reviewed_images(self):
        def index(extra):
            manifests = [{"platform": {"os": "linux", "architecture": a}, "digest": d}
                         for a, d in (("amd64", D), ("arm64", E))] + extra
            payload = json.dumps({"manifests": manifests}).encode()
            return payload, "sha256:" + hashlib.sha256(payload).hexdigest()

        def attestation(ref):
            return {"platform": {"os": "unknown", "architecture": "unknown"},
                    "digest": "sha256:" + "f" * 64,
                    "annotations": {"vnd.docker.reference.type": "attestation-manifest",
                                    "vnd.docker.reference.digest": ref}}

        payload, digest = index([attestation(D), attestation(E)])
        check_index(payload, digest, {"amd64": D, "arm64": E})
        for extra in ([attestation("sha256:" + "0" * 64)],
                      [{"platform": {"os": "unknown", "architecture": "unknown"},
                        "digest": "sha256:" + "f" * 64}]):
            payload, digest = index(extra)
            with self.subTest(extra=extra), self.assertRaises((ValueError, KeyError)):
                check_index(payload, digest, {"amd64": D, "arm64": E})


class PromotionTests(unittest.TestCase):
    def exercise(self, promote=False, existing=None):
        payload = json.dumps({"manifests": [
            {"platform": {"os": "linux", "architecture": a}, "digest": d}
            for a, d in (("amd64", D), ("arm64", E))]}).encode()
        digest = "sha256:" + hashlib.sha256(payload).hexdigest()
        env = {"GITHUB_REPOSITORY": REPO, "REVIEWED_IMAGE": f"ghcr.io/{REPO}@{digest}",
               "GITHUB_REF_NAME": "v1.0.0-rc.1", "GITHUB_ACTOR": "synthetic",
               "GH_TOKEN": "synthetic", "AMD64_DIGEST": D, "ARM64_DIGEST": E}
        writes = []
        def response(body, headers=None):
            result = io.BytesIO(body)
            result.headers = headers or {}
            return result
        def registry(request, timeout):
            if "/token?" in request.full_url:
                return response(b'{"token": "synthetic"}')
            if request.get_method() == "PUT":
                writes.append(request.data)
                return response(b"", {"Docker-Content-Digest": digest})
            if request.full_url.endswith(digest):
                return response(payload, {"Content-Type": "application/vnd.oci.image.index.v1+json"})
            if writes or existing == "same":
                return response(payload)
            if existing == "different":
                return response(b"another index")
            raise HTTPError(request.full_url, 404, "absent", {}, None)
        with patch.dict(os.environ, env), patch.object(promote_image, "urlopen", side_effect=registry), \
                patch.object(promote_image.sys, "argv", ["promote_image.py"] + (["--promote"] if promote else [])):
            promote_image.main()
        return payload, writes

    def test_validation_has_no_registry_writes(self):
        self.assertEqual(self.exercise()[1], [])

    def test_valid_promotion_preserves_exact_bytes(self):
        payload, writes = self.exercise(promote=True)
        self.assertEqual(writes, [payload])

    def test_retry_same_digest_works(self):
        self.assertEqual(len(self.exercise(promote=True, existing="same")[1]), 1)

    def test_overwrite_different_release_is_blocked(self):
        with self.assertRaises(ValueError):
            self.exercise(promote=True, existing="different")


if __name__ == "__main__":
    unittest.main()
