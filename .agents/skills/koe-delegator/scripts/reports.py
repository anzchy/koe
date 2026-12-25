#!/usr/bin/env python3
"""Validate bounded evidence records and publish only a fixed-field summary."""
import argparse
import hashlib
import json
import os
import tempfile
from pathlib import Path
import re
import sys

SHA = re.compile(r"^[0-9a-f]{40}$")
DIGEST = re.compile(r"^[0-9a-f]{64}$")
ID = re.compile(r"^[A-Za-z][A-Za-z0-9_.-]{0,63}$")
KINDS = {"automatic", "manual_observation", "device", "audit"}
STATUSES = {"PASS", "FAIL", "PENDING", "NOT_APPLICABLE", "CHANGES", "BLOCKED"}
REVIEWERS = {"opus-auditor", "agy-auditor"}


class ReportError(ValueError):
    pass


def require(condition, code):
    if not condition:
        raise ReportError(code)


def fields(value, allowed, required):
    require(isinstance(value, dict), "INVALID_OBJECT")
    require(set(required) <= set(value) <= set(allowed), "INVALID_FIELDS")


def integer(value, minimum=0):
    return type(value) is int and value >= minimum


def validate_report(value, expected=None):
    fields(value, {"schema", "task_id", "attempt", "base", "head", "kind", "status",
                   "reviewer", "checks", "criteria", "coverage", "artifact_sha256"},
           {"schema", "task_id", "attempt", "base", "head", "kind", "status"})
    require(type(value["schema"]) is int and value["schema"] == 1, "INVALID_SCHEMA")
    for key in ("task_id", "attempt"):
        require(isinstance(value[key], str) and ID.fullmatch(value[key]), "INVALID_ID")
    for key in ("base", "head"):
        require(isinstance(value[key], str) and SHA.fullmatch(value[key]), "INVALID_REVISION")
    require(value["base"] != value["head"], "EMPTY_REVISION_RANGE")
    require(value["kind"] in KINDS and value["status"] in STATUSES, "INVALID_STATUS")
    if expected:
        require(all(value.get(key) == val for key, val in expected.items()), "STALE_OR_WRONG_EVIDENCE")
    if "artifact_sha256" in value:
        require(isinstance(value["artifact_sha256"], str) and DIGEST.fullmatch(value["artifact_sha256"]), "INVALID_DIGEST")
    if value["kind"] == "audit":
        require(value.get("reviewer") in REVIEWERS, "INVALID_REVIEWER")
    else:
        require("reviewer" not in value, "INVALID_REVIEWER")
    checks = value.get("checks", [])
    require(isinstance(checks, list) and len(checks) <= 1000, "INVALID_CHECKS")
    check_ids = set()
    for check in checks:
        fields(check, {"id", "status", "exit_code", "test_count", "skipped", "artifact_sha256", "kind", "executed"},
               {"id", "status", "exit_code", "test_count", "skipped", "artifact_sha256"})
        require(isinstance(check["id"], str) and ID.fullmatch(check["id"]) and check["id"] not in check_ids, "INVALID_CHECK_ID")
        check_ids.add(check["id"])
        require(check["status"] in STATUSES, "INVALID_CHECK_STATUS")
        require(type(check["exit_code"]) is int, "INVALID_EXIT_CODE")
        require(integer(check["test_count"]) and integer(check["skipped"]), "INVALID_TEST_COUNTS")
        require(isinstance(check["artifact_sha256"], str) and DIGEST.fullmatch(check["artifact_sha256"]), "INVALID_DIGEST")
        if check["status"] == "PASS":
            kind = check.get("kind", "test")
            executed = check.get("executed", check["test_count"])
            require(kind in {"test", "build", "command"} and integer(executed, 1), "INVALID_EXECUTION_KIND")
            require(check["exit_code"] == 0 and check["skipped"] == 0
                    and (kind != "test" or check["test_count"] > 0), "FALSE_CHECK_PASS")
    criteria = value.get("criteria", [])
    require(isinstance(criteria, list) and len(criteria) <= 1000, "INVALID_CRITERIA")
    criterion_ids = set()
    for criterion in criteria:
        fields(criterion, {"id", "status", "kind", "artifact_sha256"},
               {"id", "status", "kind", "artifact_sha256"})
        require(isinstance(criterion["id"], str) and ID.fullmatch(criterion["id"]) and criterion["id"] not in criterion_ids, "INVALID_CRITERION_ID")
        criterion_ids.add(criterion["id"])
        require(criterion["status"] in STATUSES and criterion["kind"] in KINDS, "INVALID_CRITERION")
        require(isinstance(criterion["artifact_sha256"], str) and DIGEST.fullmatch(criterion["artifact_sha256"]), "INVALID_DIGEST")
    if "coverage" in value:
        coverage = value["coverage"]
        fields(coverage, {"total", "parsed", "ranges"}, {"total", "parsed", "ranges"})
        require(integer(coverage["total"]) and integer(coverage["parsed"]) and coverage["total"] <= 100000, "INVALID_COVERAGE")
        require(isinstance(coverage["ranges"], list) and len(coverage["ranges"]) <= 100000, "INVALID_COVERAGE")
        positions = set()
        width = 0
        for interval in coverage["ranges"]:
            require(isinstance(interval, list) and len(interval) == 2, "INVALID_RANGE")
            a, b = interval
            require(integer(a, 1) and integer(b, a) and b <= coverage["total"], "INVALID_RANGE")
            positions.update(range(a, b + 1))
            width += b - a + 1
        if value["status"] == "PASS":
            require(coverage["parsed"] == coverage["total"] == width == len(positions), "INCOMPLETE_COVERAGE")
            require(positions == set(range(1, coverage["total"] + 1)), "INCOMPLETE_COVERAGE")
    if value["status"] == "PASS":
        require(all(c["status"] == "PASS" for c in checks + criteria), "FALSE_AGGREGATE_PASS")
        if value["kind"] == "automatic":
            require(bool(checks), "MISSING_CHECK_EVIDENCE")
    return value


