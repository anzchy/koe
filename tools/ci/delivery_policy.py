#!/usr/bin/env python3
"""Read-only delivery policy. Routing assurance is not root delivery authorization."""
import argparse
import copy
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
from urllib.parse import quote

REPOSITORY = 'anzchy/koe'
REPOSITORY_ID = 1508416771
NODE_ID = 'R_kgDOWeidAw'
ALIASES = (REPOSITORY, 'anzchy/getseed-app')
POLICY_PATH = 'docs/agents/delivery-policy.json'
RUNNER_PATH = 'tools/ci/delivery_policy.py'
SHA = re.compile(r'^[0-9a-f]{40}$')
SOURCES = {'github_repo_ref', 'ls_remote_symref'}


def sha(value):
    return isinstance(value, str) and bool(SHA.fullmatch(value))


def text(value):
    return isinstance(value, str) and 0 < len(value) <= 512 and not any(ord(c) < 32 or ord(c) == 127 for c in value)


def ref(value):
    return (text(value) and value not in {'HEAD', '@'} and not value.startswith(('-', '/', '.'))
            and not value.endswith(('/', '.', '.lock')) and not any(c.isspace() for c in value)
            and not any(s in value for s in ('..', '@{', '//', '~', '^', ':', '?', '*', '[', '\\'))
            and not any(p.startswith('.') or p.endswith('.lock') for p in value.split('/')))


def valid_default(value):
    return (isinstance(value, dict) and set(value) == {'name','sha','source'} and ref(value.get('name')) and sha(value.get('sha'))
            and isinstance(value.get('source'), str) and value['source'] in SOURCES)


def valid_policy(value):
    if not (isinstance(value, dict) and type(value.get('schema')) is int and value['schema'] == 1
            and type(value.get('version')) is int and value['version'] == 1
            and value.get('repository') == REPOSITORY and isinstance(value.get('legacy'), list)):
        return False
    numbers, identities = set(), set()
    for item in value['legacy']:
        if not (isinstance(item, dict) and item.get('repository') == REPOSITORY
                and type(item.get('pr')) is int and item['pr'] > 0
                and text(item.get('registration_id')) and ref(item.get('head_ref'))
                and ref(item.get('base_ref')) and sha(item.get('anchor'))):
            return False
        if item['pr'] in numbers or item['registration_id'] in identities:
            return False
        numbers.add(item['pr']); identities.add(item['registration_id'])
    return True


def valid_registration(value):
    return (isinstance(value, dict) and type(value.get('schema')) is int and value['schema'] == 1
            and type(value.get('policy_version')) is int and value['policy_version'] == 1
            and isinstance(value.get('mode'), str) and value['mode'] in {'short', 'legacy'} and value.get('repository') == REPOSITORY
            and text(value.get('registration_id')) and ref(value.get('ticket_branch'))
            and ref(value.get('expected_target')) and valid_default(value.get('default'))
            and ('fixed_head' not in value or sha(value['fixed_head']))
            and ('starting_point' not in value or sha(value['starting_point']))
            and (value['mode'] != 'legacy' or sha(value.get('anchor'))))


EVALUATION_PHASES = frozenset({'register', 'dispatch', 'pr', 'routing', 'restore'})
RECEIPT_PHASES = EVALUATION_PHASES | {'collection', 'policy_source', 'invalid'}


def safe_phase(value):
    return value if isinstance(value, str) and value in RECEIPT_PHASES else 'invalid'


def phase_assurance(phase):
    return {'register': 'root_work', 'dispatch': 'root_work', 'pr': 'root_policy',
            'routing': 'routing'}.get(safe_phase(phase), 'none')


def receipt(status, issues=(), assurance='root_policy', *, phase=None, **values):
    if phase is None:
        phase = {'root_policy': 'pr', 'root_work': 'dispatch', 'routing': 'routing',
                 'collection': 'collection', 'policy_source': 'policy_source'}.get(assurance, 'invalid')
    if safe_phase(phase) == 'invalid' and status == 'pass':
        status, issues, assurance = 'blocked', ['invalid_phase'], 'none'
    result = dict(schema=1, status=status, phase=safe_phase(phase), assurance=assurance,
                  issues=sorted(set(issues)), **values)
    if assurance == 'none' or status in {'bootstrap_required', 'not_applicable', 'legacy_recoverable'}:
        result.update(assurance='none', formal=False)
    return result


