"""CI-only owners; the full local check.py plan and receipt contract stay intact."""
import argparse
import json
import os
import platform
from pathlib import Path
import re
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / '.agents/skills/koe-delegator/scripts'))
import check as local_check
from ci_timing import input_digest, measured, safe_context
from apple_environment import tool_environment

NATIVE_CLASSES = ('test_pr7_native.NativeLauncherTests', 'test_pr7_builders.BuilderIntegrationTests')
SHARED = frozenset(('cli-replay', 'koekit-tests', 'cli-tests', 'ios-shared-build',
                    'contracts', 'command-safety', 'credentials', 'swift-credentials', 'python-regressions'))


def plan_checks(repo, tools=None, python=sys.executable):
    plan = local_check.plan_checks(repo, 'apple', python, tools=tools)
    plan['profile'] = 'ci-probe-app'
    # Preserve other future explicitly planned prerequisites, rather than silently
    # stripping unknown host preparation rows during subsequent serial integration.
    plan['checks'] = [item for item in plan['checks'] if item['name'] not in SHARED]
    for item in plan['checks']:
        if item['name'] == 'probe-tests':
            item['required_domains'] = ['KoeProbeTests']
    plan['checks'].append(local_check.command('python-native-regressions',
                          [python, '-B', '-m', 'unittest', *NATIVE_CLASSES, '-v'], 'python'))
    return plan


def prepare_test_helpers(repo, logs, *, run=local_check.invoke, locations=()):
    """Consume an already integrated prerequisite contract; never copy its code.

    This owner is P1, before Kit/Store/CLI test execution, not the Probe/App wrapper.
    A half-integrated future host fails closed instead of accepting a stale binary.
    """
    repo, logs = Path(repo), Path(logs)
    support = repo / 'apps/apple/KoeKit/Tests/KoeStoreTests/PR46RegressionSupport.swift'
    host = repo / 'apps/apple/KoeCLI/Tests/KoeCLITests/PR46FailureHost.swift'
    if any(p.exists() or p.is_symlink() for p in (support, host)):
        bootstrap = repo / 'tools/ci/prepare_pr46_host.py'
        if any(not p.is_file() or p.is_symlink() for p in (support, host, bootstrap)):
            raise ValueError('PR46_HOST_BOOTSTRAP_REQUIRED')
        argv = [sys.executable, '-B', str(bootstrap), '--repo', str(repo), '--build',
                '--logs', str(logs), *locations]
        process = run(argv, cwd=repo, env=tool_environment())
        local_check.private_log(logs / 'ci-pr46-prerequisite.log', process)
        if process.returncode:
            raise ValueError('PR46_HOST_PREREQUISITE_FAILED')
    # C5's preparation interface has not been integrated in this starting tree.
    # Do not guess its binary path or accept an old default .build artifact.
    manifests = (repo / 'apps/apple/KoeKit/Package.swift', repo / 'apps/apple/KoeCLI/Package.swift')
    if any(p.is_file() and 'RetentionProcessHarness' in p.read_text() for p in manifests):
        raise ValueError('RETENTION_HARNESS_INTEGRATION_REQUIRED')


def _context(repo, run):
    context = dict(python='.'.join(map(str, sys.version_info[:3])), inputs_sha256=input_digest(repo),
                   architecture=platform.machine(),
                   run_id=os.environ.get('GITHUB_RUN_ID', ''), attempt=os.environ.get('GITHUB_RUN_ATTEMPT', ''))
    commands = [('head', ['git', 'rev-parse', 'HEAD']), ('os', ['sw_vers', '-productVersion']),
                ('xcode', ['xcodebuild', '-version']), ('swift', ['swift', '--version']),
                ('sdk', ['xcrun', '--sdk', 'macosx', '--show-sdk-version'])]
    for key, argv in commands:
        result = run(argv, cwd=repo, timeout=30)
        if result.returncode:
            raise ValueError('TOOLCHAIN_METADATA_UNAVAILABLE')
        value = result.stdout.strip()
        if key == 'xcode':
            build = re.search(r'Build version\s+([0-9]{2}[A-Z][0-9]{1,6}[a-z]?)\b', value)
            if build:
                context['xcode_build'] = build.group(1)
        if key in ('xcode', 'swift'):
            expression = r'Xcode\s+(\d+\.\d+(?:\.\d+)?)' if key == 'xcode' else r'Swift version\s+(\d+\.\d+(?:\.\d+)?)'
            match = re.search(expression, value)
            value = match.group(1) if match else ''
        context[key] = value
    clean = safe_context(context)
    if not {'head', 'os', 'xcode', 'swift', 'sdk'} <= set(clean):
        raise ValueError('TOOLCHAIN_METADATA_INVALID')
    return clean


