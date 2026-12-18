#!/usr/bin/env python3
"""Build docs/api/kyorux-admin-api.yaml from Kong's Admin API OSS spec and the
Kyorux overlay. See docs/specs/admin-api-openapi.md.

Usage:
  build_spec.py                 write the output
  build_spec.py --check         fail if the committed output is stale
  build_spec.py --refresh SHA   download Kong's spec at SHA into docs/api/upstream
"""
import argparse
import copy
import difflib
import hashlib
import re
import sys
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
BASE_PATH = Path("docs/api/upstream/kong-admin-oss-3.9.yaml")
SOURCE_MD = Path("docs/api/upstream/SOURCE.md")
OVERLAY_PATH = Path("docs/api/kyorux-overlay.yaml")
OUTPUT_PATH = Path("docs/api/kyorux-admin-api.yaml")

SOURCE_REPO = "Kong/developer.konghq.com"
SOURCE_FILE = "api-specs/gateway/admin-oss/3.9/openapi.yaml"


def source_url(commit):
    return f"https://raw.githubusercontent.com/{SOURCE_REPO}/{commit}/{SOURCE_FILE}"


METHODS = ("get", "put", "post", "delete", "options", "head", "patch", "trace")
REMOVE_RE = re.compile(r"filter-chains|filter_chains|filter_chain|wasm|/schemas/filters", re.I)
MENTION_RE = re.compile(r"enterprise|konnect|rbac|workspace", re.I)


class BuildError(Exception):
    pass


# JSON pointers (RFC 6901)
def _unescape(token):
    return token.replace("~1", "/").replace("~0", "~")


def _escape(token):
    return str(token).replace("~", "~0").replace("/", "~1")


def _parent(doc, pointer):
    if not pointer.startswith("/"):
        raise BuildError(f"invalid JSON pointer: {pointer}")
    tokens = [_unescape(t) for t in pointer[1:].split("/")]
    node = doc
    for token in tokens[:-1]:
        if isinstance(node, list):
            token = int(token)
        try:
            node = node[token]
        except (KeyError, IndexError, ValueError, TypeError) as exc:
            raise BuildError(f"JSON pointer not found: {pointer}") from exc
    last = tokens[-1]
    if isinstance(node, list):
        last = int(last)
    try:
        node[last]
    except (KeyError, IndexError, TypeError) as exc:
        raise BuildError(f"JSON pointer not found: {pointer}") from exc
    return node, last


def _strings(value, pointer=""):
    if isinstance(value, str):
        yield pointer, value
    elif isinstance(value, dict):
        for key, item in value.items():
            yield from _strings(item, f"{pointer}/{_escape(key)}")
    elif isinstance(value, list):
        for i, item in enumerate(value):
            yield from _strings(item, f"{pointer}/{i}")


def _fix_paths(out, fixes):
    paths = out.get("paths", {})
    for old in fixes:
        if old not in paths:
            raise BuildError(f"path_fixes source not in base: {old}")
    out["paths"] = {fixes.get(route, route): item for route, item in paths.items()}


def _add_paths(out, additions):
    for route, item in additions.items():
        if route in out["paths"]:
            raise BuildError(f"add_paths: {route} already exists in the base; edit it with descriptions instead")
        out["paths"][route] = copy.deepcopy(item)


def _remove(out, pointers):
    out["paths"] = {route: item for route, item in out.get("paths", {}).items() if not REMOVE_RE.search(route)}
    if "tags" in out:
        out["tags"] = [tag for tag in out["tags"] if not REMOVE_RE.search(tag.get("name", ""))]
    for pointer in pointers:
        node, key = _parent(out, pointer)
        del node[key]
    out["paths"] = {
        route: item for route, item in out["paths"].items()
        if "$ref" in item or any(m in item for m in METHODS)
    }


def text_hash(text):
    """Short hash of a reviewed text: a change to the text needs a new review."""
    return hashlib.sha256(text.encode()).hexdigest()[:12]


def _check_mentions(out, reviewed):
    found = [
        f"{pointer}: {text_hash(text)}"
        for pointer, text in _strings(out)
        if MENTION_RE.search(text) and reviewed.get(pointer) != text_hash(text)
    ]
    if found:
        raise BuildError("new or changed Enterprise/Konnect/RBAC/workspace mentions; review each text and "
                         "add or update it in reviewed_mentions (pointer: hash):\n  " + "\n  ".join(found))


WRITE_METHODS = ("post", "put", "patch", "delete")
UNAUTHORIZED_REF = {"$ref": "#/components/responses/HTTP401Error"}
FORBIDDEN_REF = {"$ref": "#/components/responses/KyoruxForbidden"}
FORBIDDEN = {
    "description": "Forbidden: the token is valid but its role does not allow this request "
    "(read-only `ro` tokens may only use GET and HEAD).",
    "content": {"application/json": {
        "schema": {"type": "object", "properties": {"message": {"type": "string"}}},
        "example": {"message": "Forbidden"},
    }},
}
REDACTION_NOTE = (
    'Read-only (`ro`) tokens receive every secret field (passwords, keys, client secrets, '
    'private keys and fields Kong marks as encrypted) as `"<redacted>"`. `rw` tokens see the values.'
)