def at_phase(result, phase):
    """Label early collector/source failures with the consumer's validated stage."""
    if not isinstance(phase, str) or phase not in EVALUATION_PHASES:
        return receipt('blocked', ['invalid_phase'], 'none', phase='invalid')
    value = copy.deepcopy(result)
    value['phase'] = safe_phase(phase)
    if phase == 'restore' and value.get('status') == 'pass':
        value['status'] = 'legacy_recoverable'
    if phase == 'restore' or value.get('status') in {'bootstrap_required', 'not_applicable', 'legacy_recoverable'}:
        value.update(assurance='none', formal=False)
    else:
        value['assurance'] = phase_assurance(phase)
    return value


def is_final_policy_pass(value, *, head, base):
    """Final consumer guard; this is no substitute for review or merge authority."""
    return (isinstance(value, dict) and sha(head) and sha(base)
            and value.get('status') == 'pass' and value.get('issues') == []
            and value.get('phase') == 'pr' and value.get('assurance') == 'root_policy'
            and value.get('formal') is not False
            and value.get('source_head') == head and value.get('base_sha') == base)


def route_registration(facts, accepted):
    """CI projection has no claim to possess a local RunStore identity."""
    pr = facts.get('pr') if isinstance(facts.get('pr'), dict) else {}
    matches = [e for e in accepted['legacy'] if e['pr'] == pr.get('number')
               and e['head_ref'] == pr.get('head_ref') and e['base_ref'] == pr.get('base_ref')]
    default = facts.get('default') if isinstance(facts.get('default'), dict) else {}
    if matches:
        e = matches[0]
        return dict(schema=1, policy_version=accepted['version'], mode='legacy',
                    repository=REPOSITORY, registration_id=e['registration_id'],
                    ticket_branch=e['head_ref'], expected_target=e['base_ref'],
                    anchor=e['anchor'], default=copy.deepcopy(default))
    return dict(schema=1, policy_version=accepted['version'], mode='short', repository=REPOSITORY,
                registration_id='ci-routing-only', ticket_branch=pr.get('head_ref'),
                expected_target=(default or {}).get('name'), default=copy.deepcopy(default))


