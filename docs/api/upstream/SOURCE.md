# Kong Admin API OSS spec (vendored)

`kong-admin-oss-3.9.yaml` is Kong's Admin API specification for Kong Gateway OSS
3.9, stored byte for byte. Do not edit it: Kyorux changes go in
`../kyorux-overlay.yaml`, and `tools/api/build_spec.py` builds
`../kyorux-admin-api.yaml` from both.

- Repository: https://github.com/Kong/developer.konghq.com (MIT License)
- File: `api-specs/gateway/admin-oss/3.9/openapi.yaml`
- Commit: `5300107292fcadf23dd5651cce87a4408969abd9`
- The specification itself declares the Apache 2.0 license in `info.license`.

Refresh (its own pull request, so Kong's changes are visible):

```bash
python3 tools/api/build_spec.py --refresh <commit>
python3 tools/api/build_spec.py
```
