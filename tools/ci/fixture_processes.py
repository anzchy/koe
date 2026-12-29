"""Optional reporting fixture pilot. CI keeps its serial route until measured."""
import argparse
import ast
from collections import Counter
import json
import os
from pathlib import Path
import re
import signal
import subprocess
import sys
import time

ROOT = Path(__file__).resolve().parents[2]


def worker_count(workers):
    if type(workers) is not int or workers not in (1, 2):
        raise ValueError('FIXTURE_WORKERS_MUST_BE_ONE_OR_TWO')
    return workers


def plan_cases(repo, workers=2):
    source = Path(repo) / 'tests/test_ci_swift_reports.py'
    if source.is_symlink():
        raise ValueError('UNSAFE_FIXTURE_SOURCE')
    tree = ast.parse(source.read_text())
    klass = next(n for n in tree.body if isinstance(n, ast.ClassDef)
                 and n.name == 'SwiftReportingIntegrationTests')
    cases = ['test_ci_swift_reports.SwiftReportingIntegrationTests.' + method.name
             for method in klass.body if isinstance(method, ast.FunctionDef)
             and method.name.startswith('test_')]
    if not cases or len(set(cases)) != len(cases):
        raise ValueError('FIXTURE_INVENTORY_INVALID')
    return dict(cases=cases, workers=worker_count(workers), isolation='process', nested_workers=1)


def summarize(ids, rows):
    valid = (isinstance(ids, list) and bool(ids) and all(isinstance(i, str) for i in ids)
             and len(set(ids)) == len(ids) and isinstance(rows, list)
             and all(isinstance(r, dict) and isinstance(r.get('id'), str) for r in rows))
    if not valid:
        return dict(passed=False, executed=0, results=rows)
    valid = Counter(ids) == Counter(r['id'] for r in rows)
    valid = valid and all(type(r.get('exit_code')) is int and r['exit_code'] == 0
                          and type(r.get('tests')) is int and r['tests'] > 0
                          and type(r.get('skipped')) is int and r['skipped'] == 0
                          and r.get('outcome', 'passed') == 'passed' for r in rows)
    executed = sum(r.get('tests', 0) for r in rows if type(r.get('tests')) is int and r['tests'] > 0)
    return dict(passed=valid, executed=executed, results=rows)


def _result(case, process, started):
    stdout, stderr = process.communicate(timeout=900)
    text = (stdout or '') + (stderr or '')
    matches = re.findall(r'^Ran (\d+) tests? in [^\n]+$', text, re.MULTILINE)
    skips = re.findall(r'\bskipped=(\d+)', text)
    verdicts = re.findall(r'^(OK|FAILED)(?: \([^\n]*\))?\s*$', text, re.MULTILINE)
    finished = len(verdicts) == 1
    count = int(matches[0]) if len(matches) == 1 and finished else 0
    # One ID means exactly one unittest method; reject unexpected nested discovery.
    if count != 1:
        count = 0
    return dict(id=case, exit_code=process.returncode, tests=count,
                skipped=sum(map(int, skips)), outcome='passed' if finished and verdicts[0] == 'OK' else 'failed',
                observed_elapsed_seconds=time.monotonic() - started)


def run_cases(ids, workers=2, popen=subprocess.Popen):
    pilot_started = time.monotonic()
    worker_count(workers)
    if (not isinstance(ids, list) or not ids
            or not all(isinstance(i, str) and re.fullmatch(r'[A-Za-z_]\w*(?:\.[A-Za-z_]\w*)+', i) for i in ids)
            or len(ids) != len(set(ids))):
        raise ValueError('FIXTURE_CASES_INVALID')
    waiting = iter(ids)
    active = []
    rows = []
    exhausted = False
    try:
        while active or not exhausted:
            while len(active) < workers and not exhausted:
                case = next(waiting, None)
                if case is None:
                    exhausted = True
                    break
                process = popen([sys.executable, '-B', '-m', 'unittest', case, '-v'],
                                cwd=ROOT / 'tests', stdout=subprocess.PIPE,
                                stderr=subprocess.PIPE, text=True, start_new_session=True)
                active.append((case, process, time.monotonic()))
            if active:
                case, process, started = active[0]
                rows.append(_result(case, process, started))
                active.pop(0)
    finally:
        # Interrupt/spawn failure cannot leave native children running in the background.
        for _, process, _ in active:
            pid = getattr(process, 'pid', None)
            if os.name == 'posix' and type(pid) is int and pid > 0:
                # Kill the worker's isolated session group, including a Swift
                # grandchild. Killing only Python would orphan native builds.
                try:
                    os.killpg(pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
            elif process.poll() is None:
                process.kill()
            process.communicate()
    result = summarize(ids, rows)
    result['wall_seconds'] = time.monotonic() - pilot_started
    return result


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--workers', type=int, choices=(1, 2), default=1)
    parser.add_argument('--plan-only', action='store_true')
    args = parser.parse_args(argv)
    try:
        plan = plan_cases(ROOT, args.workers)
        out = plan if args.plan_only else run_cases(plan['cases'], plan['workers'])
        print(json.dumps(out, sort_keys=True))
        return 0 if args.plan_only or out['passed'] else 1
    except (OSError, ValueError, StopIteration, KeyboardInterrupt, subprocess.SubprocessError):
        print('{"passed":false,"reason":"FIXTURE_PILOT_FAILED"}')
        return 1


if __name__ == '__main__':
    raise SystemExit(main())