def evaluate(registration, facts, accepted_policy, *, phase='pr', candidate_policy=None, continuation_verified=False, use_local_head=True):
    """Pure policy decision; candidate_policy can never grant an exception.

    root_policy checks snapshot/evidence bindings; root's existing review/device/
    authorization gates remain separate. routing deliberately cannot check them.
    """
    if not isinstance(phase, str) or phase not in EVALUATION_PHASES:
        return receipt('blocked', ['invalid_phase'], 'none', phase='invalid')
    assurance = phase_assurance(phase)
    def reply(status, issues=(), **values):
        return receipt(status, issues, assurance, phase=phase, **values)
    work = phase in {'register', 'dispatch'}
    local_work = work and use_local_head is True
    if not valid_policy(accepted_policy):
        return reply('blocked', ['accepted_policy_unavailable'])
    if phase == 'restore':
        return reply('legacy_recoverable') if registration == {} or valid_registration(registration) else reply('blocked', ['invalid_registration'])
    if not isinstance(facts, dict):
        return reply('blocked', ['facts_unavailable'])
    if phase == 'routing':
        registration = route_registration(facts, accepted_policy)
    if not valid_registration(registration):
        return reply('blocked', ['invalid_registration'])
    r, f, p = registration, facts, accepted_policy
    issues = []
    if r['policy_version'] != p['version']:
        issues.append('policy_version_changed')
    if f.get('repository') != REPOSITORY or f.get('verified_repository') is not True:
        issues.append('repository_unverified')
    raw_default = f.get('default')
    live = raw_default if isinstance(raw_default, dict) else None
    if not valid_default(live):
        issues.append('default_ref_unavailable')
    elif r['mode'] == 'short' and r['default'] != live:
        issues.append('default_snapshot_changed')
    if r['mode'] == 'short' and r['expected_target'] != r['default']['name']:
        issues.append('target_not_default')
    if f.get('branch_used') is not False:
        issues.append('branch_history_unavailable_or_reused')
    if f.get('objects_available') is not True:
        issues.append('objects_unavailable')
    raw_pr = f.get('pr')
    pr = raw_pr if isinstance(raw_pr, dict) or raw_pr is None else {}
    if raw_pr is not None and not isinstance(raw_pr, dict):issues.append('invalid_pr')
    require_pr = phase in {'pr', 'routing'}
    if pr is None:
        if require_pr:
            issues.append('pr_required')
    elif not isinstance(pr, dict):
        issues.append('invalid_pr')
    else:
        if type(pr.get('number')) is not int or pr['number'] < 1 or pr.get('state') != 'OPEN':
            issues.append('pr_not_open')
        if pr.get('head_ref') != r['ticket_branch'] or pr.get('base_ref') != r['expected_target']:
            issues.append('pr_refs_changed')
        if not sha(pr.get('head_sha')):
            issues.append('source_head_unavailable')
        if f.get('source_head') is not None and pr.get('head_sha') != f['source_head']:
            issues.append('pr_source_changed')
    source = f.get('source_head') or (pr or {}).get('head_sha')
    if not sha(source):
        issues.append('source_head_unavailable')
    local = f.get('local_head', source)
    # Initial planning can target a real branch tip before its worktree is active.
    initial = phase == 'register' and not r.get('continuation_of')
    bound_head = f.get('branch_head', source) if initial else local if local_work else source
    if not sha(bound_head):issues.append('local_head_unavailable' if work else 'source_head_unavailable')
    if 'fixed_head' in r and bound_head != r['fixed_head']:
        issues.append('fixed_head_changed')
    if local_work and not initial:
        if 'local_branch' in f and f['local_branch'] != r['ticket_branch']:
            issues.append('local_branch_changed')
        if 'branch_head' in f and f['branch_head'] != local:
            issues.append('local_branch_head_changed')
        if isinstance(pr, dict) and source != local:
            if not (continuation_verified is True and text(r.get('continuation_of'))
                    and f.get('published_is_ancestor_of_local') is True):
                issues.append('unverified_local_ahead')
    local_contains_default = (f.get('default_is_ancestor') if initial or not local_work else
                              f.get('local_default_is_ancestor', f.get('default_is_ancestor')))
    repair = (local_work and not initial and continuation_verified is True
              and text(r.get('continuation_of')))
    pending_sync = r['mode'] == 'short' and local_contains_default is False and repair
    if r['mode'] == 'short':
        if local_contains_default is not True and not pending_sync:
            issues.append('default_not_in_source')
        if phase == 'register' and not r.get('continuation_of') and valid_default(live):
            if bound_head != live['sha'] or r.get('starting_point', bound_head) != live['sha']:
                issues.append('new_ticket_not_at_default_tip')
    else:
        matches = [e for e in p['legacy'] if e['registration_id'] == r['registration_id']
                   and e['repository'] == r['repository'] and e['head_ref'] == r['ticket_branch']
                   and e['base_ref'] == r['expected_target'] and e['anchor'] == r['anchor']
                   and isinstance(pr, dict) and e['pr'] == pr.get('number')]
        if len(matches) != 1:
            issues.append('legacy_not_accepted')
        continuity = f.get('continuity')
        if not (isinstance(continuity, dict) and continuity.get('registration_id') == r['registration_id']
                and continuity.get('anchor') == r['anchor'] and continuity.get('head_sha') == source
                and continuity.get('is_ancestor') is True and continuity.get('authorized_sync') is True):
            issues.append('legacy_continuity_unproven')
        # Legacy base relation is distinct from default ancestry. Collector supplies
        # this when it has read the actual legacy base object; no default fallback.
        base_relation = f.get('local_base_is_ancestor', f.get('base_is_ancestor')) if local_work else f.get('base_is_ancestor')
        if base_relation is False:
            issues.append('legacy_base_not_in_source')
    if phase == 'pr':
        if f.get('evidence_head') != source:
            issues.append('source_evidence_stale')
        evidence_base = f.get('base_sha') if r['mode'] == 'legacy' else (live or {}).get('sha')
        if f.get('evidence_default') != (evidence_base or (live or {}).get('sha')):
            issues.append('baseline_evidence_stale')
    result = reply('blocked' if issues else 'pass', issues,
                   source_head=source if sha(source) else None,
                   local_head=local if sha(local) else None,
                   base_sha=f.get('base_sha') if r['mode'] == 'legacy' else (live or {}).get('sha'),
                   pending_sync=bool(pending_sync),
                   observed_default=copy.deepcopy(live) if valid_default(live) else None)
    if r['mode'] == 'legacy' and valid_default(live) and r['default'] != live:
        result['default_drift'] = True  # observation, not a short-mode ancestry requirement
    return result


def collect(repository, *, query):
    """Inject all IO; discard raw tool/exception text on any failure."""
    try:
        repo = query('repository', repository)
        if not (isinstance(repo, dict) and repo.get('repository') == REPOSITORY
                and repo.get('verified_repository') is True and ref(repo.get('default_name'))):
            raise ValueError()
        default = query('default_ref', repository)
        if not valid_default(default) or default['name'] != repo['default_name']:
            raise ValueError()
        pr = query('pr', repository)
        objects = query('objects', repository)
        history = query('branch_history', repository)
        continuity = query('continuity', repository)
        if not isinstance(objects, dict) or not isinstance(history, dict):
            raise ValueError()
        facts = dict(repository=REPOSITORY, verified_repository=True, default=default, pr=pr,
                     continuity=continuity, **objects, **history)
        return receipt('pass', assurance='collection', facts=facts)
    except (OSError, ValueError, TypeError, KeyError, AttributeError, RuntimeError, subprocess.SubprocessError):
        return receipt('blocked', ['collection_unavailable'], 'collection')


