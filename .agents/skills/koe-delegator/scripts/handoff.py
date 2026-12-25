#!/usr/bin/env python3
"""Validate handoff identity and bytes against a checkout and trusted check receipts."""
import argparse
import fnmatch
import hashlib
import json
from pathlib import Path, PurePosixPath
import re
import subprocess

SHA = re.compile(r"^[0-9a-f]{40}$")
DIGEST = re.compile(r"^[0-9a-f]{64}$")

class HandoffError(ValueError): pass

def _git(repo, *args):
    p = subprocess.run(["git", "-C", str(repo), *args], text=True, capture_output=True, timeout=30)
    if p.returncode: raise HandoffError("git inspection failed")
    return p.stdout

def _safe_path(repo, relative):
    if not isinstance(relative, str) or not relative or "\\" in relative:
        raise HandoffError("invalid relative path")
    path = PurePosixPath(relative)
    if path.is_absolute() or any(p in {".", "..", ".git"} or p == ".env" or p.startswith(".env.") for p in path.parts):
        raise HandoffError("unsafe evidence or source path")
    if path.as_posix() != relative: raise HandoffError("noncanonical relative path")
    target = repo / relative
    for part in [target, *target.parents]:
        if part == repo: break
        if part.is_symlink(): raise HandoffError("symlink source or evidence rejected")
    if repo not in target.resolve().parents: raise HandoffError("path outside checkout")
    return target

def _hash(path):
    if not path.is_file(): raise HandoffError("artifact missing")
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(65536), b""): digest.update(block)
    return digest.hexdigest()

def _names(text): return {p for p in text.split("\0") if p}

