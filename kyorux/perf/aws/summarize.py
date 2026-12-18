#!/usr/bin/env python3
"""Mean and sample standard deviation of rps per gateway and scenario.
Usage: summarize.py results/warm.txt [results/vs.txt ...]
Lines marked INVALID are listed and excluded; warm-up lines are ignored."""
import re, statistics, sys
from collections import defaultdict
vals, bad = defaultdict(list), []
for path in sys.argv[1:]:
    for line in open(path):
        f = line.split()
        if len(f) < 4 or f[0] == "warmup":
            continue
        if "INVALID" in line:
            bad.append(line.strip()); continue
        vals[(f[2], f[1])].append(int(re.search(r"rps=(\d+)", line).group(1)))
for (scn, gw), v in sorted(vals.items()):
    sd = statistics.stdev(v) if len(v) > 1 else 0.0
    print(f"{scn:12} {gw:11} n={len(v)} mean={statistics.mean(v):9.0f} sd={sd:7.0f} ({100*sd/statistics.mean(v):.1f}%) {v}")
print(f"invalid passes (excluded, each was rerun): {len(bad)}")
for b in bad: print("  ", b[:150])
