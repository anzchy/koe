#!/usr/bin/env python3
"""Refuse new blocking sleeps and new waits without a time limit in the Swift tests.

FIXED_SLEEP    a thread sleeps for a fixed time.
NO_TIME_LIMIT  a test can wait forever for a signal, and neither it nor its suite
               has `.timeLimit`.

Cases that existed before this check are counted in the baseline, which may only
shrink. This reads text, it does not parse Swift: see tools/ci/README.md for what
it finds, what it reports needlessly and what it misses.
"""
import argparse
from collections import Counter, namedtuple
import json
from pathlib import Path
import re
import subprocess

BASELINE = 'tools/ci/swift_test_waits_baseline.json'
SHARED = 'apps/apple/KoeKit/Sources/KoeTestSupport/'
COMMAND = 'python3 tools/ci/swift_test_waits.py update'
# Raise this when the rules below find more than before. Only then is the baseline
# of a pull request not compared with the one it started from.
VERSION = 1

Finding = namedtuple('Finding', 'path line code scope test')
Item = namedtuple('Item', 'kind name written attributes private start begin end children')


class NotRead(Exception):
    pass


# MARK: Text

def _skip_string(source, start, opening):
    """The end of a text literal, including code written inside it."""
    hashes, quote = opening.group(1), opening.group(2)
    end, escape = quote + hashes, '\\' + hashes
    index = opening.end()
    while index < len(source):
        if source.startswith(end, index):
            return index + len(end)
        if source.startswith(escape, index):
            index += len(escape)
            if source.startswith('(', index):
                index = _skip_parentheses(source, index)
            else:
                index += 1
        elif source[index] == '\n' and len(quote) == 1:
            return index
        else:
            index += 1
    raise NotRead


def _skip_parentheses(source, start):
    depth, index = 0, start
    while index < len(source):
        after = _skip_hidden(source, index)
        if after:
            index = after
            continue
        depth += {'(': 1, ')': -1}.get(source[index], 0)
        index += 1
        if depth == 0:
            return index
    raise NotRead


_OPENING = re.compile(r'(#*)("""|")')


def _skip_hidden(source, index):
    """The end of a comment or text that begins here, otherwise None."""
    if source.startswith('//', index):
        end = source.find('\n', index)
        return len(source) if end < 0 else end
    if source.startswith('/*', index):
        depth, end = 1, index + 2
        while depth:
            mark = re.compile(r'/\*|\*/').search(source, end)
            if not mark:
                raise NotRead
            depth += 1 if mark.group() == '/*' else -1
            end = mark.end()
        return end
    if source[index] in '#"':
        opening = _OPENING.match(source, index)
        if opening:
            return _skip_string(source, index, opening)
    return None


def code_only(source):
    """The same length and lines, with comments and text replaced by spaces."""
    parts, index = [], 0
    while index < len(source):
        end = _skip_hidden(source, index)
        if end:
            parts.append(re.sub(r'[^\n]', ' ', source[index:end]))
            index = end
        else:
            parts.append(source[index])
            index += 1
    return ''.join(parts)


# MARK: Declarations

_PAIRS = {'(': ')', '{': '}', '[': ']'}
_TOKEN = re.compile(r'[(){}\[\];]|(?<![.\w])(?:(?P<kind>struct|class|actor|enum|extension|protocol|func)\s+'
                    r'(?!func\b|var\b|let\b|subscript\b)(?P<name>[\w.]+|[^\s\w(]+)|(?P<init>init)(?=\s*[?!]?\s*[(<]))')
_MODIFIERS = re.compile(r'(?:\b[a-z]+\b(?:\(\w+\))?\s*)*$')


def _close(code, start):
    """The position after the bracket that closes the one at `start`."""
    stack = []
    for mark in re.compile(r'[(){}\[\]]').finditer(code, start):
        if mark.group() in _PAIRS:
            stack.append(_PAIRS[mark.group()])
        elif stack.pop() != mark.group():
            raise NotRead
        if not stack:
            return mark.end()
    raise NotRead