def real_run(plan, *, strict_26=True, run=local_check.invoke, log_root=None):
    repo = Path(plan['repo'])
    if plan['status'] != 'ready':
        return plan
    rows = []
    context = _context(repo, run)
    timed = measured(run, context=context, emit=rows.append)
    precheck = timed(['bash', str(repo / 'tools/ci/apple_ci.sh'), 'check-macos'], cwd=repo)
    if precheck.returncode:
        return dict(plan, status='blocked', issues=['CI_APPLE_ENVIRONMENT_REQUIRED'], checks=[], timing=rows)

    def execute(argv, **kwargs):
        if all(klass in argv for klass in NATIVE_CLASSES):
            kwargs['cwd'] = repo / 'tests'
        return timed(argv, **kwargs)

    result = local_check.real_run(plan, strict_26=strict_26, run=execute, log_root=log_root)
    if result.get('environment', {}).get('head') != context['head']:
        result.update(status='blocked', issues=['CHECKED_HEAD_CHANGED'])
    result['timing'] = rows
    return result


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--repo', type=Path, default=Path.cwd())
    parser.add_argument('--output', type=Path, default=Path('.koe-evidence/ci-apple.json'))
    parser.add_argument('--strict-26', action='store_true')
    parser.add_argument('--plan-only', action='store_true')
    parser.add_argument('--prepare-test-helpers', action='store_true')
    parser.add_argument('--logs', type=Path)
    for name in ('cache-path', 'config-path', 'security-path'):
        parser.add_argument('--' + name)
    args = parser.parse_args(argv)
    try:
        repo = args.repo.resolve()
        if args.prepare_test_helpers:
            if args.logs is None or not args.logs.is_dir() or args.logs.is_symlink():
                raise ValueError('HELPER_LOG_ROOT_REQUIRED')
            locations = []
            for name in ('cache-path', 'config-path', 'security-path'):
                value = getattr(args, name.replace('-', '_'))
                if value:
                    locations.extend(['--' + name, value])
            prepare_test_helpers(repo, args.logs, locations=locations)
            print('{"check":"ci-test-helpers","status":"passed"}')
            return 0
        plan = plan_checks(repo)
        if args.plan_only:
            print(json.dumps(dict(profile=plan['profile'], status=plan['status'],
                                  checks=[dict(name=i['name'], kind=i.get('count')) for i in plan['checks']]), sort_keys=True))
            return 0 if plan['status'] == 'ready' else 1
        # CI execution always enforces strict 26, even if a caller omits the flag.
        local_check.output_relative(repo, args.output)
        result = real_run(plan, strict_26=True)
        local_check.write_output(repo, args.output, json.dumps(result, sort_keys=True))
        for row in result.get('timing', []):
            print('koe-ci-timing ' + json.dumps(row, sort_keys=True))
        print(json.dumps(dict(check='ci-probe-app', status=result['status'],
                              **safe_context(result.get('environment', {})))))
        return 0 if result['status'] == 'passed' else 1
    except (OSError, ValueError, TypeError, KeyError, subprocess.SubprocessError):
        print('{"check":"ci-probe-app","status":"blocked","reason":"CI_PLAN_OR_EXECUTION_FAILED"}')
        return 1


if __name__ == '__main__':
    raise SystemExit(main())
