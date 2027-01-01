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
SHARED = frozenset(('cli-replay', 'koekit-tests', 'cli-tests', 'koe-app-tests', 'ios-shared-build',
                    'contracts', 'command-safety', 'credentials', 'swift-credentials', 'python-regressions'))
SUMMARY_PREFIX = 'koe-ci-execution '
SUMMARY_KINDS = {'probe-tests': frozenset(('swift',)),
                 'native-app-build': frozenset(('build', 'static')),
                 'python-native-regressions': frozenset(('python',))}
SUMMARY_STATES = frozenset(('passed', 'failed', 'blocked'))
SUMMARY_DOMAINS = frozenset(('KoeProbeTests',))


class ExecutionSummaryFailure(ValueError):
    """Invalid public receipt. Never embed the offending value in an exception."""


def execution_summary(result):
    """Project verified executor data, never planned domains or private evidence.

    An absent domain receipt on a failed/blocked Swift process is left absent.
    A passed Swift check must carry the actual fresh domain receipt. Build/static
    counts remain execution units, not Swift test counts. Validate every row
    before publishing any successful summary.
    """
    if not isinstance(result, dict):
        raise ExecutionSummaryFailure()
    environment = result.get('environment')
    head = environment.get('head') if isinstance(environment, dict) else None
    status = result.get('status')
    checks = result.get('checks')
    if (not isinstance(head, str) or not re.fullmatch(r'[a-f0-9]{40}', head)
            or not isinstance(status, str) or status not in SUMMARY_STATES
            or not isinstance(checks, list) or not 0 < len(checks) <= len(SUMMARY_KINDS)):
        raise ExecutionSummaryFailure()
    rows, names = [], set()
    for item in checks:
        if not isinstance(item, dict):
            raise ExecutionSummaryFailure()
        name, state, kind = (item.get(key) for key in ('name', 'status', 'kind'))
        if (not isinstance(name, str) or name not in SUMMARY_KINDS or name in names
                or not isinstance(state, str) or state not in SUMMARY_STATES
                or not isinstance(kind, str) or kind not in SUMMARY_KINDS[name]
                or 'exit_code' not in item):
            raise ExecutionSummaryFailure()
        executed, skipped, code = (item.get(key) for key in ('executed', 'skipped', 'exit_code'))
        if (type(executed) is not int or executed < 0
                or type(skipped) is not int or skipped < 0):
            raise ExecutionSummaryFailure()
        # A blocked prerequisite has no process exit. Do not invent exit zero.
        if type(code) is not int and not (code is None and state == 'blocked' and executed == skipped == 0):
            raise ExecutionSummaryFailure()
        if state == 'passed' and (code != 0 or executed == 0 or skipped != 0):
            raise ExecutionSummaryFailure()
        row = dict(name=name, status=state, kind=kind, exit_code=code, executed=executed, skipped=skipped)
        if 'domains' in item:
            domains = item['domains']
            if (kind != 'swift' or not isinstance(domains, dict)
                    or any(not isinstance(domain, str) or domain not in SUMMARY_DOMAINS
                           or type(count) is not int or count < 0 for domain, count in domains.items())):
                raise ExecutionSummaryFailure()
            if state == 'passed' and (not domains or not all(domains.values()) or sum(domains.values()) != executed):
                raise ExecutionSummaryFailure()
            row['domains'] = dict(domains)
        elif kind == 'swift' and state == 'passed':
            raise ExecutionSummaryFailure()
        names.add(name)
        rows.append(row)
    if status == 'passed' and (names != set(SUMMARY_KINDS) or any(row['status'] != 'passed' for row in rows)):
        raise ExecutionSummaryFailure()
    return dict(schema=1, head=head, status=status, checks=rows)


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
        summary = execution_summary(result)
        for row in result.get('timing', []):
            print('koe-ci-timing ' + json.dumps(row, sort_keys=True))
        print(SUMMARY_PREFIX + json.dumps(summary, sort_keys=True))
        print(json.dumps(dict(check='ci-probe-app', status=result['status'],
                              **safe_context(result.get('environment', {})))))
        return 0 if result['status'] == 'passed' else 1
    except ExecutionSummaryFailure:
        print(SUMMARY_PREFIX + '{"schema":1,"status":"blocked","reason":"CI_EXECUTION_SUMMARY_INVALID"}')
        print('{"check":"ci-probe-app","status":"blocked","reason":"CI_EXECUTION_SUMMARY_INVALID"}')
        return 1
    except (OSError, ValueError, TypeError, KeyError, subprocess.SubprocessError):
        print('{"check":"ci-probe-app","status":"blocked","reason":"CI_PLAN_OR_EXECUTION_FAILED"}')
        return 1


if __name__ == '__main__':
    raise SystemExit(main())