def _apply_security(out, overlay):
    components = out.setdefault("components", {})
    for section, entries in copy.deepcopy(overlay.get("components", {})).items():
        components.setdefault(section, {}).update(entries)
    components.setdefault("responses", {}).setdefault("KyoruxForbidden", FORBIDDEN)
    components.setdefault("securitySchemes", {}).update({
        "KongAdminToken": {"type": "apiKey", "in": "header", "name": "Kong-Admin-Token"},
        "BearerToken": {"type": "http", "scheme": "bearer"},
    })
    out["security"] = [{}, {"KongAdminToken": []}, {"BearerToken": []}]

    ro_forbidden = {(entry["path"], entry["method"].lower()) for entry in overlay.get("ro_forbidden", [])}
    redaction_tags = set(overlay.get("redaction_tags", []))
    for route, item in out["paths"].items():
        for method in METHODS:
            op = item.get(method)
            if not isinstance(op, dict):
                continue
            responses = op.setdefault("responses", {})
            responses.setdefault("401", dict(UNAUTHORIZED_REF))
            if method in WRITE_METHODS or (route, method) in ro_forbidden:
                responses.setdefault("403", dict(FORBIDDEN_REF))
            if method == "get" and redaction_tags.intersection(op.get("tags", [])):
                op["x-kyorux-read-only-redaction"] = True
                op["description"] = f"{op.get('description', '').rstrip()}\n\n{REDACTION_NOTE}".lstrip()


def _apply_descriptions(out, descriptions):
    for pointer, text in descriptions.items():
        node, key = _parent(out, pointer)
        node[key] = text


def build(base, overlay, source_commit="unknown"):
    out = copy.deepcopy(base)
    _fix_paths(out, overlay.get("path_fixes", {}))
    _remove(out, overlay.get("remove", []))
    _add_paths(out, overlay.get("add_paths", {}))
    # Reviews cover Kong's text (and add_paths) before Kyorux notes are appended.
    _check_mentions(out, overlay.get("reviewed_mentions", {}))
    _apply_security(out, overlay)
    _apply_descriptions(out, overlay.get("descriptions", {}))
    info = dict(out.get("info", {}))
    info.update(copy.deepcopy(overlay.get("info", {})))
    info["x-source"] = {"repository": SOURCE_REPO, "path": SOURCE_FILE, "commit": source_commit}
    out["info"] = info
    return out


HEADER = (
    "# Generated by tools/api/build_spec.py from docs/api/upstream and "
    "docs/api/kyorux-overlay.yaml. Do not edit.\n"
)


def render(spec):
    import yaml

    return HEADER + yaml.safe_dump(spec, sort_keys=False, allow_unicode=True, width=100)


def build_from_files(root=ROOT):
    import yaml

    base = yaml.safe_load((root / BASE_PATH).read_text())
    overlay = yaml.safe_load((root / OVERLAY_PATH).read_text())
    return render(build(base, overlay, read_source_commit(root)))


SOURCE_TEMPLATE = """# Kong Admin API OSS spec (vendored)

`kong-admin-oss-3.9.yaml` is Kong's Admin API specification for Kong Gateway OSS
3.9, stored byte for byte. Do not edit it: Kyorux changes go in
`../kyorux-overlay.yaml`, and `tools/api/build_spec.py` builds
`../kyorux-admin-api.yaml` from both.

- Repository: https://github.com/{repo} (MIT License)
- File: `{path}`
- Commit: `{commit}`
- The specification itself declares the Apache 2.0 license in `info.license`.

Refresh (its own pull request, so Kong's changes are visible):

```bash
python3 tools/api/build_spec.py --refresh <commit>
python3 tools/api/build_spec.py
```
"""


def read_source_commit(root=ROOT):
    for line in (root / SOURCE_MD).read_text().splitlines():
        if line.startswith("- Commit: `"):
            return line.split("`")[1]
    raise SystemExit(f"no commit line in {SOURCE_MD}")


def refresh(commit, root=ROOT):
    with urllib.request.urlopen(source_url(commit), timeout=60) as response:
        data = response.read()
    (root / BASE_PATH).parent.mkdir(parents=True, exist_ok=True)
    (root / BASE_PATH).write_bytes(data)
    (root / SOURCE_MD).write_text(SOURCE_TEMPLATE.format(repo=SOURCE_REPO, path=SOURCE_FILE, commit=commit))


def main(argv=None, root=ROOT):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--refresh", metavar="COMMIT")
    parser.add_argument("--check", action="store_true", help="fail if the committed output is stale")
    args = parser.parse_args(argv)
    if args.refresh:
        refresh(args.refresh, root)
        print(f"wrote {BASE_PATH} and {SOURCE_MD} at {args.refresh}")
        return 0
    try:
        text = build_from_files(root)
    except BuildError as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 1
    output = root / OUTPUT_PATH
    if args.check:
        current = output.read_text() if output.exists() else ""
        if current != text:
            diff = difflib.unified_diff(current.splitlines(), text.splitlines(), str(OUTPUT_PATH), "rebuilt", lineterm="")
            print("\n".join(list(diff)[:40]), file=sys.stderr)
            print(f"error: {OUTPUT_PATH} is stale; run python3 tools/api/build_spec.py", file=sys.stderr)
            return 1
        print(f"{OUTPUT_PATH} is up to date")
        return 0
    output.write_text(text)
    print(f"wrote {OUTPUT_PATH}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