def invoke(argv, **kwargs):
    return subprocess.run(argv, capture_output=True, text=True, check=False, timeout=30, **kwargs)


class GitHubQuery:
    """GET-only GitHub and local object reads. No fetch, URL output or config writes."""
    def __init__(self, cwd, repository=REPOSITORY, *, branch=None, head=None, pr=None,
                 accepted=None, registration=None, evidence=None, run=invoke):
        self.cwd = str(Path(cwd).resolve())
        self.repository = repository
        self.branch, self.head, self.number = branch, head, pr
        self.accepted, self.registration = accepted, registration
        self.evidence = evidence or {}
        self.run = run
        self.cache = {}

    def git(self, *args, predicate=False):
        result = self.run(['git', '-C', self.cwd, *args],
                          env=dict(os.environ, GIT_OPTIONAL_LOCKS='0'))
        if predicate:
            if result.returncode not in (0, 1):
                raise ValueError()
            return result.returncode == 0
        if result.returncode:
            raise ValueError()
        return result.stdout.strip()

    def api(self, path, *, pages=False):
        argv = ['gh', 'api', '--method', 'GET']
        if pages:
            argv += ['--paginate', '--slurp']
        result = self.run([*argv, path])
        if result.returncode:
            raise ValueError()
        data = json.loads(result.stdout)
        if pages:
            if not isinstance(data, list) or not all(isinstance(page, list) for page in data):
                raise ValueError()
            return [item for page in data for item in page]
        return data

    def __call__(self, kind, repository):
        if repository != self.repository or repository not in ALIASES:
            raise ValueError()
        if kind in self.cache:
            return copy.deepcopy(self.cache[kind])
        if kind == 'repository':
            raw = self.api('repos/' + repository)
            if (raw.get('id'), raw.get('node_id'), raw.get('full_name')) != (REPOSITORY_ID, NODE_ID, REPOSITORY):
                raise ValueError()
            value = dict(repository=REPOSITORY, verified_repository=True, default_name=raw['default_branch'])
        elif kind == 'default_ref':
            name = self('repository', repository)['default_name']
            if not ref(name):
                raise ValueError()
            raw = self.api('repos/' + REPOSITORY + '/git/ref/heads/' + quote(name, safe=''))
            value = dict(name=name, sha=raw['object']['sha'], source='github_repo_ref')
            if raw.get('ref') != 'refs/heads/' + name or raw['object'].get('type') != 'commit':
                raise ValueError()
        elif kind == 'pr':
            if self.number is None:
                if not ref(self.branch):
                    raise ValueError()
                rows = self.api('repos/' + REPOSITORY + '/pulls?state=open&head=' +
                                quote('anzchy:' + self.branch, safe='') + '&per_page=100', pages=True)
                if len(rows) > 1:
                    raise ValueError()
                raw = rows[0] if rows else None
            else:
                if type(self.number) is not int or self.number < 1:
                    raise ValueError()
                raw = self.api('repos/' + REPOSITORY + '/pulls/' + str(self.number))
            if raw is None:
                value = None
            else:
                if (raw['base']['repo']['id'] != REPOSITORY_ID or
                        raw['head']['repo']['id'] != REPOSITORY_ID):
                    raise ValueError()  # fork delivery requires a separately reviewed policy
                value = dict(number=raw['number'], state='MERGED' if raw.get('merged_at') else raw['state'].upper(),
                             head_ref=raw['head']['ref'], base_ref=raw['base']['ref'], head_sha=raw['head']['sha'])
                self.branch = value['head_ref']
        elif kind == 'objects':
            default = self('default_ref', repository)
            pr = self('pr', repository)
            head = pr['head_sha'] if pr else self.head
            if not sha(head) or not ref(self.branch):
                raise ValueError()
            branch_tip = self.git('rev-parse', '--verify', 'refs/heads/' + self.branch) if self.head is not None else None
            target = pr['base_ref'] if pr else default['name']
            if not ref(target):
                raise ValueError()
            if target == default['name']:
                base = default['sha']
            else:
                raw = self.api('repos/' + REPOSITORY + '/git/ref/heads/' + quote(target, safe=''))
                if raw.get('ref') != 'refs/heads/' + target or raw['object'].get('type') != 'commit':
                    raise ValueError()
                base = raw['object']['sha']
            if not sha(base) or not sha(default['sha']):
                raise ValueError()
            for oid in {head, base, default['sha']}:
                self.git('cat-file', '-e', oid + '^{commit}')
            value = dict(objects_available=True, default_is_ancestor=self.git(
                'merge-base', '--is-ancestor', default['sha'], head, predicate=True),
                base_is_ancestor=self.git('merge-base', '--is-ancestor', base, head, predicate=True),
                source_head=head, base_sha=base, **self.evidence)
            # HEAD may be the synthetic PR merge checkout. It is only observation.
            checkout = self.git('rev-parse', 'HEAD')
            if not sha(checkout):
                raise ValueError()
            value['local_head'] = checkout
            if self.head is not None:
                value['branch_head'] = branch_tip
                value['local_branch'] = self.git('branch', '--show-current')
            value['local_default_is_ancestor'] = self.git(
                'merge-base', '--is-ancestor', default['sha'], checkout, predicate=True)
            value['local_base_is_ancestor'] = self.git(
                'merge-base', '--is-ancestor', base, checkout, predicate=True)
            value['published_is_ancestor_of_local'] = self.git(
                'merge-base', '--is-ancestor', head, checkout, predicate=True) if pr else None
            value['checked_commit'] = checkout
            value['checked_parents'] = self.git('show', '-s', '--format=%P', checkout).split()
            value['checked_tree'] = self.git('show', '-s', '--format=%T', checkout)
            if not sha(value['checked_tree']) or not all(sha(oid) for oid in value['checked_parents']):
                raise ValueError()
        elif kind == 'branch_history':
            self('pr', repository)
            if not ref(self.branch):
                raise ValueError()
            rows = self.api('repos/' + REPOSITORY + '/pulls?state=closed&head=' +
                            quote('anzchy:' + self.branch, safe='') + '&per_page=100', pages=True)
            value = dict(branch_used=any(row.get('merged_at') and row['head']['ref'] == self.branch
                         and row['head']['repo']['id'] == REPOSITORY_ID for row in rows))
        elif kind == 'continuity':
            pr = self('pr', repository)
            value = None
            if pr and valid_policy(self.accepted):
                r = self.registration or route_registration(dict(pr=pr, default=self('default_ref', repository)), self.accepted)
                matches = [e for e in self.accepted['legacy'] if e['pr'] == pr['number']
                           and e['registration_id'] == r.get('registration_id')
                           and e['head_ref'] == pr['head_ref'] and e['base_ref'] == pr['base_ref']]
                if matches:
                    e = matches[0]
                    self.git('cat-file', '-e', e['anchor'] + '^{commit}')
                    ancestor = self.git('merge-base', '--is-ancestor', e['anchor'], pr['head_sha'], predicate=True)
                    value = dict(registration_id=e['registration_id'], anchor=e['anchor'], head_sha=pr['head_sha'],
                                 is_ancestor=ancestor, authorized_sync=ancestor)
        else:
            raise ValueError()
        self.cache[kind] = copy.deepcopy(value)
        return value


