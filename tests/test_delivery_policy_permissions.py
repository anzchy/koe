"""R6 permissions-scope RED against the actual workflow, plus JSON controls.

This file is a test specification, not a new production gate. No workflow,
existing assertion, token value, external API or policy implementation is changed.
"""
import copy
import hashlib
import json
from pathlib import Path
import re
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / '.github/workflows/koe-delegator.yml'
CONTENTS_READ = {'contents': 'read'}
INSPECT_READ = {'contents': 'read', 'pull-requests': 'read'}
LOADER_RUN_SHA256 = '8a421a4ce7e437e63d7ef199124d50db17d89ef6020c5f31629023f8b3b8f879'
APPLE_JOB_SHA256 = '33bbe3da15e4f7126110636d73991b43b48bcb92b97e1af9489e5815ea7c996a'
TOKEN_EXPRESSION = re.compile(r'\$\{\{\s*(?:github\.token|secrets\.GITHUB_TOKEN)\s*\}\}', re.IGNORECASE)


def load_workflow(path):
    """Both the actual-file consumer and temporary controls use this reader."""
    return json.loads(Path(path).read_text())


def effective_permissions(workflow, job):
    """A job permission map replaces workflow defaults, not a dictionary merge."""
    value = job['permissions'] if 'permissions' in job else workflow.get('permissions')
    return copy.deepcopy(value) if isinstance(value, dict) else None


def token_paths(node, path=()):
    """Locate explicit GitHub-token bindings/expressions without evaluating them."""
    found = set()
    if isinstance(node, dict):
        for key, value in node.items():
            child = (*path, key)
            if key in {'GH_TOKEN', 'GITHUB_TOKEN'}:
                found.add(child)
            found.update(token_paths(value, child))
    elif isinstance(node, list):
        for index, value in enumerate(node):
            found.update(token_paths(value, (*path, index)))
    elif isinstance(node, str) and TOKEN_EXPRESSION.search(node):
        found.add(path)
    return found


def permission_scope_issues(workflow):
    """Pure scoped contract shared by real-file tests and every injected control."""
    if not isinstance(workflow, dict):
        return ['invalid_workflow']
    issues = []
    if workflow.get('permissions') != CONTENTS_READ:
        issues.append('workflow_permissions_not_exact_contents_read')
    jobs = workflow.get('jobs')
    if not isinstance(jobs, dict) or not isinstance(jobs.get('inspect'), dict):
        return sorted(issues + ['inspect_job_missing'])
    if jobs['inspect'].get('permissions') != INSPECT_READ:
        issues.append('inspect_permissions_not_explicit_exact_read')
    loaders = []
    for name, job in jobs.items():
        if not isinstance(job, dict):
            issues.append('invalid_job:' + str(name))
            continue
        permissions = effective_permissions(workflow, job)
        if permissions is None:
            issues.append('invalid_effective_permissions:' + name)
        else:
            for scope, level in permissions.items():
                if level == 'write':
                    issues.append('write_permission:' + name + ':' + scope)
                elif level not in {'read', 'none'}:
                    issues.append('invalid_permission_level:' + name + ':' + scope)
            if name != 'inspect' and permissions.get('pull-requests', 'none') != 'none':
                issues.append('pr_permission_outside_inspect:' + name)
        steps = job.get('steps', [])
        if not isinstance(steps, list):
            issues.append('invalid_steps:' + name)
            continue
        for index, step in enumerate(steps):
            if isinstance(step, dict) and step.get('id') == 'delivery-routing':
                loaders.append((name, index, step))
    allowed_token_paths = set()
    if len(loaders) != 1 or loaders[0][0] != 'inspect':
        issues.append('trusted_loader_not_unique_in_inspect')
    else:
        name, index, loader = loaders[0]
        allowed_token_paths.add(('jobs', name, 'steps', index, 'env', 'GH_TOKEN'))
        if loader.get('env') != {'GH_TOKEN': '${{ github.token }}'}:
            issues.append('loader_token_binding_changed')
        body = loader.get('run')
        if not isinstance(body, str) or hashlib.sha256(body.encode()).hexdigest() != LOADER_RUN_SHA256:
            issues.append('trusted_loader_body_changed')
        if loader.get('if') != 'always()' or 'continue-on-error' in loader:
            issues.append('trusted_loader_execution_gate_changed')
    if token_paths(workflow) != allowed_token_paths:
        issues.append('token_scope_outside_trusted_loader')
    return sorted(set(issues))