def _body(code, start, end):
    """The braces after a declaration's name, or None for a mere requirement."""
    index = start
    while True:
        mark = _TOKEN.search(code, index, end)
        if not mark or mark.group() in (')', ']', '}', ';') or mark.group('kind') or mark.group('init'):
            return None
        after = _close(code, mark.start())
        if mark.group() == '{':
            return mark.start(), after
        index = after


def declarations(code, start, end):
    """Types and functions directly inside this range; types contain their own."""
    items, index, previous = [], start, start
    while True:
        mark = _TOKEN.search(code, index, end)
        if not mark:
            return items
        kind = mark.group('kind') or mark.group('init')
        if not kind:
            if mark.group() in (')', ']', '}'):
                raise NotRead
            index = mark.end() if mark.group() == ';' else _close(code, mark.start())
            if mark.group() in '{;':
                previous = index
            continue
        body = _body(code, mark.end(), end)
        attributes = code[previous:mark.start()]
        index = previous = body[1] if body else mark.end()
        if body:
            written = mark.group('name') or 'init'
            name = written.rsplit('.', 1)[-1]
            private = bool(re.search(r'private\b(?!\()', _MODIFIERS.search(attributes).group()))
            children = [] if kind in ('func', 'init') else declarations(code, body[0] + 1, body[1] - 1)
            items.append(Item(kind, name, written, attributes, private, mark.start(), body[0], body[1], children))


def _attribute(text, name):
    """The arguments of the last `@name` in `text`; None if there is none."""
    marks = list(re.finditer(r'@(?:Testing\.)?' + name + r'\b\s*', text))
    if not marks:
        return None
    start = marks[-1].end()
    return text[start:_close(text, start)] if text.startswith('(', start) else ''


def _is_limited(text, name):
    return '.timeLimit(' in re.sub(r'\s+', '', _attribute(text, name) or '')


# MARK: Rules

_SLEEP = re.compile(r'\bThread\s*\.\s*sleep\b|'
                    r'(?:\b(?:Darwin|Glibc|Foundation)\s*\.\s*|(?<![.\w]))(?<!func )(?:usleep|nanosleep|sleep)\s*\((?!\s*\w+\s*:)')
_PARKED = re.compile(r'\bwhile\s+true\s*\{\s*(?:_\s*=\s*)?$')
_WAIT = re.compile(r'\bwith(?:Checked|Unsafe)(?:Throwing)?Continuation\b|\bfor\s+(?:try\s+)?await\b|'
                   r'\bwaitUntilExit\s*\(|(?<!await )\b\w+\s*\.\s*wait\s*\(\s*\)|'
                   # A task group ends when its own tasks do.
                   r'\bawait\s+(?!group\b)\w+\s*\.\s*next\s*\(\s*\)')
_HANDED_OVER = re.compile(r'\s*(?:\([^{}]*?\)\s*)?\{\s*\(?\s*(\w+)[^{}=]*?\bin\s+(?:\w+\s*\.\s*)+(?:async|addOperation)\s*\{')
_TYPES = ('struct', 'class', 'actor', 'enum', 'extension', 'protocol')


def _sleeps(code):
    for mark in _SLEEP.finditer(code):
        # A child process that waits to be killed: nothing can run after it.
        if _PARKED.search(code, 0, mark.start()) and mark.group().endswith('('):
            if code[_close(code, mark.end() - 1):].lstrip().startswith('}'):
                continue
        yield mark.start()


def _waits_itself(text):
    for mark in _WAIT.finditer(text):
        if 'Continuation' not in mark.group():
            return True
        # Work given to a queue, which only returns its result: that ends with the work.
        closure = _HANDED_OVER.match(text, mark.end())
        if not closure:
            return True
        name = re.escape(closure.group(1))
        block = text[closure.end():_close(text, closure.end() - 1)]
        rest = text[_close(text, closure.end() - 1):].lstrip()
        uses = len(re.findall(r'\b' + name + r'\b', block))
        if not uses or uses != len(re.findall(r'\b' + name + r'\s*\.\s*resume\b', block)) or not rest.startswith('}'):
            return True
    return False