def accepted_from_git(cwd, default_sha, *, run=invoke, check_runner=False):
    """Authority is a live default commit, never a candidate checkout JSON."""
    if not sha(default_sha):
        return receipt('blocked', ['accepted_commit_invalid'], 'policy_source')
    def command(argv):
        try:
            return run(argv)
        except (OSError, ValueError, TypeError, subprocess.SubprocessError):
            return subprocess.CompletedProcess(argv, 1, '', '')
    def read(path):
        return command(['git', '-C', str(cwd), 'show', default_sha + ':' + path])
    listing = command(['git', '-C', str(cwd), 'ls-tree', '--name-only', default_sha, '--', POLICY_PATH, RUNNER_PATH])
    if listing.returncode:
        return receipt('blocked', ['accepted_objects_unavailable'], 'policy_source')
    names = listing.stdout.splitlines()
    if not names:
        return receipt('bootstrap_required', ['accepted_policy_not_deployed'], 'none', phase='policy_source', formal=False, observed_default_commit=default_sha)
    if set(names) != {POLICY_PATH, RUNNER_PATH}:
        return receipt('blocked', ['accepted_files_incomplete'], 'policy_source')
    data, code = read(POLICY_PATH), read(RUNNER_PATH)
    if data.returncode or code.returncode:
        return receipt('blocked', ['accepted_files_unavailable'], 'policy_source')
    try:
        policy = json.loads(data.stdout)
        if not valid_policy(policy):
            raise ValueError()
        runner = code.stdout.encode()
        if check_runner and Path(__file__).read_bytes() != runner:
            raise ValueError()
        return receipt('pass', assurance='policy_source', policy=policy,
                       accepted_commit=default_sha,
                       policy_sha256=hashlib.sha256(data.stdout.encode()).hexdigest(),
                       runner_sha256=hashlib.sha256(runner).hexdigest())
    except (OSError, ValueError, TypeError):
        return receipt('blocked', ['accepted_source_invalid'], 'policy_source')


