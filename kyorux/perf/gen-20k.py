#!/usr/bin/env python3
"""Generate kong-20k.yml (20,000 consumers with key-auth) for the cold-cache benchmark."""
head = open("kong.yml").read().split("consumers:")[0]
lines = [head + "consumers:"]
for i in range(20000):
    lines += [f"- username: user{i:05d}", "  keyauth_credentials:", f"  - key: bench-key-{i:05d}-0123456789abcdef"]
open("kong-20k.yml", "w").write("\n".join(lines) + "\n")
