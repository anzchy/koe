"""Failclosed CI scope and current-checkout final status. Policies are data only."""
import argparse
import fnmatch
import json
import os
from pathlib import Path, PurePosixPath
import re
import subprocess

LANES = frozenset(('python', 'macos', 'ios', 'probe', 'app', 'command', 'credentials'))
POLICY_PATH = 'tools/ci/ci_scope_rules.json'
SHA = re.compile(r'[a-f0-9]{40}\Z')
P1_JOBS = {'python-contracts': ('python',), 'swift-macos': ('macos',),
           'swift-ios': ('ios',), 'command-safety': ('command',),
           'credential-safety': ('credentials',)}
DELEGATOR_JOBS = {'inspect': ('python',), 'apple-probe': ('probe', 'app')}


def valid_path(path):
    return (isinstance(path, str) and bool(path) and len(path) <= 4096
            and not any(ord(c) < 32 or ord(c) == 127 for c in path)
            and '\\' not in path and not path.startswith('/')
            and all(p not in ('', '.', '..') for p in path.split('/'))
            and str(PurePosixPath(path)) == path)


def policy_valid(policy):
    if not isinstance(policy, dict) or type(policy.get('version')) is not int or policy['version'] != 1:
        return False
    rules = policy.get('rules')
    if not isinstance(rules, list) or not rules or len(rules) > 256:
        return False
    for rule in rules:
        if not isinstance(rule, dict) or not valid_path(rule.get('glob')):
            return False
        lanes = rule.get('lanes')
        if (not isinstance(lanes, list) or not lanes or any(not isinstance(n, str) for n in lanes)
                or len(lanes) != len(set(lanes)) or not set(lanes) <= LANES):
            return False
    return True


def sensitive(path):
    # Even an erroneous narrowing rule cannot suppress executable/transitive inputs.
    return path.startswith(('apps/', 'tools/', 'tests/', 'contracts/', '.github/', '.agents/'))


def classify(paths, *, base_policy, head_policy, comparison_ok=True):
    if (comparison_ok is not True or not isinstance(paths, (list, tuple)) or not paths
            or not all(valid_path(p) for p in paths)
            or not policy_valid(base_policy) or not policy_valid(head_policy)):
        return {'lanes': sorted(LANES)}
    selected = {'credentials'}
    for path in paths:
        if sensitive(path):
            return {'lanes': sorted(LANES)}
        for policy in (base_policy, head_policy):
            matches = [rule for rule in policy['rules'] if fnmatch.fnmatchcase(path, rule['glob'])]
            if not matches:
                return {'lanes': sorted(LANES)}
            for rule in matches:
                selected.update(rule['lanes'])
    return {'lanes': sorted(selected)}


def invoke(argv, **kwargs):
    return subprocess.run(argv, text=True, capture_output=True, timeout=60, check=False, **kwargs)


def _git(repo, args, run):
    completed = run(['git', *args], cwd=repo)
    if completed.returncode or not isinstance(completed.stdout, str) or len(completed.stdout) > 4 * 1024 * 1024:
        raise ValueError('GIT_COMPARISON_FAILED')
    return completed.stdout


def _policy(text):
    def unique(pairs):
        out = {}
        for key, value in pairs:
            if key in out:
                raise ValueError('DUPLICATE_POLICY_FIELD')
            out[key] = value
        return out
    result = json.loads(text, object_pairs_hook=unique)
    if not policy_valid(result):
        raise ValueError('INVALID_POLICY')
    return result


def classify_git(repo, *, base, head, run=invoke):
    failed = dict(head=head, lanes=sorted(LANES), comparison_ok=False, reason='comparison_failed')
    try:
        if not isinstance(head, str) or not SHA.fullmatch(head) or not isinstance(base, str) or not SHA.fullmatch(base):
            return failed
        ancestor = _git(repo, ['merge-base', base, head], run).strip()
        if not SHA.fullmatch(ancestor):
            return failed
        # No rename collapsing: old deletions and new additions are both inputs.
        raw = _git(repo, ['diff', '--no-ext-diff', '--no-textconv', '--name-only', '-z', '--no-renames', ancestor, head, '--'], run)
        if raw and not raw.endswith('\0'):
            return failed
        paths = raw[:-1].split('\0') if raw else []
        if not all(valid_path(p) for p in paths):
            return failed
        # Bootstrap policy additions/removals need no missing old policy to pass:
        # an independently valid diff of policy code/data always selects full.
        if any(p in (POLICY_PATH, 'tools/ci/ci_scope.py') for p in paths):
            return dict(head=head, lanes=sorted(LANES), comparison_ok=True, reason='policy_changed')
        old = _policy(_git(repo, ['show', f'{base}:{POLICY_PATH}'], run))
        new = _policy(_git(repo, ['show', f'{head}:{POLICY_PATH}'], run))
        out = classify(paths, base_policy=old, head_policy=new)
        return dict(out, head=head, comparison_ok=True, reason='classified')
    except (OSError, ValueError, TypeError, subprocess.SubprocessError):
        return failed