def legacy_view(state, task_id, accepted, default):
    """Read-only projection of the exact old run/task; never backfill old state."""
    task = state.get('tasks', {}).get(task_id)
    if not isinstance(task, dict) or not valid_policy(accepted) or not valid_default(default):
        return None
    identity = state.get('run_id', '') + '/' + task_id
    matches = [e for e in accepted['legacy'] if e['registration_id'] == identity]
    if len(matches) != 1:
        return None
    e = matches[0]
    if task.get('source', {}).get('branch') != e['head_ref'] or task.get('pr', e['pr']) != e['pr']:
        return None
    return dict(schema=1, policy_version=accepted['version'], mode='legacy', repository=REPOSITORY,
                registration_id=identity, ticket_branch=e['head_ref'], expected_target=e['base_ref'],
                anchor=e['anchor'], default=copy.deepcopy(default), fixed_head=task.get('head'))



def resolve_registration(state, task_id, accepted, default, seen=None):
    """Resolve a stored round back to its real original task; no caller aliasing."""
    seen = set() if seen is None else set(seen)
    if task_id in seen:
        return None
    seen.add(task_id)
    task = state.get('tasks', {}).get(task_id)
    if not isinstance(task, dict):
        return None
    r = task.get('delivery')
    if r is None:
        return legacy_view(state, task_id, accepted, default)
    if not valid_registration(r) or task.get('source', {}).get('branch') != r['ticket_branch']:
        return None
    if task.get('head') != r.get('fixed_head'):
        return None
    predecessor = r.get('continuation_of')
    if predecessor is None:
        if r['registration_id'] != state.get('run_id', '') + '/' + task_id:
            return None
        if r['mode'] == 'legacy':
            original = legacy_view(state, task_id, accepted, default)
            if original is None or original['anchor'] != r['anchor']:
                return None
    else:
        old_task = state.get('tasks', {}).get(predecessor, {})
        old = resolve_registration(state, predecessor, accepted, default, seen)
        if old is None or old_task.get('issue') != task.get('issue'):
            return None
        for key in ('mode', 'repository', 'ticket_branch', 'expected_target'):
            if old[key] != r[key]:
                return None
        origin = old.get('origin_registration_id', old['registration_id'])
        if (r.get('origin_registration_id') != origin or
                ('starting_point' in old and r.get('starting_point') != old['starting_point'])):
            return None
        if r['mode'] == 'legacy':
            if r['registration_id'] != old['registration_id'] or r['anchor'] != old['anchor']:
                return None
        elif r['registration_id'] != state.get('run_id', '') + '/' + task_id:
            return None
    return copy.deepcopy(r)


def bind_task(state, task_id, payload, *, subject=False):
    """Return only persisted intent; caller/action agreement is insufficient."""
    tasks = state.get('tasks', {})
    task = tasks.get(task_id, {})
    key = 'delivery'
    if subject:
        subject_id = payload.get('subject_task_id')
        if not text(subject_id):
            raise ValueError('subject_registration_required')
        task = tasks.get(subject_id, {})
        key = 'subject_delivery'
        observed = payload.get('subject', {})
        source = task.get('source', {})
        if (not isinstance(observed, dict) or not isinstance(source, dict)
                or not sha(task.get('head')) or not sha(task.get('base'))
                or task['head'] != observed.get('head') or task['base'] != observed.get('base')
                or source.get('cwd') != observed.get('cwd')
                or ('branch' in observed and source.get('branch') != observed['branch'])):
            raise ValueError('subject_identity_changed')
    persisted = task.get('delivery')
    if persisted is not None or key in payload:
        if not isinstance(persisted, dict) or payload.get(key) != persisted:
            raise ValueError('task_delivery_changed')
        return copy.deepcopy(persisted)
    if state.get('scope', {}).get('delivery_policy') is not None:
        raise ValueError('new_task_snapshot_required')
    return None  # historical compatibility, not a new short-mode exemption