class _File:
    def __init__(self, path, source):
        self.path = path
        self.code = code_only(source)
        self.items = declarations(self.code, 0, len(self.code))

    def line(self, position):
        return self.code.count('\n', 0, position) + 1

    def scope(self, position):
        names, items = [], self.items
        while True:
            inside = next((i for i in items if i.begin <= position < i.end), None)
            if not inside:
                return '.'.join(names) or '(file)'
            names.append(inside.name)
            items = inside.children


def _suites(file):
    """(identity, item) of every type in a file. The identity is the full name, in which a part
    that only this file can see also carries the file: another file may use the same name."""
    hidden, found = set(), []

    def named(outer, names):
        for name in names:
            outer += ((name, file.path) if outer + (name,) in hidden else name,)
        return outer

    def visit(items, outer, all_private):
        for item in items:
            if item.kind in _TYPES:
                if item.kind != 'extension' and (item.private or all_private):
                    hidden.add(outer + (item.name,))
                identity = named(outer, item.written.split('.'))
                found.append((identity, item))
                visit(item.children, identity, item.kind == 'extension' and item.private)
    # An extension can name what a shorter one declares, so it is read after that.
    visit(sorted(file.items, key=lambda item: item.written.count('.') + 1 if item.kind == 'extension' else 0), (), False)
    return found


def _shared_text(file, item):
    """What every test of a type uses: its properties, without functions and nested types."""
    text, index = [], item.begin
    for child in item.children:
        text.append(file.code[index:child.start])
        index = child.end
    return ''.join(text) + file.code[index:item.end]


class _Target:
    """One test target with the support files it can use."""

    def __init__(self, files):
        self.files = files
        self.visible, self.local = {}, {}
        # Types declared for the whole target, and those only one file can see.
        self.types, self.local_types = set(), {}
        for file in files:
            self._declare(file, file.items, False)
        self.nodes = []  # [text, file, waits]
        for file in files:
            for item in file.items:
                self._add(file, item, False)
        for node in self.nodes:
            node[2] = _waits_itself(node[0])
        # Follow references until nothing new waits.
        changed = True
        while changed:
            changed = False
            for node in self.nodes:
                if not node[2] and self._refers(node[0], node[1]):
                    node[2] = changed = True

    def _declare(self, file, items, nested):
        for item in items:
            if item.kind in _TYPES:
                if item.kind != 'extension':
                    names = self.local_types.setdefault(file.path, set()) if item.private or nested else self.types
                    names.add(item.name)
                self._declare(file, item.children, True)

    def _add(self, file, item, nested):
        has_tests = any(_attribute(child.attributes, 'Test') is not None for child in item.children)
        # A suite is not a helper, but what is declared inside it can be.
        if item.kind != 'init' and not has_tests:
            node = [file.code[item.begin:item.end], file, False]
            self.nodes.append(node)
            extends_local = item.kind == 'extension' and item.name in self.local_types.get(file.path, ())
            names = self.local.setdefault(file.path, {}) if item.private or nested or extends_local else self.visible
            names.setdefault((item.name, item.kind == 'func'), []).append(node)
        for child in item.children:
            if child.kind in _TYPES:
                self._add(file, child, True)

    def _refers(self, text, file):
        local = self.local.get(file.path, {})
        for mark in re.finditer(r'(?<![\w.])(\w+)(\s*[({<])?|\.\s*([A-Z]\w*)', text):
            name = mark.group(1) or mark.group(3)
            keys = [(name, False)] + ([(name, True)] if mark.group(2) else [])
            if any(node[2] for key in keys for node in self._named(key, file, local)):
                return True
        return False

    def _named(self, key, file, local):
        name, is_function = key
        nodes = local.get(key, [])
        if is_function:
            return nodes or self.visible.get(key, [])
        if name in self.local_types.get(file.path, ()):
            return nodes
        # An extension of a type from elsewhere says nothing about other uses of that type.
        return nodes + self.visible.get(key, []) if name in self.types else []

    def untimed(self):
        members, limited, tests = {}, set(), []
        for file in self.files:
            tests += [(file, item, None, ()) for item in file.items]
            for identity, suite in _suites(file):
                # The suite's own declaration counts for its extensions too.
                if _is_limited(suite.attributes, 'Suite'):
                    limited.add(identity)
                members.setdefault(identity, []).append((file, suite))
                tests += [(file, item, suite, identity) for item in suite.children]
        for file, test, suite, identity in tests:
            if test.kind != 'func' or _attribute(test.attributes, 'Test') is None or _is_limited(test.attributes, 'Test'):
                continue
            # A limit also holds for the suites inside.
            if any(identity[:length] in limited for length in range(1, len(identity) + 1)):
                continue
            if self._waits(file, test, members.get(identity, [])):
                yield Finding(file.path, file.line(test.start), 'NO_TIME_LIMIT', suite.name if suite else test.name, test.name)

    def _waits(self, file, test, parts):
        pending = [(file, file.code[test.begin:test.end])] + [(f, _shared_text(f, i)) for f, i in parts]
        helpers = {}
        for part_file, part in parts:
            for child in part.children:
                if child.kind in ('func', 'init') and _attribute(child.attributes, 'Test') is None:
                    helpers.setdefault(child.name, []).append((part_file, part_file.code[child.begin:child.end]))
        pending += helpers.pop('init', [])
        while pending:
            where, text = pending.pop()
            if _waits_itself(text) or self._refers(text, where):
                return True
            for name in set(re.findall(r'\w+', text)) & set(helpers):
                pending += helpers.pop(name)
        return False


