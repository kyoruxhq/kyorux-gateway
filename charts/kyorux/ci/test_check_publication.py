import hashlib
import io
from pathlib import Path
import tarfile
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch
from urllib.error import HTTPError, URLError

from check_publication import CHART, GATEWAY, check_publication, manifest


VERSION = "1.0.1"
IMAGE_INDEX = b'{"schemaVersion": 2, "manifests": [{"platform": {"architecture": "amd64"}}]}'
CHART_MANIFEST = b'{"schemaVersion": 2, "layers": []}'
DIGEST = "sha256:" + hashlib.sha256(CHART_MANIFEST).hexdigest()


def write_chart(path, data, mtime):
    with tarfile.open(path, "w:gz") as archive:
        member = tarfile.TarInfo("kyorux/values.yaml")
        member.size = len(data)
        member.mtime = mtime
        archive.addfile(member, io.BytesIO(data))


class PublicationTests(unittest.TestCase):
    @patch("check_publication.urlopen")
    def test_only_registry_missing_manifest_allows_first_publish(self, urlopen):
        response_body = b'{"errors": [{"code": "MANIFEST_UNKNOWN"}]}'
        for error, missing in (
            (HTTPError("https://ghcr.io", 404, "not found", {}, io.BytesIO(response_body)), True),
            (HTTPError("https://ghcr.io", 404, "not found", {}, io.BytesIO(b"unexpected response")), False),
            (HTTPError("https://ghcr.io", 403, "forbidden", {}, io.BytesIO()), False),
            (HTTPError("https://ghcr.io", 503, "unavailable", {}, io.BytesIO()), False),
            (URLError("registry unreachable"), False),
        ):
            with self.subTest(error=error):
                urlopen.side_effect = [io.BytesIO(b'{"token": "test-token"}'), error]
                if missing:
                    self.assertIsNone(manifest(CHART, VERSION, "Basic test"))
                else:
                    with self.assertRaises((HTTPError, URLError, ValueError)):
                        manifest(CHART, VERSION, "Basic test")

    @patch("check_publication.manifest", return_value=None)
    def test_missing_gateway_blocks_chart_lookup(self, lookup):
        with self.assertRaisesRegex(ValueError, "before publishing the chart"):
            check_publication(VERSION, Path("local.tgz"), "Basic test")
        lookup.assert_called_once_with(GATEWAY, VERSION)

    @patch("check_publication.manifest", side_effect=[IMAGE_INDEX, None])
    def test_new_chart_may_be_published(self, lookup):
        self.assertEqual(check_publication(VERSION, Path("local.tgz"), "Basic test"), "")
        lookup.assert_called_with(CHART, VERSION, "Basic test")

    @patch("check_publication.manifest")
    @patch("check_publication.subprocess.check_output")
    def test_existing_chart_must_match(self, pull, lookup):
        with TemporaryDirectory() as directory:
            local = Path(directory) / "kyorux-1.0.1.tgz"
            write_chart(local, b"example: original\n", 1)
            for content, digest, failure in (
                (b"example: original\n", DIGEST, None),
                (b"example: changed\n", DIGEST, "different content"),
                (b"example: original\n", "sha256:" + "0" * 64, "changed during verification"),
            ):
                with self.subTest(content=content, digest=digest):
                    lookup.side_effect = [IMAGE_INDEX, CHART_MANIFEST]

                    def download(command, **_kwargs):
                        write_chart(Path(command[-1]) / local.name, content, 2)
                        return f"Digest: {digest}\n"

                    pull.side_effect = download
                    if failure:
                        with self.assertRaisesRegex(ValueError, failure):
                            check_publication(VERSION, local, "Basic test")
                    else:
                        self.assertEqual(check_publication(VERSION, local, "Basic test"), DIGEST)


if __name__ == "__main__":
    unittest.main()