def plan_task(store, task_id, metadata, *, query, accepted, predecessor=None):
    """New planning entry, using existing RunStore persistence without new permissions."""
    state = store.load()
    if not valid_policy(accepted):
        return receipt('blocked', ['accepted_policy_unavailable'], 'root_work', phase='register')
    pin = state.get('scope', {}).get('delivery_policy')
    result = collect(state['scope']['repo'], query=query)
    if result['status'] != 'pass':
        return at_phase(result, 'register')
    f = result['facts']; old = None
    if predecessor is not None:
        old_task = state.get('tasks', {}).get(predecessor)
        if not isinstance(old_task, dict) or old_task.get('issue') != metadata.get('issue'):
            raise ValueError('predecessor_unavailable')
        old = resolve_registration(state, predecessor, accepted, f['default'])
        if not valid_registration(old) or old['ticket_branch'] != metadata.get('source', {}).get('branch'):
            raise ValueError('predecessor_intent_changed')
    if pin != dict(schema=1, version=accepted['version']) and not (old and old['mode'] == 'legacy'):
        raise ValueError('planning_scope_not_pinned')
    r = dict(schema=1, policy_version=accepted['version'], mode='short', repository=REPOSITORY,
             registration_id=state['run_id'] + '/' + task_id,
             ticket_branch=metadata.get('source', {}).get('branch'), expected_target=f['default']['name'],
             default=copy.deepcopy(f['default']), starting_point=f.get('branch_head', f.get('source_head')), fixed_head=metadata.get('head'))
    if old:
        r.update(mode=old['mode'], expected_target=old['expected_target'],
                 starting_point=old.get('starting_point', old['default']['sha']),
                 continuation_of=predecessor, origin_registration_id=old.get('origin_registration_id', old['registration_id']))
        if old['mode'] == 'legacy':
            r.update(registration_id=old['registration_id'], anchor=old['anchor'])
    decision = evaluate(r, f, accepted, phase='register', continuation_verified=old is not None)
    if decision['status'] == 'pass':
        current_base = f.get('base_sha') if r['mode'] == 'legacy' else f['default']['sha']
        if metadata.get('base') != current_base:
            return receipt('blocked', ['registered_base_changed'], 'root_work', phase='register')
        value = copy.deepcopy(metadata); value['delivery'] = r
        store.register_task(task_id, value)
        decision['registration'] = r
    return decision


def verification_bindings(task, task_id):
    """Read the existing root verification report, pinned by reports[].sha256."""
    cwd = Path(task.get('source', {}).get('cwd', '')).resolve()
    base = cwd / '.koe-evidence'
    for entry in task.get('reports', []):
        if not isinstance(entry, dict) or not text(entry.get('path')):
            continue
        path = cwd / entry['path']
        try:
            if (path.is_symlink() or base.resolve() not in path.resolve().parents
                    or any(parent.is_symlink() for parent in path.parents if parent == base or base in parent.parents)):
                continue
            raw = path.read_bytes()
            if hashlib.sha256(raw).hexdigest() != entry.get('sha256'):
                continue
            data = json.loads(raw)
            if not isinstance(data, dict):continue
            v = data.get('verification', {})
            if not isinstance(v, dict):continue
            if (v.get('verdict') == 'PASS' and v.get('unresolved') == []
                    and v.get('head') == task.get('head') and v.get('base') == task.get('base')
                    and v.get('pr') == task.get('pr') and v.get('attempt') == task.get('attempt')
                    and sha(v.get('head')) and sha(v.get('base'))):
                return dict(evidence_head=v['head'], evidence_default=v['base'])
        except (OSError, ValueError, TypeError):
            continue
    return {}


def check_root(store, task_id, *, cwd, phase='pr', run=invoke, query=None):
    """Read persistent intent and receipts. No task mutation and no merge action."""
    if not isinstance(phase, str) or phase not in {'dispatch', 'pr'}:
        return receipt('blocked', ['invalid_phase'], 'none', phase='invalid')
    state = store.load(); task = state['tasks'].get(task_id)
    if not isinstance(task, dict):
        return receipt('blocked', ['task_unavailable'], phase_assurance(phase), phase=phase)
    source = task.get('source', {})
    adapter = query or GitHubQuery(cwd, state['scope']['repo'], branch=source.get('branch'),
        head=task.get('head'), pr=task.get('pr'), run=run)
    try:
        live = adapter('default_ref', state['scope']['repo'])
        trusted = accepted_from_git(cwd, live['sha'], run=run)
        if trusted['status'] != 'pass':
            return at_phase(trusted, phase)
        accepted = trusted['policy']
        r = resolve_registration(state, task_id, accepted, live)
        if not valid_registration(r):
            return receipt('blocked', ['task_snapshot_unavailable'], phase_assurance(phase), phase=phase)
        if isinstance(adapter, GitHubQuery):
            adapter.accepted, adapter.registration = accepted, r
            # These are root's existing persisted verification bindings, not CI inputs.
            adapter.evidence = verification_bindings(task, task_id) if phase == 'pr' else {}
        gathered = collect(state['scope']['repo'], query=adapter)
        if gathered['status'] != 'pass':
            return at_phase(gathered, phase)
        result = evaluate(r, gathered['facts'], accepted, phase=phase,
                          continuation_verified=text(r.get('continuation_of')))
        result.update(accepted_commit=trusted['accepted_commit'], policy_sha256=trusted['policy_sha256'])
        if phase == 'pr' and result['status'] == 'pass' and not is_final_policy_pass(
                result, head=task.get('head'), base=task.get('base')):
            return receipt('blocked', ['final_binding_mismatch'], 'root_policy', phase='pr')
        return result
    except (OSError, ValueError, TypeError, KeyError, AttributeError, subprocess.SubprocessError):
        return receipt('blocked', ['root_collection_unavailable'], phase_assurance(phase), phase=phase)


