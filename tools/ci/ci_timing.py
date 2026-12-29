"""Safe monotonic command timing and offline Actions cost calculation."""
import argparse
from datetime import datetime
import hashlib
import json
import math
import os
import platform
from pathlib import Path
import re
import subprocess
import sys
import time

STAGES = frozenset(('resolve', 'build', 'test', 'replay', 'check'))
LANES = frozenset(('macos', 'ios', 'prepare', 'probe-app', 'command', 'credentials', 'python', 'fixture'))
CONCLUSIONS = ('success', 'failure', 'cancelled', 'skipped', 'timed_out', 'action_required', 'neutral', 'stale', 'startup_failure')
PATTERNS = {'head': r'[a-f0-9]{40}', 'inputs_sha256': r'[a-f0-9]{64}',
            'run_id': r'[0-9]{1,24}', 'attempt': r'[0-9]{1,8}',
            'os': r'[0-9]+(?:\.[0-9]+){1,2}', 'xcode': r'[0-9]+(?:\.[0-9]+){1,2}',
            'swift': r'[0-9]+(?:\.[0-9]+){1,2}', 'sdk': r'[0-9]+(?:\.[0-9]+){1,2}',
            'python': r'[0-9]+(?:\.[0-9]+){1,2}'}
PATTERNS.update(architecture=r'(?:arm64|x86_64|aarch64|AMD64)', xcode_build=r'[0-9]{2}[A-Z][0-9]{1,6}[a-z]?')


def safe_context(context):
    return {key: value for key, value in context.items() if key in PATTERNS
            and isinstance(value, str) and re.fullmatch(PATTERNS[key], value)}


def input_digest(repo):
    root = Path(repo).resolve()
    paths = [*root.glob('apps/apple/*/Package.swift'), *root.glob('apps/apple/*/Package.resolved'),
             *root.glob('tools/ci/*.py'), root / 'tools/ci/apple_ci.sh', root / 'apps/apple/project.yml']
    digest = hashlib.sha256()
    for path in sorted(paths):
        if path.is_symlink() or any(parent.is_symlink() for parent in path.parents if parent != root and root in parent.parents):
            raise ValueError('UNSAFE_TIMING_INPUT')
        if path.is_file():
            digest.update(str(path.relative_to(root)).encode() + b'\0')
            digest.update(hashlib.sha256(path.read_bytes()).digest())
    return digest.hexdigest()


def timed_run(argv, *, stage, lane, context=None, run=subprocess.run,
              clock=time.monotonic, emit=None, **kwargs):
    if stage not in STAGES or lane not in LANES:
        raise ValueError('INVALID_TIMING_STAGE')
    start = clock()
    code = 125
    try:
        result = run(argv, **kwargs)
        code = result.returncode
        return result
    finally:
        elapsed = clock() - start
        if not math.isfinite(elapsed) or elapsed < 0:
            raise ValueError('INVALID_MONOTONIC_CLOCK')
        row = dict(schema=1, stage=stage, lane=lane, duration_seconds=elapsed,
                   exit_code=code, **safe_context(context or {}))
        if emit is not None:
            emit(row)


def command_stage(argv):
    if '-resolvePackageDependencies' in argv or 'resolve' in argv:
        return 'resolve'
    if 'test' in argv or 'unittest' in argv:
        return 'test'
    if 'build' in argv or any(Path(str(p)).name in ('clang', 'swiftc', 'xcodegen') for p in argv[:1]):
        return 'build'
    return 'check'


def measured(run, *, context, emit, lane='probe-app'):
    def execute(argv, **kwargs):
        return timed_run(argv, stage=command_stage(argv), lane=lane,
                         context=context, emit=emit, run=run, **kwargs)
    return execute