def _target_names(paths):
    """Each path's target. `Tests` is one target if it holds files itself, otherwise each folder in it is."""
    flat = {path.split('/Tests/')[0] for path in paths if path.split('/Tests/')[-1].count('/') == 0}
    names = {}
    for path in paths:
        package, _, rest = path.partition('/Tests/')
        names[path] = package if package in flat else package + '/' + rest.split('/')[0]
    return names


def scan_sources(sources):
    findings, files = [], {}
    for path, source in sorted(sources.items()):
        try:
            file = files[path] = _File(path, source)
        except NotRead:
            findings.append(Finding(path, 1, 'SOURCE_NOT_READ', '(file)', None))
            continue
        findings += [Finding(path, file.line(at), 'FIXED_SLEEP', file.scope(at), None) for at in _sleeps(file.code)]
    shared = [file for path, file in files.items() if path.startswith(SHARED)]
    targets = {}
    for path, name in _target_names([path for path in files if not path.startswith(SHARED)]).items():
        targets.setdefault(name, []).append(files[path])
    for target in targets.values():
        findings += _Target(target + shared).untimed()
    return sorted(findings, key=lambda f: (f.path, f.line, f.code))


def source_names(root):
    root = Path(root)
    paths = list((root / 'apps/apple').glob('*/Tests/**/*.swift')) + list((root / SHARED).glob('**/*.swift'))
    return sorted(path.relative_to(root).as_posix() for path in paths)


# MARK: Baseline

def _counts(text):
    """(version, counts). Counts of another version are not checked further."""
    data = json.loads(text)
    counts = data['counts']
    if type(data['version']) is not int or not isinstance(counts, dict) or any(type(n) is not int or n < 1 for n in counts.values()):
        raise ValueError('INVALID_BASELINE')
    return data['version'], counts


def _base_counts(root, base):
    """The baseline at the commit `base`, or None if there is nothing to compare."""
    def git(*arguments):
        return subprocess.run(['git', '-C', str(root), *arguments], capture_output=True, text=True, check=True, timeout=60).stdout
    commit = git('rev-parse', '--verify', '--quiet', '--end-of-options', base + '^{commit}').strip()
    if not git('ls-tree', '--full-tree', '--name-only', commit, '--', BASELINE).strip():
        return None
    version, counts = _counts(git('show', commit + ':' + BASELINE))
    return counts if version == VERSION else None


def _key(finding):
    return '::'.join((finding.path, finding.scope, finding.code))