def public_summary(value, expected=None):
    report = validate_report(value, expected)
    result = {"schema": 1, "kind": report["kind"], "status": report["status"],
              "checks": len(report.get("checks", [])),
              "tests": sum(c["test_count"] for c in report.get("checks", [])),
              "skipped": sum(c["skipped"] for c in report.get("checks", [])),
              "criteria": len(report.get("criteria", [])),
              "pending": sum(c["status"] in {"PENDING", "BLOCKED"} for c in report.get("criteria", []))}
    if "coverage" in report:
        result["coverage"] = report["coverage"]
    if report["kind"] == "audit":
        result["reviewer"] = report["reviewer"]
    return result


def load_artifact(path, expected, digest=None):
    path = Path(path)
    require(path.is_file() and not path.is_symlink(), "UNSAFE_ARTIFACT")
    raw = path.read_bytes()
    require(len(raw) <= 2 * 1024 * 1024, "ARTIFACT_TOO_LARGE")
    calculated = hashlib.sha256(raw).hexdigest()
    require(digest is None or calculated == digest, "ARTIFACT_CHANGED")
    try:
        report = json.loads(raw)
    except (ValueError, UnicodeError):
        raise ReportError("INVALID_JSON") from None
    return validate_report(report, expected), calculated


def private_evidence_path(repo, relative):
    repo = Path(repo).resolve()
    path = Path(relative)
    require(not path.is_absolute() and ".." not in path.parts, "UNSAFE_EVIDENCE_PATH")
    path = repo / path
    root = repo / ".koe-evidence"
    require(not root.is_symlink(), "UNSAFE_EVIDENCE_ROOT")
    try:
        path.resolve().relative_to(root)
    except ValueError:
        raise ReportError("EVIDENCE_OUTSIDE_PRIVATE_ROOT") from None
    current = path
    while current != repo:
        require(not current.is_symlink(), "UNSAFE_EVIDENCE_PATH")
        current = current.parent
    return path


