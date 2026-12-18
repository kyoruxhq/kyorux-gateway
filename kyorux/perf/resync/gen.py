#!/usr/bin/env python3
"""Writes base.yml (initial state) and big.yml (20,000 consumers plus three
changes: a new route, a revoked credential and a removed target)."""
import sys

N = int(sys.argv[1]) if len(sys.argv) > 1 else 20000


def state(big):
    out = ['_format_version: "3.0"',
           "services:",
           "- name: echo",
           "  url: http://upstream:80/",
           "  routes:",
           "  - name: key",
           "    paths: [/key]",
           "    plugins:",
           "    - name: key-auth"]
    if big:
        out += ["  - name: late", "    paths: [/late]"]
    out += ["- name: lb",
            "  host: resync-up",
            "  port: 80",
            "  retries: 0",
            "  routes:",
            "  - name: lb",
            "    paths: [/lb]",
            "upstreams:",
            "- name: resync-up",
            "  targets:",
            "  - target: upstream:80"]
    if not big:
        out += ["  - target: 127.0.0.1:1"]      # refuses connections: 502
    out += ["consumers:", "- username: victim"]
    if not big:
        out += ["  keyauth_credentials:", "  - key: victim-key"]
    if big:
        for i in range(N):
            out += [f"- username: user{i:05d}", "  keyauth_credentials:",
                    f"  - key: resync-key-{i:05d}-0123456789abcdef"]
    return "\n".join(out) + "\n"


open("base.yml", "w").write(state(False))
open("big.yml", "w").write(state(True))
