#!/usr/bin/env python3
"""Many-backends scenario: N HTTP and N HTTPS backends on one nginx (one port each).

Every port is a different upstream address, so every backend gets its own
keepalive pool in the gateway. Writes upstream.conf (nginx) and kong.yml (decK).
Usage: gen.py N
"""
import sys

n = int(sys.argv[1]) if len(sys.argv) > 1 else 200
HTTP0, HTTPS0 = 20000, 30000

with open("upstream.conf", "w") as f:
    f.write("worker_processes 2;\nevents { worker_connections 65535; }\nhttp {\n"
            "  access_log off;\n  keepalive_requests 100000;\n  keepalive_timeout 120s;\n"
            "  ssl_certificate /certs/up.crt;\n  ssl_certificate_key /certs/up.key;\n"
            "  server { listen 9999; location = /status { stub_status; } }\n")
    for i in range(n):
        f.write(f"  server {{ listen {HTTP0 + i} reuseport; listen {HTTPS0 + i} ssl reuseport;"
                f" location / {{ default_type application/json; return 200 '{{\"b\":{i}}}'; }} }}\n")
    f.write("}\n")

with open("kong.yml", "w") as f:
    f.write('_format_version: "3.0"\nservices:\n')
    for i in range(n):
        for kind, port, proto in (("h", HTTP0 + i, "http"), ("s", HTTPS0 + i, "https")):
            f.write(f"- name: {kind}{i}\n  url: {proto}://upstream:{port}/\n")
            if proto == "https":
                f.write("  tls_verify: false\n")
            f.write(f"  routes:\n  - name: {kind}{i}\n    paths: [\"/{kind}/{i}\"]\n    strip_path: true\n")
print(f"{n} HTTP + {n} HTTPS backends")