ADVICE = {
    'FIXED_SLEEP': 'wait for the event itself (a stream or a gate the test opens), not for a fixed time',
    'NO_TIME_LIMIT': 'add .timeLimit(.minutes(1)) to the @Suite, or to this @Test, and let the wait end when it is cancelled',
    'SOURCE_NOT_READ': 'brackets or quotes do not match here, or this check cannot read the file',
}


def _report(status, **details):
    print(json.dumps(dict(check='swift-test-waits', status=status, **details), sort_keys=True))
    return 0 if status == 'PASS' else 1


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('action', choices=('check', 'update'))
    parser.add_argument('--root', type=Path, default=Path(__file__).resolve().parents[2])
    parser.add_argument('--base', default='', help='check: a commit whose baseline may not be exceeded')
    parser.add_argument('--accept-new', action='store_true',
                        help='update: also record new cases. Only for a baseline that is not on the target branch yet')
    args = parser.parse_args(argv)

    names = source_names(args.root)
    if not any('/Tests/' in name for name in names):
        return _report('FAIL', reason='NO_TEST_SOURCES')
    findings = scan_sources({name: (args.root / name).read_text(encoding='utf-8') for name in names})
    unread = [f for f in findings if f.code == 'SOURCE_NOT_READ']
    current = Counter(_key(f) for f in findings if f.code != 'SOURCE_NOT_READ')
    path = args.root / BASELINE
    accept = args.action == 'update' and args.accept_new
    try:
        version, known = _counts(path.read_text(encoding='utf-8'))
        if version != VERSION:
            raise ValueError('OTHER_VERSION')
    except (OSError, ValueError, KeyError, TypeError, AttributeError):
        if not accept:
            print(f'{BASELINE} is missing, damaged or from other rules.')
            return _report('FAIL', reason='BASELINE_NOT_READ')
        known = {}

    new = {key: count for key, count in sorted(current.items()) if count > known.get(key, 0)}
    stale = {key: count for key, count in sorted(known.items()) if count > current[key]}
    shown = unread if accept else unread + [f for f in findings if _key(f) in new]
    if shown:
        print('Fix the code. New cases are not added to the baseline:')
        for f in shown:
            more = f' (one of {current[_key(f)]} in this scope, {known[_key(f)]} known)' if known.get(_key(f)) else ''
            print(f'  {f.path}:{f.line} {f.code} {f.scope}{"." + f.test if f.test and f.test != f.scope else ""}{more}\n'
                  f'    {ADVICE[f.code]}')
    if args.action == 'update':
        if shown:
            print('The baseline was not changed.')
            return _report('FAIL', new=[] if accept else sorted(new), unread=[f.path for f in unread])
        text = json.dumps(dict(version=VERSION, counts=dict(sorted(current.items()))), indent=2) + '\n'
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text, encoding='utf-8')
        print(f'{BASELINE}: {sum(current.values())} known cases.')
        return _report('PASS', added=sorted(new) if accept else [], lowered=sorted(stale))

    if stale:
        print('Update the baseline. These cases are gone, or were renamed:')
        for key, count in stale.items():
            print(f'  {key}: {count} known, {current[key]} found')
        print(f'  Run: {COMMAND}')
    raised = []
    if args.base:
        try:
            before = _base_counts(args.root, args.base)
        except (OSError, ValueError, KeyError, TypeError, AttributeError, subprocess.SubprocessError):
            print('The baseline of the base commit could not be read.')
            return _report('FAIL', reason='BASE_NOT_AVAILABLE', new=sorted(new), stale=sorted(stale))
        if before is None:
            print('The base commit has no baseline for these rules; growth was not compared.')
        else:
            raised = sorted(key for key, count in known.items() if count > before.get(key, 0))
    else:
        print('No base commit given; growth of the baseline was not compared.')
    if raised:
        print('The baseline was raised. Take these out again and fix the code:')
        for key in raised:
            print(f'  {key}')
    failed = unread or new or stale or raised
    return _report('FAIL' if failed else 'PASS', new=sorted(new), stale=sorted(stale), raised=raised,
                   unread=[f.path for f in unread], known=sum(known.values()))


if __name__ == '__main__':
    raise SystemExit(main())