def from_checks(raw, repo, task_id, attempt, base, head):
    """Adapt actual check.py receipts, verifying their private log digests."""
    from check import counts, checked_count
    require(raw.get("schema") == 1 and raw.get("status") == "passed", "CHECK_RUN_NOT_PASS")
    require(Path(raw["repo"]).resolve() == Path(repo).resolve(), "WRONG_CHECKOUT")
    require(raw.get("environment", {}).get("head") == head, "STALE_CHECK_RUN")
    receipts = raw.get("trusted_checks", {})
    require(isinstance(receipts, dict), "CHECK_RECEIPTS_MISSING")
    result = dict(schema=1, task_id=task_id, attempt=attempt, base=base, head=head,
                  kind="automatic", status="PASS", checks=[])
    for item in raw["checks"]:
        receipt = receipts.get(item["name"], {})
        require(all(receipt.get(k) == v for k, v in dict(task_id=task_id, attempt=attempt, head=head, status="PASS").items()),
                "CHECK_CONTEXT_MISMATCH")
        require(item.get("status") == "passed" and item.get("exit_code") == 0
                and integer(item.get("executed"), 1) and item.get("skipped") == 0, "CHECK_NOT_EXECUTED")
        require(all(receipt.get(k) == item.get(k) for k in ("command", "exit_code", "executed", "skipped", "kind", "evidence", "sha256")),
                "CHECK_RECEIPT_MISMATCH")
        evidence = private_evidence_path(repo, item["evidence"])
        require(evidence.is_file() and evidence.stat().st_size <= 16 * 1024 * 1024, "CHECK_LOG_MISSING")
        data = evidence.read_bytes()
        digest = hashlib.sha256(data).hexdigest()
        require(digest == item["sha256"], "CHECK_LOG_CHANGED")
        output = data.decode("utf-8")
        kind = item["kind"]
        count_kind = kind if kind in {"swift", "python", "replay"} else None
        require(checked_count(count_kind, output), "CHECK_LOG_NOT_PASS")
        executed, skipped = counts(count_kind, output)
        if count_kind:
            require(executed == item["executed"] and skipped == item["skipped"], "CHECK_COUNT_MISMATCH")
        if kind == "build":
            require("BUILD SUCCEEDED" in output, "BUILD_NOT_CONFIRMED")
        result["checks"].append(dict(id=item["name"], status="PASS", exit_code=0,
            test_count=executed if count_kind else 0, skipped=0, executed=item["executed"],
            kind="test" if count_kind else "build" if kind == "build" else "command",
            artifact_sha256=digest))
    return validate_report(result)


def write_report(repo, relative, value, expected=None):
    validate_report(value, expected)
    path = private_evidence_path(repo, relative)
    path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    fd, temporary = tempfile.mkstemp(prefix=".report-", dir=path.parent)
    try:
        with os.fdopen(fd, "w") as stream:
            os.fchmod(stream.fileno(), 0o600)
            json.dump(value, stream, ensure_ascii=False, sort_keys=True)
            stream.write("\n")
            stream.flush()
            os.fsync(stream.fileno())
        os.replace(temporary, path)
    finally:
        if os.path.exists(temporary):
            os.unlink(temporary)
    return path


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("file", type=Path)
    parser.add_argument("--task", required=True)
    parser.add_argument("--attempt", required=True)
    parser.add_argument("--base", required=True)
    parser.add_argument("--head", required=True)
    parser.add_argument("--from-checks", action="store_true")
    parser.add_argument("--repo", type=Path, default=Path.cwd())
    parser.add_argument("--output", help="private relative report path under .koe-evidence")
    args = parser.parse_args()
    expected = dict(task_id=args.task, attempt=args.attempt, base=args.base, head=args.head)
    if args.from_checks:
        raw = json.loads(args.file.read_text())
        report = from_checks(raw, args.repo, args.task, args.attempt, args.base, args.head)
    else:
        report, digest = load_artifact(args.file, expected)
    if args.output:
        write_report(args.repo, args.output, report, expected)
    print(json.dumps(public_summary(report, expected), ensure_ascii=False, sort_keys=True))


if __name__ == "__main__":
    try:
        main()
    except (ReportError, OSError, KeyError, TypeError, ValueError):
        print('{"status":"FAIL","reason":"INVALID_OR_STALE_REPORT"}', file=sys.stderr)
        sys.exit(1)
