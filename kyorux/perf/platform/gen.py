#!/usr/bin/env python3
"""Multi-service platform scenario: eight services behind one gateway.

A generic archetype, not modelled on any company: an onboarding
orchestrator, image, video and audio analysis, signatures, accounts, file
downloads and reports; API keys per tenant; JSON and multipart uploads from
50 KB to 8 MB; backend latencies from 20 ms to 3 s.
Writes backends.conf (OpenResty mocks) and kong.yml (decK).
"""

CONSUMERS = 200
BACKENDS = "backends"

# service: (replicas, first port, [(route, methods, latency_ms, response_bytes)])
SERVICES = {
    "onboarding": (3, 21000, [   # orchestrator: cases, uploads, results
        ("/onboarding/v1/cases", "POST", 100, 300),
        ("/onboarding/v1/cases/documents", "POST", 600, 900),
        ("/onboarding/v1/cases/images", "POST", 500, 700),
        ("/onboarding/v1/cases/status", "GET", 20, 400),
        ("/onboarding/v1/cases/results", "GET", 40, 2500),
        ("/onboarding/v1/cases/close", "PUT", 50, 200),
        ("/onboarding/v1/health", "GET", 2, 0),
    ]),
    "images": (3, 22000, [
        ("/images/v1/compare", "POST", 600, 300),
        ("/images/v1/inspect", "POST", 800, 300),
        ("/images/v1/templates", "POST", 300, 1200),
        ("/images/v1/templates/compare", "POST", 300, 300),
    ]),
    "videos": (2, 23000, [
        ("/videos/v1/analyze", "POST", 2500, 400),
        ("/videos/v1/frames", "POST", 1500, 400),
        ("/videos/v1/inspect", "POST", 3000, 400),
    ]),
    "audio": (2, 24000, [
        ("/audio/v1/compare", "POST", 400, 300),
        ("/audio/v1/search", "POST", 600, 600),
        ("/audio/v1/templates", "POST", 400, 1200),
    ]),
    "signatures": (2, 25000, [
        ("/signatures/v1/requests", "POST", 200, 500),
        ("/signatures/v1/requests/sign", "POST", 500, 600),
        ("/signatures/v1/requests/document", "GET", 60, 500_000),
        ("/signatures/v1/requests/evidence", "GET", 50, 80_000),
    ]),
    "accounts": (2, 26000, [
        ("/accounts/v1/users", "POST", 200, 400),
        ("/accounts/v1/users/verify", "POST", 400, 300),
        ("/accounts/v1/users/profile", "GET", 30, 6000),
        ("/accounts/v1/users/codes", "POST", 300, 8000),
    ]),
    "files": (2, 27000, [
        ("/files/v1/objects", "GET", 50, 2_000_000),
        ("/files/v1/objects/metadata", "GET", 20, 800),
    ]),
    "reports": (2, 28000, [
        ("/reports/v1/usage", "GET", 40, 20_000),
        ("/reports/v1/summary", "GET", 20, 3000),
    ]),
}

def mocks():
    out = ["worker_processes 2;", "events { worker_connections 65535; }", "http {",
           "  access_log off;", "  client_max_body_size 64m;", "  client_body_buffer_size 1m;",
           "  keepalive_requests 100000;", "  keepalive_timeout 120s;",
           "  lua_shared_dict blob 32m;",
           # one response body per size, built once per worker
           "  init_worker_by_lua_block { BLOB = {} }",
           # /status only: http-log goes to the separate logsink service, so
           # stub_status accepts count proxy connections (and the probe)
           "  server { listen 9000; location = /status { stub_status; } }"]
    for name, (replicas, port0, routes) in SERVICES.items():
        for r in range(replicas):
            out.append(f"  server {{ listen {port0 + r} reuseport;")
            for path, _methods, latency, size in routes:
                out.append(
                    f"    location = {path} {{ content_by_lua_block {{"
                    f" ngx.req.read_body();"
                    f" ngx.sleep({latency} * (0.8 + math.random() * 0.4) / 1000);"
                    f" if {size} == 0 then return ngx.exit(204) end;"
                    f" local b = BLOB[{size}] or string.rep('x', {size}); BLOB[{size}] = b;"
                    f" ngx.header['Content-Type'] = {size} > 100000 and 'application/octet-stream' or 'application/json';"
                    f" ngx.print(b) }} }}")
            out.append("  }")
    out.append("}")
    return "\n".join(out) + "\n"


def deck():
    y = ['_format_version: "3.0"', "upstreams:"]
    for name, (replicas, port0, _routes) in SERVICES.items():
        y += [f"- name: {name}.internal", "  targets:"]
        y += [f"  - target: {BACKENDS}:{port0 + r}" for r in range(replicas)]
    y.append("services:")
    for name, (_replicas, _port0, routes) in SERVICES.items():
        y += [f"- name: {name}", f"  host: {name}.internal", "  port: 80", "  protocol: http",
              "  read_timeout: 30000", "  routes:"]
        for i, (path, methods, _latency, _size) in enumerate(routes):
            y += [f"  - name: {name}-{i}", f"    paths: [\"~{path}$\"]", f"    methods: [{methods}]",
                  "    strip_path: false"]
    y += ["plugins:",
          "- name: key-auth", "  config: { key_names: [apikey], hide_credentials: true }",
          "- name: rate-limiting",
          "  config: { minute: 1000000, policy: redis, redis: { host: redis, port: 6379 }, limit_by: consumer }",
          "- name: request-size-limiting", "  config: { allowed_payload_size: 25, size_unit: megabytes }",
          "- name: correlation-id", "  config: { header_name: x-request-id, generator: uuid, echo_downstream: true }",
          "- name: http-log",
          f"  config: {{ http_endpoint: \"http://logsink:9000/log\", queue: {{ max_batch_size: 200, max_coalescing_delay: 1 }} }}",
          "consumers:"]
    for i in range(CONSUMERS):
        y += [f"- username: tenant-{i:03d}", "  keyauth_credentials:", f"  - key: tenant-key-{i:03d}-0123456789abcdef"]
    return "\n".join(y) + "\n"


if __name__ == "__main__":
    open("backends.conf", "w").write(mocks())
    open("kong.yml", "w").write(deck())
    print(f"{len(SERVICES)} services, {sum(len(s[2]) for s in SERVICES.values())} routes, "
          f"{sum(s[0] for s in SERVICES.values())} backend replicas, {CONSUMERS} consumers")