class WorkflowPermissionScope(unittest.TestCase):
    def scoped_fixture(self):
        """Only the two permission locations change in this temporary candidate."""
        value = load_workflow(WORKFLOW)
        value['permissions'] = dict(CONTENTS_READ)
        value['jobs']['inspect']['permissions'] = dict(INSPECT_READ)
        return value

    def through_temporary_file(self, value):
        with tempfile.TemporaryDirectory(prefix='delivery50-permission-json-') as directory:
            path = Path(directory) / 'workflow.json'
            path.write_text(json.dumps(value, indent=2) + '\n')
            parsed = load_workflow(path)
            before = copy.deepcopy(parsed)
            issues = permission_scope_issues(parsed)
            self.assertEqual(parsed, before, 'the checker must not change permissions while checking')
            return issues

    def test_actual_workflow_uses_job_scoped_pr_read_permission(self):
        workflow = load_workflow(WORKFLOW)
        before = copy.deepcopy(workflow)
        issues = permission_scope_issues(workflow)
        self.assertEqual(workflow, before)
        self.assertEqual(issues, [], 'actual workflow violates the job-scoped permission contract')

    def test_actual_token_remains_only_in_the_existing_trusted_loader(self):
        workflow = load_workflow(WORKFLOW)
        issues = permission_scope_issues(workflow)
        self.assertEqual([issue for issue in issues if 'token' in issue or 'loader' in issue], [])
        loader_index = next(index for index, step in enumerate(workflow['jobs']['inspect']['steps'])
                            if step.get('id') == 'delivery-routing')
        self.assertEqual(token_paths(workflow), {('jobs', 'inspect', 'steps', loader_index, 'env', 'GH_TOKEN')})

    def test_actual_apple_failure_summary_bundle_and_strict_gate_are_frozen(self):
        apple = load_workflow(WORKFLOW)['jobs']['apple-probe']
        digest = hashlib.sha256(json.dumps(apple, sort_keys=True, separators=(',', ':')).encode()).hexdigest()
        self.assertEqual(digest, APPLE_JOB_SHA256)

    def test_correct_job_scoped_copy_is_allowed(self):
        value = self.scoped_fixture()
        self.assertEqual(self.through_temporary_file(value), [])
        self.assertEqual(effective_permissions(value, value['jobs']['apple-probe']), CONTENTS_READ)
        self.assertEqual(effective_permissions(value, value['jobs']['inspect']), INSPECT_READ)

    def test_explicit_job_permissions_replace_inherited_scopes(self):
        actual = load_workflow(WORKFLOW)
        self.assertEqual(effective_permissions(actual, {'permissions': dict(CONTENTS_READ)}), CONTENTS_READ)
        self.assertEqual(effective_permissions(actual, {'permissions': {}}), {})
        value = self.scoped_fixture()
        value['permissions']['pull-requests'] = 'read'
        value['jobs']['apple-probe']['permissions'] = dict(CONTENTS_READ)
        issues = self.through_temporary_file(value)
        self.assertIn('workflow_permissions_not_exact_contents_read', issues)
        self.assertNotIn('pr_permission_outside_inspect:apple-probe', issues)

    def test_write_permissions_at_any_level_are_rejected_by_same_checker(self):
        for location in ('workflow', 'inspect', 'apple-probe', 'other-job'):
            with self.subTest(location=location):
                value = self.scoped_fixture()
                if location == 'workflow':
                    value['permissions']['contents'] = 'write'
                else:
                    job = value['jobs'].setdefault(location, {'steps': []})
                    job['permissions'] = dict(CONTENTS_READ, **{'pull-requests': 'write'})
                issues = self.through_temporary_file(value)
                self.assertTrue(any(issue.startswith('write_permission:') for issue in issues), issues)

    def test_other_job_cannot_receive_pr_read_even_with_correct_inspect(self):
        for name in ('apple-probe', 'new-job'):
            with self.subTest(job=name):
                value = self.scoped_fixture()
                value['jobs'].setdefault(name, {'steps': []})['permissions'] = dict(INSPECT_READ)
                self.assertIn('pr_permission_outside_inspect:' + name, self.through_temporary_file(value))

    def test_workflow_default_cannot_expand_even_when_other_jobs_override_it(self):
        for scope, level in (('pull-requests', 'read'), ('actions', 'read'), ('id-token', 'write')):
            with self.subTest(scope=scope, level=level):
                value = self.scoped_fixture()
                value['permissions'][scope] = level
                value['jobs']['apple-probe']['permissions'] = dict(CONTENTS_READ)
                self.assertIn('workflow_permissions_not_exact_contents_read', self.through_temporary_file(value))

    def test_broad_permission_shorthands_and_inspect_extra_scopes_are_rejected(self):
        for shorthand in ('read-all', 'write-all'):
            with self.subTest(shorthand=shorthand):
                value = self.scoped_fixture()
                value['jobs']['apple-probe']['permissions'] = shorthand
                self.assertIn('invalid_effective_permissions:apple-probe', self.through_temporary_file(value))
        value = self.scoped_fixture(); value['jobs']['inspect']['permissions']['actions'] = 'read'
        self.assertIn('inspect_permissions_not_explicit_exact_read', self.through_temporary_file(value))

    def test_token_cannot_move_to_workflow_job_or_another_step(self):
        for location in ('workflow', 'inspect-job', 'apple-job', 'inspect-step', 'script-expression'):
            with self.subTest(location=location):
                value = self.scoped_fixture()
                if location == 'workflow':
                    value['env'] = {'GH_TOKEN': '${{ github.token }}'}
                elif location == 'inspect-job':
                    value['jobs']['inspect']['env'] = {'GITHUB_TOKEN': '${{ secrets.GITHUB_TOKEN }}'}
                elif location == 'apple-job':
                    value['jobs']['apple-probe']['env'] = {'GH_TOKEN': 'synthetic binding'}
                elif location == 'inspect-step':
                    value['jobs']['inspect']['steps'].append({'run': 'true', 'env': {'OTHER_TOKEN': '${{ github.token }}'}})
                else:
                    value['jobs']['apple-probe']['steps'].append({'run': 'echo ${{ github.token }}'})
                self.assertIn('token_scope_outside_trusted_loader', self.through_temporary_file(value))

    def test_missing_duplicated_or_replaced_loader_is_not_a_token_exception(self):
        for change in ('missing-token', 'duplicate-loader', 'changed-body'):
            with self.subTest(change=change):
                value = self.scoped_fixture()
                loader = next(step for step in value['jobs']['inspect']['steps'] if step.get('id') == 'delivery-routing')
                if change == 'missing-token':
                    loader['env'] = {}
                    expected = 'loader_token_binding_changed'
                elif change == 'duplicate-loader':
                    value['jobs']['apple-probe']['steps'].append(copy.deepcopy(loader))
                    expected = 'trusted_loader_not_unique_in_inspect'
                else:
                    loader['run'] = 'echo untrusted replacement'
                    expected = 'trusted_loader_body_changed'
                self.assertIn(expected, self.through_temporary_file(value))


if __name__ == '__main__': unittest.main()