def ci_check(cwd, event, *, repository=REPOSITORY, run=invoke):
    """Formal routing only; execute this file from the accepted default Git blob."""
    if not isinstance(event, dict) or not isinstance(event.get('pull_request'), dict):
        return receipt('not_applicable', ['no_pr_context'], 'none', phase='routing', formal=False)
    pr = event['pull_request']
    number = event.get('number', pr.get('number'))
    adapter = GitHubQuery(cwd, repository, pr=number, run=run)
    try:
        live = adapter('default_ref', repository)
        trusted = accepted_from_git(cwd, live['sha'], run=run, check_runner=True)
        if trusted['status'] != 'pass':
            return at_phase(trusted, 'routing')
        adapter.accepted = trusted['policy']
        gathered = collect(repository, query=adapter)
        if gathered['status'] != 'pass':
            return at_phase(gathered, 'routing')
        f = gathered['facts']
        if (pr.get('head', {}).get('sha') != f['pr']['head_sha'] or
                pr.get('base', {}).get('ref') != f['pr']['base_ref']):
            return receipt('blocked', ['event_pr_changed'], 'routing', formal=True)
        result = evaluate(None, f, trusted['policy'], phase='routing')
        result.update(formal=True, accepted_commit=trusted['accepted_commit'],
                      policy_sha256=trusted['policy_sha256'], runner_sha256=trusted['runner_sha256'],
                      checked_commit=f.get('checked_commit'), checked_parents=f.get('checked_parents'),
                      checked_tree=f.get('checked_tree'))
        return result
    except (OSError, ValueError, TypeError, KeyError, AttributeError, subprocess.SubprocessError):
        return receipt('blocked', ['ci_collection_unavailable'], 'routing', formal=True)


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--cwd', type=Path, default=Path.cwd())
    parser.add_argument('--repository', default=REPOSITORY)
    parser.add_argument('--event', type=Path)
    parser.add_argument('--store', type=Path)
    parser.add_argument('--task')
    parser.add_argument('--phase')
    args = parser.parse_args(argv)
    phase = args.phase if args.phase is not None else ('routing' if args.event else 'pr')
    allowed = {'routing'} if args.event else {'dispatch', 'pr', 'restore'}
    if phase not in allowed:
        print(json.dumps(receipt('blocked', ['invalid_phase'], 'none', phase='invalid'), sort_keys=True))
        return 1
    try:
        if args.event:
            result = ci_check(args.cwd, json.loads(args.event.read_text()), repository=args.repository)
        elif args.store and args.task:
            sys.path.insert(0, str(args.cwd / '.agents/skills/koe-delegator/scripts'))
            from runtime import RunStore
            if phase == 'restore':
                state = RunStore(args.store).load()
                result = receipt('legacy_recoverable' if args.task in state['tasks'] else 'blocked',
                                 assurance='none', phase='restore', formal=False)
            else:
                result = check_root(RunStore(args.store), args.task, cwd=args.cwd, phase=phase)
        else:
            result = receipt('blocked', ['entry_context_required'], phase_assurance(phase), phase=phase)
    except (OSError, ValueError, TypeError, KeyError, AttributeError, subprocess.SubprocessError):
        result = receipt('blocked', ['invalid_input'], phase_assurance(phase), phase=phase)
    print(json.dumps(result, sort_keys=True))
    # bootstrap is an explicit non-gate observation, never a policy PASS.
    return 0 if result['status'] in {'pass', 'bootstrap_required', 'not_applicable', 'legacy_recoverable'} else 1


if __name__ == '__main__':
    raise SystemExit(main())
