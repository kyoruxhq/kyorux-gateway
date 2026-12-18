#!/usr/bin/env python3
"""Compare a busted TAP report with the list of known failures (#77).

Usage: check-specs.py <known-failures.txt> <report.tap>...

known-failures.txt: one test description per line, exactly as busted prints
it after "not ok N - "; blank lines and lines starting with "#" are ignored.
Put the reason in a comment above each group. A line starting with "? " is
tolerated: it may fail or pass (environment-dependent specs, e.g. real DNS).

Exit status:
  0  every failure is known and every known failure still fails
  1  new failures, known failures that now pass (update the list), or a
     report that does not look complete (crash, no tests run)
"""
import re
import sys
from collections import Counter


def read_tap(path):
    """Returns (ok count, Counter of failed descriptions, plan or None)."""
    ok, not_ok, plan = 0, Counter(), None
    with open(path, encoding="utf-8", errors="replace") as f:
        for line in f:
            line = line.rstrip("\n")
            m = re.match(r"^(not ok|ok) \d+ - (.*)$", line)
            if m:
                if m.group(1) == "ok":
                    ok += 1
                else:
                    not_ok[m.group(2).strip()] += 1
            elif re.match(r"^1\.\.\d+$", line):
                plan = int(line[3:])
    return ok, not_ok, plan


def read_known(path):
    """Returns (Counter of expected failures, set of tolerated descriptions)."""
    known, tolerated = Counter(), set()
    with open(path, encoding="utf-8") as f:
        reason = ""
        for number, line in enumerate(f, 1):
            line = line.strip()
            if not line:
                reason = ""
                continue
            if line.startswith("#"):
                reason = line[1:].strip() or reason
                continue
            if not reason:
                raise ValueError(f"{path}:{number}: document the reason above this group of exceptions")
            if line.startswith("? "):
                tolerated.add(line[2:].strip())
            else:
                known[line] += 1
    return known, tolerated


def main():
    if len(sys.argv) < 3:
        print(__doc__)
        return 2

    try:
        known, tolerated = read_known(sys.argv[1])
    except ValueError as err:
        print(f"::error::{err}")
        return 1
    ok, failed, status, empty = 0, Counter(), 0, 0
    for path in sys.argv[2:]:
        f_ok, f_failed, plan = read_tap(path)
        f_total = f_ok + sum(f_failed.values())
        if plan == 0 and f_total == 0:
            # "1..0": busted ran the file and the suite's excluded tags (for
            # example "off" in the PostgreSQL suite) left no test to run
            empty += 1
        elif plan is None or f_total == 0 or plan != f_total:
            print(f"::error::{path}: incomplete TAP report (plan {plan}, results "
                  f"{f_total}): the run crashed or a spec file failed to load")
            status = 1
        ok += f_ok
        failed += f_failed
    total = ok + sum(failed.values())
    if total == 0:
        # every report empty: the suite settings (database, excluded tags)
        # did not reach busted, or nothing ran
        print("::error::no test ran in any report")
        status = 1

    print(f"reports: {len(sys.argv) - 2} ({empty} with every test excluded by tags), "
          f"tests: {total} (ok {ok}, failed "
          f"{sum(failed.values())}), known failures listed: {sum(known.values())}, tolerated: {len(tolerated)}")

    new = Counter({k: v for k, v in (failed - known).items() if k not in tolerated})
    expected_count = sum((failed & known).values())
    tolerated_count = sum(n for name, n in failed.items() if name in tolerated)
    print(f"observed failures: expected {expected_count}, tolerated {tolerated_count}, "
          f"unexpected {sum(new.values())}")
    for name in sorted(tolerated.intersection(failed)):
        print(f"tolerated: {name} ({failed[name]})")
    fixed = known - failed
    for name, n in sorted(new.items()):
        print(f"::error::new failure: {name}" + (f" (x{n})" if n > 1 else ""))
    for name, n in sorted(fixed.items()):
        print(f"::error::known failure now passes, remove it from the list: {name}"
              + (f" (x{n})" if n > 1 else ""))
    if new or fixed:
        status = 1

    if status == 0:
        print("OK: no new failures; every known failure is still expected")
    return status


if __name__ == "__main__":
    sys.exit(main())