def actions_cost(jobs, *, run_created_at):
    """Consume downloaded Actions job JSON offline; never fetch or infer queue."""
    def timestamp(value):
        if not isinstance(value, str):
            raise ValueError('TIMESTAMP_MISSING')
        parsed = datetime.fromisoformat(value.replace('Z', '+00:00'))
        if parsed.tzinfo is None:
            raise ValueError('TIMESTAMP_ZONE_MISSING')
        return parsed.timestamp()
    created = timestamp(run_created_at)
    rows = []
    for job in jobs:
        queued, started, ended = (timestamp(job.get(k)) for k in ('created_at', 'started_at', 'completed_at'))
        if not created <= queued <= started <= ended:
            raise ValueError('TIMESTAMP_ORDER_INVALID')
        if job.get('conclusion') not in CONCLUSIONS:
            raise ValueError('JOB_CONCLUSION_UNAVAILABLE')
        labels = job.get('labels', [])
        macos = any(isinstance(label, str) and ('macos' in label.lower() or label == 'macOS') for label in labels)
        rows.append(dict(queue_seconds=started - queued, execution_seconds=ended - started,
                         completed=ended, macos=macos, conclusion=job.get('conclusion')))
    if not rows:
        raise ValueError('NO_JOB_TIMING')
    return dict(job_samples=len(rows), group_wall_seconds=max(r['completed'] for r in rows) - created,
                summed_queue_seconds=sum(r['queue_seconds'] for r in rows),
                summed_execution_seconds=sum(r['execution_seconds'] for r in rows),
                runner_minutes=sum(r['execution_seconds'] for r in rows) / 60,
                macos_runner_minutes=sum(r['execution_seconds'] for r in rows if r['macos']) / 60,
                conclusions={state: sum(r['conclusion'] == state for r in rows)
                             for state in CONCLUSIONS})


def private_log(path, text):
    flags = os.O_WRONLY | os.O_CREAT | os.O_TRUNC | getattr(os, 'O_NOFOLLOW', 0)
    fd = os.open(path, flags, 0o600)
    with os.fdopen(fd, 'w') as stream:
        stream.write(text)


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest='action', required=True)
    execute = sub.add_parser('run')
    execute.add_argument('--stage', choices=sorted(STAGES), required=True)
    execute.add_argument('--lane', choices=sorted(LANES), required=True)
    execute.add_argument('--log', type=Path, required=True)
    execute.add_argument('--stdout-log', type=Path)
    for key in ('head', 'os', 'xcode', 'swift', 'sdk'):
        execute.add_argument('--' + key, required=True)
    execute.add_argument('--xcode-build', default='')
    execute.add_argument('command', nargs=argparse.REMAINDER)
    cost = sub.add_parser('actions-cost')
    cost.add_argument('--jobs', type=Path, required=True)
    cost.add_argument('--created-at', required=True)
    args = parser.parse_args(argv)
    try:
        if args.action == 'actions-cost':
            value = json.loads(args.jobs.read_text())
            print(json.dumps(actions_cost(value['jobs'] if isinstance(value, dict) else value,
                                          run_created_at=args.created_at), sort_keys=True))
            return 0
        command = args.command[1:] if args.command[:1] == ['--'] else args.command
        if not command:
            raise ValueError('COMMAND_REQUIRED')
        context = {k: getattr(args, k) for k in ('head', 'os', 'xcode', 'swift', 'sdk')}
        context.update(architecture=platform.machine(), xcode_build=args.xcode_build)
        context.update(python='.'.join(map(str, sys.version_info[:3])), inputs_sha256=input_digest(Path.cwd()),
                       run_id=os.environ.get('GITHUB_RUN_ID', ''), attempt=os.environ.get('GITHUB_RUN_ATTEMPT', ''))
        if not {'head', 'os', 'xcode', 'swift', 'sdk', 'inputs_sha256'} <= set(safe_context(context)):
            raise ValueError('TIMING_CONTEXT_REQUIRED')
        result = timed_run(command, stage=args.stage, lane=args.lane, context=context,
                           run=subprocess.run, capture_output=True, text=True,
                           emit=lambda row: print('koe-ci-timing ' + json.dumps(row, sort_keys=True)))
        private_log(args.log, result.stdout + result.stderr)
        if args.stdout_log:
            private_log(args.stdout_log, result.stdout)
        return result.returncode if result.returncode >= 0 else 128 - result.returncode
    except (OSError, ValueError, TypeError, KeyError, subprocess.SubprocessError):
        print('{"check":"ci-timing","passed":false,"reason":"TIMING_OR_COMMAND_FAILED"}')
        return 125


if __name__ == '__main__':
    raise SystemExit(main())