def validate_handoff(report, expected, repo):
    repo = Path(repo).resolve()
    if not isinstance(report, dict) or not isinstance(expected, dict): raise HandoffError("report and expectation objects required")
    required = {"schema", "task_id", "attempt", "base", "head", "source", "write_set", "checks", "acceptance"}
    if set(report) != required or report["schema"] != 1: raise HandoffError("unknown handoff schema or fields")
    if not {"task_id", "attempt", "base", "head", "source", "write_paths", "required_checks", "trusted_checks", "acceptance_scope", "required_acceptance"} <= expected.keys():
        raise HandoffError("trusted expectation incomplete")
    for field in ("task_id", "attempt", "base", "head", "source"):
        if report[field] != expected[field]: raise HandoffError("handoff identity mismatch")
    if not all(isinstance(report[k], str) and SHA.fullmatch(report[k]) for k in ("base", "head")):
        raise HandoffError("full Git object IDs required")
    source = report["source"]
    if not isinstance(source, dict) or set(source) != {"session", "pane", "terminal", "cwd", "branch"} or not all(isinstance(v, str) and v for v in source.values()):
        raise HandoffError("source identity incomplete")
    if Path(source["cwd"]).resolve() != repo: raise HandoffError("mirror checkout cannot substitute actual source")
    if _git(repo, "rev-parse", "HEAD").strip() != report["head"]: raise HandoffError("current head changed")
    if _git(repo, "branch", "--show-current").strip() != source["branch"]: raise HandoffError("current branch changed")
    p = subprocess.run(["git", "-C", str(repo), "merge-base", "--is-ancestor", report["base"], report["head"]], capture_output=True, timeout=30)
    if p.returncode: raise HandoffError("base is not an ancestor")
    manifest = report["write_set"]
    if not isinstance(manifest, list): raise HandoffError("write manifest required")
    writes = {}
    patterns = expected["write_paths"]
    if not isinstance(patterns, list) or not all(isinstance(p, str) for p in patterns): raise HandoffError("trusted write paths invalid")
    for entry in manifest:
        if not isinstance(entry, dict) or set(entry) != {"path", "sha256"}: raise HandoffError("invalid manifest entry")
        name = entry["path"]; path = _safe_path(repo, name)
        if name in writes or not any(fnmatch.fnmatchcase(name, p) for p in patterns): raise HandoffError("duplicate or out-of-scope write")
        digest = entry["sha256"]
        if digest is None:
            if path.exists(): raise HandoffError("deleted artifact still exists")
        elif not isinstance(digest, str) or not DIGEST.fullmatch(digest) or _hash(path) != digest:
            raise HandoffError("source digest mismatch")
        writes[name] = digest
    actual = (_names(_git(repo, "diff", "--name-only", "-z", report["base"], report["head"]))
              | _names(_git(repo, "diff", "--name-only", "-z", "HEAD"))
              | _names(_git(repo, "ls-files", "--others", "--exclude-standard", "-z")))
    preserved = expected.get("preserved_paths", [])
    if not isinstance(preserved, list) or not all(isinstance(x, str) for x in preserved): raise HandoffError("preserved paths invalid")
    if set(writes) != actual - set(preserved): raise HandoffError("actual write set differs from handoff")
    if (not isinstance(expected["trusted_checks"], dict)
            or not isinstance(expected["required_checks"], list)
            or not expected["required_checks"]
            or not all(isinstance(k, str) and k for k in expected["required_checks"])
            or not isinstance(expected["required_acceptance"], list)
            or not all(isinstance(k, str) and k for k in expected["required_acceptance"])):
        raise HandoffError("trusted requirements invalid")
    checks = report["checks"]
    if not isinstance(checks, list): raise HandoffError("check receipts required")
    seen = set()
    for check in checks:
        if not isinstance(check, dict) or set(check) != {"id", "status", "command", "exit_code", "evidence", "sha256"}: raise HandoffError("invalid check receipt")
        key = check["id"]
        if not isinstance(key, str) or key in seen: raise HandoffError("duplicate check")
        seen.add(key)
        trusted = expected["trusted_checks"].get(key)
        if not isinstance(trusted, dict): raise HandoffError("untrusted check cannot establish success")
        if any(trusted.get(k) != report[k] for k in ("task_id", "attempt", "head")):
            raise HandoffError("independent receipt context mismatch")
        if (trusted.get("status") != "PASS" or type(trusted.get("executed")) is not int or trusted["executed"] < 1
                or type(trusted.get("skipped")) is not int or trusted["skipped"] != 0):
            raise HandoffError("independent receipt did not execute every required check")
        if not isinstance(check["command"], list) or not check["command"] or not all(isinstance(x, str) for x in check["command"]): raise HandoffError("argument-vector command required")
        for field in ("command", "exit_code", "evidence", "sha256"):
            if check[field] != trusted.get(field): raise HandoffError("check differs from independent receipt")
        if check["status"] != "PASS" or type(check["exit_code"]) is not int or check["exit_code"] != 0:
            raise HandoffError("check not passed")
        if not isinstance(check["sha256"], str) or not DIGEST.fullmatch(check["sha256"]) or _hash(_safe_path(repo, check["evidence"])) != check["sha256"]:
            raise HandoffError("check evidence missing or changed")
    if not isinstance(expected["required_checks"], list) or not set(expected["required_checks"]) <= seen:
        raise HandoffError("mandatory checks missing")
    acceptance = report["acceptance"]
    if not isinstance(acceptance, dict) or set(acceptance) != {"scope", "required", "satisfied", "pending"}:
        raise HandoffError("acceptance schema invalid")
    if acceptance["scope"] != expected["acceptance_scope"] or acceptance["scope"] not in {"offline", "device"}:
        raise HandoffError("offline and real-device acceptance cannot substitute")
    for key in ("required", "satisfied", "pending"):
        if not isinstance(acceptance[key], list) or not all(isinstance(v, str) and v for v in acceptance[key]) or len(set(acceptance[key])) != len(acceptance[key]):
            raise HandoffError("invalid acceptance items")
    required_items = set(expected.get("required_acceptance", acceptance["required"]))
    if set(acceptance["required"]) != required_items or set(acceptance["satisfied"]) & set(acceptance["pending"]): raise HandoffError("acceptance items inconsistent")
    if set(acceptance["satisfied"]) | set(acceptance["pending"]) != required_items: raise HandoffError("acceptance incomplete")
    return {"task_id": report["task_id"], "attempt": report["attempt"], "head": report["head"],
            "code_ready": True, "acceptance_ready": not acceptance["pending"], "scope": acceptance["scope"],
            "pending_acceptance": list(acceptance["pending"]), "checked_files": len(writes), "checked_checks": len(seen)}


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("report", type=Path); p.add_argument("expected", type=Path); p.add_argument("--repo", type=Path, required=True)
    a = p.parse_args()
    print(json.dumps(validate_handoff(json.loads(a.report.read_text()), json.loads(a.expected.read_text()), a.repo), ensure_ascii=False, indent=2))

if __name__ == "__main__":
    try: main()
    except (OSError, ValueError, KeyError, TypeError, subprocess.SubprocessError) as error:
        raise SystemExit("handoff failed: " + type(error).__name__)
