import copy
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import build_spec  # noqa: E402


class SourceTest(unittest.TestCase):
    def test_source_url(self):
        self.assertEqual(
            build_spec.source_url("abc"),
            "https://raw.githubusercontent.com/Kong/developer.konghq.com/abc/"
            "api-specs/gateway/admin-oss/3.9/openapi.yaml",
        )


OP = {"summary": "x", "responses": {"200": {"description": "OK"}}}


def base(paths=None, **extra):
    doc = {
        "openapi": "3.0.0",
        "info": {"title": "Kong Admin API", "version": "3.9.0", "license": {"name": "Apache 2.0"}},
        "paths": paths if paths is not None else {"/services": {"get": copy.deepcopy(OP)}},
    }
    doc.update(extra)
    return doc


def overlay(**extra):
    doc = {"info": {"title": "Kyorux Admin API", "version": "3.9.4", "description": "Kyorux, derived from Kong."}}
    doc.update(extra)
    return doc


class BuildTest(unittest.TestCase):
    def test_path_fix_renames(self):
        out = build_spec.build(
            base({"/services/{id}plugins": {"get": copy.deepcopy(OP)}}),
            overlay(path_fixes={"/services/{id}plugins": "/services/{id}/plugins"}),
        )
        self.assertEqual(list(out["paths"]), ["/services/{id}/plugins"])
        self.assertEqual(out["paths"]["/services/{id}/plugins"]["get"]["summary"], "x")

    def test_missing_fix_source_fails(self):
        with self.assertRaises(build_spec.BuildError):
            build_spec.build(base(), overlay(path_fixes={"/gone": "/new"}))

    def test_removes_wasm_paths_and_tags(self):
        paths = {p: {"get": copy.deepcopy(OP)} for p in
                 ["/filter-chains", "/routes/{r}/{filter_chain_id}", "/schemas/filters/{f}", "/services"]}
        out = build_spec.build(base(paths, tags=[{"name": "filter-chains"}, {"name": "Services"}]), overlay())
        self.assertEqual(list(out["paths"]), ["/services"])
        self.assertEqual(out["tags"], [{"name": "Services"}])

    def test_remove_pointer(self):
        out = build_spec.build(
            base({"/a": {"get": copy.deepcopy(OP)}, "/services": {"get": copy.deepcopy(OP)}}),
            overlay(remove=["/paths/~1a/get"]),
        )
        self.assertNotIn("/a", out["paths"])

    def test_new_mention_fails(self):
        doc = base({"/services": {"get": dict(OP, description="Enterprise only")}})
        with self.assertRaises(build_spec.BuildError) as ctx:
            build_spec.build(doc, overlay())
        self.assertIn("/paths/~1services/get/description", str(ctx.exception))

    def test_reviewed_mention_passes(self):
        doc = base({"/services": {"get": dict(OP, description="Enterprise only")}})
        reviewed = {"/paths/~1services/get/description": build_spec.text_hash("Enterprise only")}
        out = build_spec.build(doc, overlay(reviewed_mentions=reviewed))
        self.assertIn("/services", out["paths"])

    def test_changed_reviewed_text_fails(self):
        doc = base({"/services": {"get": dict(OP, description="Enterprise only, now with workspaces")}})
        reviewed = {"/paths/~1services/get/description": build_spec.text_hash("Enterprise only")}
        with self.assertRaises(build_spec.BuildError) as ctx:
            build_spec.build(doc, overlay(reviewed_mentions=reviewed))
        self.assertIn("/paths/~1services/get/description", str(ctx.exception))

    def test_add_paths(self):
        out = build_spec.build(base(), overlay(add_paths={"/plugins/enabled": {"get": copy.deepcopy(OP)}}))
        self.assertIn("/plugins/enabled", out["paths"])
        self.assertIn("401", out["paths"]["/plugins/enabled"]["get"]["responses"])

    def test_add_existing_path_fails(self):
        with self.assertRaises(build_spec.BuildError):
            build_spec.build(base(), overlay(add_paths={"/services": {"get": copy.deepcopy(OP)}}))

    def test_info(self):
        out = build_spec.build(base(), overlay(), source_commit="abc")
        info = out["info"]
        self.assertEqual(info["title"], "Kyorux Admin API")
        self.assertEqual(info["version"], "3.9.4")
        self.assertEqual(info["license"]["name"], "Apache 2.0")
        self.assertEqual(info["x-source"]["commit"], "abc")
        self.assertIn("Kong", info["description"])

    def test_does_not_mutate_input(self):
        doc = base({"/filter-chains": {"get": copy.deepcopy(OP)}, "/services": {"get": copy.deepcopy(OP)}})
        before = copy.deepcopy(doc)
        build_spec.build(doc, overlay())
        self.assertEqual(doc, before)


def all_ops(doc):
    for route, item in doc["paths"].items():
        for method in build_spec.METHODS:
            if method in item:
                yield route, method, item[method]