def final_status(plan, results, *, head):
    if (not isinstance(plan, dict) or not isinstance(results, dict) or not isinstance(head, str)
            or not SHA.fullmatch(head) or plan.get('head') != head or plan.get('comparison_ok') is not True):
        return False
    lanes = plan.get('lanes')
    if (not isinstance(lanes, list) or not lanes or any(not isinstance(n, str) for n in lanes)
            or len(lanes) != len(set(lanes)) or not set(lanes) <= LANES):
        return False
    return all(isinstance(results.get(lane), dict) and results[lane].get('head') == head
               and results[lane].get('result') == 'success' for lane in lanes)


def workflow_status(needs, scope, *, head, workflow):
    """Reduce actual Actions needs, never a cached report or synthesized success."""
    if workflow not in ('p1', 'delegator') or not isinstance(scope, dict):
        return False
    lanes = scope.get('lanes')
    if (not isinstance(lanes, list) or not lanes or any(not isinstance(n, str) for n in lanes)
            or len(lanes) != len(set(lanes)) or not set(lanes) <= LANES
            or 'credentials' not in lanes or scope.get('head') != head or scope.get('comparison_ok') is not True):
        return False
    mapping = P1_JOBS if workflow == 'p1' else DELEGATOR_JOBS
    classifier = 'changes' if workflow == 'p1' else 'inspect'
    expected = set(mapping) | {classifier}
    if not isinstance(needs, dict) or set(needs) != expected:
        return False
    row = needs[classifier]
    if (not isinstance(row, dict) or not isinstance(row.get('outputs'), dict) or row.get('result') != 'success'
            or row.get('outputs', {}).get('head') != head):
        return False
    selected = set(scope.get('lanes', [])) if isinstance(scope, dict) else set()
    owned = selected & set(n for lanes in mapping.values() for n in lanes)
    if workflow == 'delegator':
        owned.add('python')  # skills tests run on every event in inspect
    plan = dict(scope, lanes=sorted(owned))
    results = {}
    for job, lanes in mapping.items():
        item = needs[job]
        if not isinstance(item, dict) or not isinstance(item.get('outputs', {}), dict):
            return False
        for lane in lanes:
            results[lane] = dict(result=item.get('result'), head=item.get('outputs', {}).get('head'))
    return final_status(plan, results, head=head)


def event_scope(repo, *, event, base, expected_head, run=invoke):
    checked = _git(repo, ['rev-parse', 'HEAD'], run).strip()
    if not SHA.fullmatch(checked) or checked != expected_head:
        raise ValueError('CHECKOUT_HEAD_MISMATCH')
    # push.before is only the previous tip, not an accepted baseline. A docs push
    # can cancel an earlier code run, so every integration push rechecks the tree.
    if event in ('workflow_dispatch', 'push'):
        return dict(head=checked, lanes=sorted(LANES), comparison_ok=True, reason='full_event')
    if event != 'pull_request':
        return dict(head=checked, lanes=sorted(LANES), comparison_ok=False, reason='unknown_event')
    return classify_git(repo, base=base, head=checked, run=run)


def emit_outputs(scope):
    values = {'head': scope['head'], 'scope': json.dumps(scope, separators=(',', ':')),
              **{lane: str(lane in scope['lanes']).lower() for lane in LANES},
              'apple': str(bool(set(scope['lanes']) & {'probe', 'app'})).lower()}
    destination = os.environ.get('GITHUB_OUTPUT')
    if destination:
        with open(destination, 'a') as stream:
            for key, value in values.items():
                stream.write(f'{key}={value}\n')


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('action', choices=('classify', 'final', 'attest'))
    parser.add_argument('--workflow', choices=('p1', 'delegator'), default='p1')
    args = parser.parse_args(argv)
    try:
        repo = Path.cwd()
        head = os.environ.get('EXPECTED_HEAD', '')
        if args.action == 'classify':
            scope = event_scope(repo, event=os.environ.get('CI_EVENT', ''),
                                base=os.environ.get('CI_BASE', ''), expected_head=head, run=invoke)
            emit_outputs(scope)
            print(json.dumps(scope, sort_keys=True))
            return 0 if scope['comparison_ok'] else 1
        checked = _git(repo, ['rev-parse', 'HEAD'], invoke).strip()
        if not SHA.fullmatch(checked) or checked != head:
            raise ValueError('CHECKOUT_HEAD_MISMATCH')
        if args.action == 'attest':
            emit_outputs(dict(head=checked, lanes=[], comparison_ok=True))
            return 0
        needs = json.loads(os.environ.get('CI_NEEDS', 'null'))
        scope = json.loads(os.environ.get('CI_SCOPE', 'null'))
        passed = workflow_status(needs, scope, head=checked, workflow=args.workflow)
        print(json.dumps(dict(check='scoped-final-status', head=checked, passed=passed)))
        return 0 if passed else 1
    except (OSError, ValueError, TypeError, KeyError, AttributeError, subprocess.SubprocessError):
        print('{"check":"ci-scope","passed":false,"reason":"SCOPE_OR_HEAD_UNAVAILABLE"}')
        return 1


if __name__ == '__main__':
    raise SystemExit(main())
