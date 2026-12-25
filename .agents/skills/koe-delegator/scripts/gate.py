"""Check recorded evidence against an independently fetched PR base and head."""
import argparse
import json
import re
import sys
from pathlib import Path

AUDITORS = ("opus-auditor", "agy-auditor")


def check(record, pr, base, head, attempt):
    expected = (pr, base, head, attempt)
    if (not all(re.fullmatch("[0-9a-f]{40}", x) for x in (base, head))
            or head == base or pr < 1 or not attempt.strip()):
        return ["invalid target"]
    failures = []
    for name in ("verification", *AUDITORS):
        item = record.get(name) or {}
        if tuple(item.get(k) for k in ("pr", "base", "head", "attempt")) != expected:
            failures.append(name + ": missing or stale evidence")
        if (item.get("verdict") != "PASS" or item.get("unresolved") != []
                or not isinstance(item.get("evidence"), str) or not item["evidence"].strip()):
            failures.append(name + ": no clean pass")
    for key in ("identity", "evidence"):
        values = [record.get(a, {}).get(key) for a in ("verification", *AUDITORS)]
        if (not all(isinstance(v, str) and v.strip() for v in values)
                or len({v.strip() for v in values}) != len(values)):
            failures.append("missing or repeated " + key)
    return failures


if __name__ == "__main__":
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("file", type=Path)
    p.add_argument("pr", type=int)
    p.add_argument("base")
    p.add_argument("head")
    p.add_argument("attempt")
    args = p.parse_args()
    try:
        problems = check(json.loads(args.file.read_text()), args.pr, args.base, args.head, args.attempt)
    except (OSError, ValueError, TypeError, AttributeError) as exc:
        sys.exit(f"Invalid evidence: {exc}")
    if problems:
        sys.exit("\n".join(problems))
    print("Records match. Verify live CI, reports, permissions and branch tips before integration.")
