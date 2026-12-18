import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import check_endpoints  # noqa: E402


class CompareTest(unittest.TestCase):
    def test_param_names_normalized(self):
        unserved, undocumented = check_endpoints.compare(
            ["/services/{service_id_or_name}"], ["/services/{services}", "/services/:id"], []
        )
        self.assertEqual(unserved, [])
        self.assertEqual(undocumented, [])

    def test_unserved_fails(self):
        unserved, _ = check_endpoints.compare(["/nope", "/services"], ["/services"], [])
        self.assertEqual(unserved, ["/nope"])

    def test_expected_unserved_ignored(self):
        unserved, _ = check_endpoints.compare(["/cp/{level}"], [], ["/cp/{log_level}"])
        self.assertEqual(unserved, [])

    def test_undocumented_reported(self):
        _, undocumented = check_endpoints.compare(["/services"], ["/services", "/key-auths", "/acls/{acls}"], [])
        self.assertEqual(undocumented, ["/acls/{acls}", "/key-auths"])

    def test_generic_path_not_wildcard(self):
        unserved, undocumented = check_endpoints.compare(["/{endpoint}"], ["/services"], [])
        self.assertEqual(unserved, ["/{endpoint}"])
        self.assertEqual(undocumented, ["/services"])

    def test_trailing_slash(self):
        self.assertEqual(check_endpoints.normalize("/services/"), "/services")
        self.assertEqual(check_endpoints.normalize("/"), "/")



class MainTest(unittest.TestCase):
    def test_reads_endpoints_from_stdin(self):
        import io
        import json
        import tempfile
        from unittest import mock

        with tempfile.NamedTemporaryFile("w", suffix=".yaml", delete=False) as spec:
            spec.write("paths:\n  /services: {}\n")
        stdin = io.StringIO(json.dumps({"data": ["/services"]}))
        with mock.patch("sys.stdin", stdin), mock.patch("sys.stdout", io.StringIO()):
            self.assertEqual(check_endpoints.main([spec.name, "-"]), 0)


if __name__ == "__main__":
    unittest.main()
