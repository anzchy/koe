"""Read-only Koe queue. Prospective waves are never dispatch permissions."""
import argparse
import json
import subprocess
import sys
from pathlib import Path

REPO = "anzchy/getseed-app"
FIELDS = "number,title,url,state,parent,subIssues,labels,assignees,blockedBy"


def gh(*args):
    p = subprocess.run(["gh", *args], text=True, stdout=subprocess.PIPE, timeout=60, check=True)
    return json.loads(p.stdout)


def read_issues(spec, tickets):
    if gh("repo", "view", "--json", "nameWithOwner")["nameWithOwner"] != REPO:
        raise ValueError("wrong checkout")
    rows = gh("issue", "list", "--repo", REPO, "--state", "all",
              "--limit", "60", "--json", FIELDS)
    by_id = {r["number"]: r for r in rows}
    for n in [spec, *tickets]:
        if n not in by_id:
            by_id[n] = gh("issue", "view", str(n), "--repo", REPO, "--json", FIELDS)
    return [by_id[n] for n in [spec, *tickets]]


def local_number(node):
    n = node["number"]
    if node["url"] != f"https://github.com/{REPO}/issues/{n}":
        raise ValueError(f"wrong repository or URL for #{n}")
    return n


def complete_nodes(conn):
    nodes = conn["nodes"]
    if conn["totalCount"] != len(nodes) or len({n["number"] for n in nodes}) != len(nodes):
        raise ValueError("partial or duplicated relationship data, reconcile via paginated gh api")
    return nodes


def plan(rows, spec, tickets, active=(), holds=()):
    scope = set(tickets)
    if not tickets or len(scope) != len(tickets) or spec in scope or min(scope | {spec}) < 1:
        raise ValueError("invalid spec or duplicate tickets")
    if not (set(active) | set(holds)) <= scope:
        raise ValueError("active/hold outside selected tickets")
    index = {r["number"]: r for r in rows}
    if len(index) != len(rows):
        raise ValueError("duplicate issue")
    parent = index[spec]
    children = {local_number(r) for r in complete_nodes(parent["subIssues"])}
    if not scope <= children:
        raise ValueError("selection includes non-child issues")
    deps, reasons, links = {}, {}, {}
    for n in [spec, *tickets]:
        r = index[n]
        if r["url"] != f"https://github.com/{REPO}/issues/{n}" or r["state"] not in ("OPEN", "CLOSED"):
            raise ValueError(f"unknown origin or state for #{n}")
        if n != spec and (not r["parent"] or local_number(r["parent"]) != spec or complete_nodes(r["subIssues"])):
            raise ValueError(f"#{n} is not a direct implementation leaf of #{spec}")
        deps[n], links[n] = [], []
        for b in complete_nodes(r["blockedBy"]):
            k = b["number"]
            links[n].append(k)
            if b["url"] != f"https://github.com/{REPO}/issues/{k}" or b["state"] not in ("OPEN", "CLOSED"):
                raise ValueError(f"unresolved dependency for #{n}")
            if k in index and b["state"] != index[k]["state"]:
                raise ValueError("inconsistent snapshot, refresh")
            if b["state"] == "OPEN":
                deps[n].append(k)
        if n == spec or r["state"] == "CLOSED":
            continue
        why = []
        labels = {x["name"] for x in r["labels"]}
        if parent["state"] != "OPEN" or deps[spec]:
            why.append("spec on hold")
        if "ready-for-agent" not in labels or labels & {"needs-info", "needs-triage", "ready-for-human", "wontfix"}:
            why.append("triage")
        if r["assignees"]:
            why.append("assigned")
        if n in active:
            why.append("in flight")
        if n in holds:
            why.append("manual hold")
        if deps[n]:
            why.append("open blockers")
        reasons[n] = why

    # A premature GitHub close cannot override outstanding work or a hold.
    waiting = set(active) | set(holds) | set(reasons)
    while True:
        invalid = {n for n in scope - waiting
                   if deps[n] or waiting.intersection(links[n])}
        if not invalid:
            break
        waiting.update(invalid)
    disputed = waiting - set(reasons)
    for n, why in reasons.items():
        if disputed.intersection(links[n] + links[spec]):
            why.append("closed prerequisite still pending")

    # Kahn layers describe dependency order only. Other branches can continue
    # if an external blocker, human task or cycle stalls part of the graph.
    pending = list(reasons)
    waves, done = [], set()
    while pending:
        wave = [n for n in pending if set(deps[n]) <= done]
        if not wave:
            break
        waves.append(wave)
        done.update(wave)
        pending = [n for n in pending if n not in done]
    return {"spec": spec, "out_of_scope": sorted(children - scope),
            "closed_pending": sorted(disputed),
            "closed_check_evidence": [n for n in tickets if n not in reasons],
            "open_blockers": {n: v for n, v in deps.items() if v},
            "dependency_waves_only": waves, "cycle_or_external_wait": pending,
            "candidates": [n for n in reasons if not reasons[n]],
            "held": {n: why for n, why in reasons.items() if why}}


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("spec", type=int)
    p.add_argument("tickets", type=int, nargs="+")
    p.add_argument("--active", type=int, nargs="+", default=[])
    p.add_argument("--hold", type=int, nargs="+", default=[])
    p.add_argument("--snapshot", type=Path, help="offline JSON array in gh issue list format")
    args = p.parse_args()
    rows = (json.loads(args.snapshot.read_text()) if args.snapshot else
            read_issues(args.spec, args.tickets))
    result = plan(rows, args.spec, args.tickets, args.active, args.hold)
    result["source"] = "offline simulation" if args.snapshot else "GitHub"
    print(json.dumps(result, ensure_ascii=False, indent=2))


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, KeyError, TypeError, subprocess.SubprocessError) as exc:
        sys.exit(f"Queue unavailable, do not dispatch: {exc}")