SECURITY_BASE = {
    "/services": {"get": copy.deepcopy(OP), "post": copy.deepcopy(OP)},
    "/config": {"get": copy.deepcopy(OP), "post": copy.deepcopy(OP)},
    "/plugins": {"get": dict(copy.deepcopy(OP), tags=["Plugins"]), "head": copy.deepcopy(OP)},
    "/own": {"get": dict(copy.deepcopy(OP), responses={"200": {"description": "OK"}, "401": {"description": "Kong's own"}})},
}


def security_overlay(**extra):
    return overlay(
        ro_forbidden=[{"path": "/config", "method": "get"}],
        redaction_tags=["Plugins"],
        components={"responses": {"HTTP401Error": {"description": "Unauthorized (Kyorux)"}}},
        **extra,
    )


class SecurityTest(unittest.TestCase):
    def setUp(self):
        self.out = build_spec.build(base(copy.deepcopy(SECURITY_BASE)), security_overlay())

    def test_security_schemes(self):
        schemes = self.out["components"]["securitySchemes"]
        self.assertEqual(schemes["KongAdminToken"], {"type": "apiKey", "in": "header", "name": "Kong-Admin-Token"})
        self.assertEqual(schemes["BearerToken"], {"type": "http", "scheme": "bearer"})
        self.assertEqual(self.out["security"], [{}, {"KongAdminToken": []}, {"BearerToken": []}])

    def test_401_on_every_operation(self):
        for route, method, op in all_ops(self.out):
            if route == "/own":
                continue
            self.assertEqual(op["responses"]["401"], {"$ref": "#/components/responses/HTTP401Error"}, (route, method))
        self.assertEqual(self.out["components"]["responses"]["HTTP401Error"]["description"], "Unauthorized (Kyorux)")

    def test_403_on_writes_only(self):
        forbidden = {"$ref": "#/components/responses/KyoruxForbidden"}
        for route, method, op in all_ops(self.out):
            expected = method in ("post", "put", "patch", "delete") or (route, method) == ("/config", "get")
            self.assertEqual(op["responses"].get("403") == forbidden, expected, (route, method))
        self.assertIn("KyoruxForbidden", self.out["components"]["responses"])

    def test_existing_401_kept(self):
        self.assertEqual(self.out["paths"]["/own"]["get"]["responses"]["401"], {"description": "Kong's own"})

    def test_redaction_note(self):
        op = self.out["paths"]["/plugins"]["get"]
        self.assertIs(op["x-kyorux-read-only-redaction"], True)
        self.assertIn('"<redacted>"', op["description"])
        self.assertNotIn("x-kyorux-read-only-redaction", self.out["paths"]["/services"]["get"])

    def test_descriptions_override(self):
        out = build_spec.build(base(), overlay(descriptions={"/paths/~1services/get/summary": "List services"}))
        self.assertEqual(out["paths"]["/services"]["get"]["summary"], "List services")
        with self.assertRaises(build_spec.BuildError):
            build_spec.build(base(), overlay(descriptions={"/paths/~1nope/get/summary": "x"}))


class OutputTest(unittest.TestCase):
    def test_render_stable(self):
        spec = build_spec.build(base(), overlay())
        first = build_spec.render(spec)
        self.assertEqual(first, build_spec.render(copy.deepcopy(spec)))
        self.assertTrue(first.startswith("# Generated by tools/api/build_spec.py"))

    def test_check_detects_stale(self):
        import yaml

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            for rel, doc in ((build_spec.BASE_PATH, base()), (build_spec.OVERLAY_PATH, overlay())):
                (root / rel).parent.mkdir(parents=True, exist_ok=True)
                (root / rel).write_text(yaml.safe_dump(doc))
            (root / build_spec.SOURCE_MD).write_text("- Commit: `abc`\n")
            (root / build_spec.OUTPUT_PATH).write_text("stale\n")
            self.assertEqual(build_spec.main(["--check"], root=root), 1)
            self.assertEqual(build_spec.main([], root=root), 0)
            self.assertEqual(build_spec.main(["--check"], root=root), 0)


class RealOverlayTest(unittest.TestCase):
    """Checks on the real generated spec against Kyorux's behavior."""

    @classmethod
    def setUpClass(cls):
        import yaml

        cls.spec = yaml.safe_load(build_spec.build_from_files().split("\n", 1)[1])

    def test_401_schema_matches_body(self):
        response = self.spec["components"]["responses"]["HTTP401Error"]
        schema = response["content"]["application/json"]["schema"]
        self.assertNotIn("$ref", schema)
        self.assertEqual(schema.get("required", []), ["message"])
        self.assertEqual(set(schema["properties"]), {"message"})

    def test_target_health_toggles_work_in_db_less(self):
        for route, item in self.spec["paths"].items():
            if route.endswith(("/healthy", "/unhealthy")):
                op = item["put"]
                self.assertNotIn("not available in DB-less", op["description"].lower(), route)
                self.assertIn("400", op["responses"], route)


if __name__ == "__main__":
    unittest.main()
