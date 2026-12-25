#!/usr/bin/env python3
"""Read only bounded managed evidence; emit a small static-whitelist diagnostic JSON."""
import argparse
import ast
import errno
import json
import os
from pathlib import Path
import re
import stat

DEFAULT_SUMMARY = '.koe-evidence/ci-apple.json'
MAX_LOG_BYTES = 1024 * 1024
MAX_SUMMARY_BYTES = 65536
MAX_RECORDS = 6
MAX_FAILURES = 8
MAX_SOURCE_BYTES = 512 * 1024
MAX_SOURCE_TOTAL = 8 * 1024 * 1024
MAX_SOURCE_FILES = 1024
MAX_SOURCE_ENTRIES = 8192
MAX_LINES = 12000
MAX_LINE_CHARS = 4096
CHECKS = frozenset(('koekit-tests', 'probe-tests', 'cli-replay', 'ios-shared-build',
                   'native-app-build', 'contracts', 'command-safety', 'credentials',
                   'swift-credentials', 'python-regressions', 'delegator-tests'))
EXCEPTIONS = frozenset(('AssertionError', 'ImportError', 'ModuleNotFoundError', 'TypeError',
    'NameError', 'AttributeError', 'ValueError', 'KeyError', 'IndexError', 'OSError',
    'FileNotFoundError', 'PermissionError', 'RuntimeError', 'TimeoutError', 'SyntaxError',
    'IndentationError', 'CalledProcessError', 'TimeoutExpired', 'JSONDecodeError',
    'NotImplementedError', 'RecursionError', 'UnicodeDecodeError'))
SOURCE_ROOTS = ('apps/apple/KoeKit/Sources', 'apps/apple/KoeKit/Tests',
    'apps/apple/KoeProbe/Core', 'apps/apple/KoeProbe/Tests', 'apps/apple/KoeProbe/App',
    'apps/apple/KoeCLI/Sources', 'tests', 'tools/ci', '.agents/skills/koe-delegator/scripts')
SOURCE_NAME = re.compile(r'[A-Za-z_][A-Za-z0-9_.-]{0,119}\.(?:swift|py)\Z')
IDENTIFIER = r'[A-Za-z_][A-Za-z0-9_]{0,119}'
ANSI = re.compile(r'\x1b\[[0-?]*[ -/]*[@-~]')
DIRECTORY = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW


class DiagnosticFailure(Exception):
    def __init__(self, code):
        self.code = code


class ManagedRepo:
    """Descriptor-relative opens: no symlink following, traversal, special files or TOCTOU escape."""
    def __init__(self, repo):
        self.fd = None
        try:
            text = os.fspath(repo)
            if not isinstance(text, str) or '\\' in text or '\0' in text or '..' in Path(text).parts:
                raise ValueError()
            self.path = Path(text) if Path(text).is_absolute() else Path.cwd() / text
            current = os.open('/', DIRECTORY)
            try:
                for component in self.path.parts[1:]:
                    next_fd = os.open(component, DIRECTORY, dir_fd=current)
                    os.close(current)
                    current = next_fd
                self.fd = current
            except BaseException:
                os.close(current)
                raise
        except (OSError, ValueError, TypeError):
            raise DiagnosticFailure('REPO_PATH_REJECTED') from None

    def close(self):
        if self.fd is not None:
            os.close(self.fd)
            self.fd = None

    def evidence_path(self, value, kind):
        code = kind + '_PATH_REJECTED'
        if not isinstance(value, (str, os.PathLike)):
            raise DiagnosticFailure(code)
        raw = os.fspath(value)
        if not isinstance(raw, str) or '\\' in raw or '\0' in raw or '..' in Path(raw).parts:
            raise DiagnosticFailure(code)
        path = Path(raw)
        try:
            if path.is_absolute():
                path = path.relative_to(self.path)
        except ValueError:
            raise DiagnosticFailure(code) from None
        suffix = '.json' if kind == 'SUMMARY' else '.log'
        if len(path.parts) < 2 or path.parts[0] != '.koe-evidence' or path.suffix != suffix:
            raise DiagnosticFailure(code)
        return path

    def directory(self, parts):
        current = os.dup(self.fd)
        try:
            for component in parts:
                next_fd = os.open(component, DIRECTORY, dir_fd=current)
                os.close(current)
                current = next_fd
            return current
        except BaseException:
            os.close(current)
            raise

    def read(self, relative, limit, kind):
        parent = None
        fd = None
        try:
            parent = self.directory(relative.parts[:-1])
            fd = os.open(relative.name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=parent)
            info = os.fstat(fd)
            if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1:
                raise DiagnosticFailure(kind + '_PATH_REJECTED')
            if info.st_size > limit:
                raise DiagnosticFailure(kind + '_TOO_LARGE')
            content = bytearray()
            while len(content) <= limit:
                block = os.read(fd, min(65536, limit + 1 - len(content)))
                if not block:
                    break
                content.extend(block)
            if len(content) > limit:
                raise DiagnosticFailure(kind + '_TOO_LARGE')
            return bytes(content).decode('utf-8', errors='replace')
        except FileNotFoundError:
            raise DiagnosticFailure(kind + '_MISSING') from None
        except OSError as error:
            code = '_PATH_REJECTED' if error.errno in (errno.ELOOP, errno.ENOTDIR) else '_UNREADABLE'
            raise DiagnosticFailure(kind + code) from None
        finally:
            if fd is not None:
                os.close(fd)
            if parent is not None:
                os.close(parent)


def swift_code(text):
    """Erase comments/string literals, including raw/multiline strings; retain line numbers."""
    output = list(text)
    index = 0
    while index < len(text):
        start = index
        if text.startswith('//', index):
            end = text.find('\n', index)
            index = len(text) if end < 0 else end
        elif text.startswith('/*', index):
            index += 2
            depth = 1
            while index < len(text) and depth:
                if text.startswith('/*', index): depth += 1; index += 2
                elif text.startswith('*/', index): depth -= 1; index += 2
                else: index += 1
        else:
            quote = index
            while quote < len(text) and text[quote] == '#': quote += 1
            if quote >= len(text) or text[quote] != '"':
                index += 1
                continue
            hashes = text[index:quote]
            delimiter = '"""' if text.startswith('"""', quote) else '"'
            closing = delimiter + hashes
            escape = '\\' + hashes
            index = quote + len(delimiter)
            while index < len(text):
                if text.startswith(escape, index): index += len(escape) + 1
                elif text.startswith(closing, index): index += len(closing); break
                else: index += 1
        for position in range(start, min(index, len(text))):
            if output[position] != '\n': output[position] = ' '
    return ''.join(output)


class SourceIndex:
    def __init__(self, repo):
        self.repo = repo
        self.files = {}
        self.swift_tests = set()
        self.python_tests = {}
        self.total = 0
        self.entries = 0
        self.limited = False
        for prefix in SOURCE_ROOTS:
            try:
                fd = repo.directory(Path(prefix).parts)
            except OSError:
                continue
            try:
                self.walk(fd, Path(prefix), 0)
            finally:
                os.close(fd)
        for package in ('KoeKit', 'KoeProbe', 'KoeCLI'):
            self.add(Path('apps/apple') / package / 'Package.swift')

    def walk(self, fd, prefix, depth):
        if depth > 16 or self.total >= MAX_SOURCE_TOTAL or len(self.files) >= MAX_SOURCE_FILES or self.entries >= MAX_SOURCE_ENTRIES:
            self.limited = True
            return
        with os.scandir(fd) as entries:
            names = []
            for entry in entries:
                if len(names) >= 2048 or self.entries >= MAX_SOURCE_ENTRIES:
                    self.limited = True
                    break
                self.entries += 1
                names.append(entry.name)
        for name in sorted(names):
            if name.startswith('.') or name in ('__pycache__', 'venv', 'node_modules'):
                continue
            if self.total >= MAX_SOURCE_TOTAL or len(self.files) >= MAX_SOURCE_FILES:
                self.limited = True
                return
            try:
                info = os.stat(name, dir_fd=fd, follow_symlinks=False)
                if stat.S_ISDIR(info.st_mode):
                    child = os.open(name, DIRECTORY, dir_fd=fd)
                    try: self.walk(child, prefix / name, depth + 1)
                    finally: os.close(child)
                elif stat.S_ISREG(info.st_mode) and SOURCE_NAME.fullmatch(name):
                    self.add(prefix / name)
            except OSError:
                continue

    def add(self, relative):
        if self.total >= MAX_SOURCE_TOTAL or len(self.files) >= MAX_SOURCE_FILES:
            self.limited = True
            return
        try:
            text = self.repo.read(relative, min(MAX_SOURCE_BYTES, MAX_SOURCE_TOTAL - self.total), 'SOURCE')
        except DiagnosticFailure:
            return
        self.total += len(text.encode('utf-8'))
        self.files[str(relative)] = (relative.name, len(text.splitlines()))
        if relative.suffix == '.swift' and 'Tests' in relative.parts:
            pending = 0
            for line in swift_code(text).splitlines():
                if re.search(r'@Test\b', line): pending = 16
                match = re.search(r'\bfunc\s+(' + IDENTIFIER + r')\s*\(', line)
                if match:
                    name = match.group(1)
                    if pending or name.startswith('test'): self.swift_tests.add(name)
                    pending = 0
                pending = max(0, pending - 1)
        elif relative.name.startswith('test_') and relative.suffix == '.py':
            try: tree = ast.parse(text)
            except (SyntaxError, ValueError, RecursionError): return
            for node in ast.walk(tree):
                if not isinstance(node, ast.ClassDef): continue
                for method in node.body:
                    if isinstance(method, (ast.FunctionDef, ast.AsyncFunctionDef)) and method.name.startswith('test_'):
                        canonical = relative.stem + '.' + node.name + '.' + method.name
                        if len(canonical) <= 180 and re.fullmatch(r'[A-Za-z_][A-Za-z0-9_.]*', canonical):
                            for qualifier in (relative.stem + '.' + node.name, canonical):
                                self.python_tests[(method.name, qualifier)] = canonical

    def location(self, raw, line):
        if len(line) > 7 or not line.isascii() or not line.isdigit(): return None
        number = int(line)
        if '\\' in raw or '\0' in raw or '..' in Path(raw).parts: return None
        path = Path(raw)
        if path.is_absolute():
            try: path = path.relative_to(self.repo.path)
            except ValueError: return None
        if len(path.parts) == 1:
            matches = [name for name, (base, _) in self.files.items() if base == path.name]
        else:
            matches = [str(path)] if str(path) in self.files else []
        if len(matches) != 1: return None
        basename, count = self.files[matches[0]]
        if not 1 <= number <= count: return None
        return dict(basename=basename, line=number)


def operational(line):
    lower = line.lower()
    if 'library not loaded:' in lower and 'dyld' in lower: return 'DYLD_LIBRARY_NOT_LOADED'
    if 'timeoutexpired' in lower or 'timed out' in lower: return 'TIMEOUT'
    if ('permission denied' in lower or 'operation not permitted' in lower) and ('swift' in lower or 'compiler' in lower): return 'COMPILER_PERMISSION'
    if 'permission denied' in lower or 'operation not permitted' in lower: return 'PERMISSION_DENIED'
    if re.search(r'(?:codesign|code ?signing).*\b(?:failed|error|not allowed|required)\b', lower): return 'CODESIGN_FAILURE'
    if 'no such file or directory' in lower or 'does not exist' in lower or "doesn't exist" in lower: return 'PATH_MISSING'
    return None


def parse_log(text, index, python=False):
    records = []
    active = None
    truncated = False
    lines = text.splitlines()
    if len(lines) > MAX_LINES: truncated = True
    for original in lines[:MAX_LINES]:
        if len(original) > MAX_LINE_CHARS:
            truncated = True
            continue
        line = ANSI.sub('', original)
        if python:
            header = re.match(r'^(?:FAIL|ERROR): (' + IDENTIFIER + r') \(([A-Za-z_][A-Za-z0-9_.]{0,240})\)', line)
            if header:
                active = dict(reason='UNKNOWN')
                qualifier = header.group(2)
                canonical = index.python_tests.get((header.group(1), qualifier))
                if canonical is None and qualifier.startswith('tests.'):
                    canonical = index.python_tests.get((header.group(1), qualifier[6:]))
                if canonical: active['test_id'] = canonical
                records.append(active)
                continue
            location = re.match(r'^\s*File "([^"]+)", line ([0-9]{1,7})(?:,|$)', line)
            if active is not None and location:
                source = index.location(*location.groups())
                if source: active['source'] = source
                continue
            exception = re.match(r'^(?:[A-Za-z_][A-Za-z0-9_]*\.)*([A-Za-z_][A-Za-z0-9_]*):', line)
            if exception and exception.group(1) in EXCEPTIONS:
                name = exception.group(1)
                reason = {'AssertionError': 'PYTHON_ASSERTION', 'ImportError': 'PYTHON_IMPORT',
                          'ModuleNotFoundError': 'PYTHON_IMPORT', 'TimeoutExpired': 'TIMEOUT',
                          'TimeoutError': 'TIMEOUT', 'FileNotFoundError': 'PATH_MISSING',
                          'PermissionError': 'PERMISSION_DENIED'}.get(name, 'PYTHON_EXCEPTION')
                if active is None: active = {}; records.append(active)
                active.update(reason=reason, exception=name)
                continue
        else:
            compile_error = re.match(r'^(.+\.swift):([0-9]{1,7}):(?:[0-9]+:)?\s*(?:fatal )?error:', line)
            issue = 'recorded an issue' in line
            failed = bool(re.search(r'\bTest(?: Case)? .+\bfailed\b', line))
            if compile_error or issue or failed:
                record = dict(reason='SWIFT_COMPILE_ERROR' if compile_error else 'SWIFT_ISSUE' if issue else 'SWIFT_TEST_FAILURE')
                test = re.search(r'\bTest (?:[A-Za-z_][A-Za-z0-9_]*\.)*(' + IDENTIFIER + r')\s*\(', line)
                if not test: test = re.search(r"Test Case '-\[[A-Za-z0-9_.]+ (" + IDENTIFIER + r")\]'", line)
                if test and test.group(1) in index.swift_tests: record['test_id'] = test.group(1)
                location = compile_error or re.search(r'\bat (.+?\.swift):([0-9]{1,7})(?::|\b)', line)
                if location:
                    source = index.location(location.group(1), location.group(2))
                    if source: record['source'] = source
                code = operational(line)
                if code: record['reason'] = code
                records.append(record)
                continue
        code = operational(line)
        if code: records.append(dict(reason=code))
    unique = []
    seen = set()
    for record in records:
        key = json.dumps(record, sort_keys=True)
        if key not in seen:
            unique.append(record); seen.add(key)
    if len(unique) > MAX_RECORDS: truncated = True
    return unique[:MAX_RECORDS] or [dict(reason='UNKNOWN')], truncated


def diagnose(repo, summary=DEFAULT_SUMMARY):
    result = dict(schema=1, checkout_head=None, status='unavailable', reason='UNKNOWN', failures=[], truncated=False)
    managed = None
    try:
        managed = ManagedRepo(repo)
        path = managed.evidence_path(summary, 'SUMMARY')
        try:
            value = json.loads(managed.read(path, MAX_SUMMARY_BYTES, 'SUMMARY'))
        except (ValueError, RecursionError):
            raise DiagnosticFailure('SUMMARY_INVALID') from None
        if not isinstance(value, dict) or type(value.get('schema')) is not int or value['schema'] != 1 or not isinstance(value.get('checks'), list) or len(value['checks']) > 128:
            raise DiagnosticFailure('SUMMARY_INVALID')
        if not all(isinstance(row, dict) and row.get('status') in ('passed', 'failed', 'blocked') for row in value['checks']):
            raise DiagnosticFailure('SUMMARY_INVALID')
        environment = value.get('environment')
        head = environment.get('head') if isinstance(environment, dict) else None
        if not isinstance(head, str) or not re.fullmatch(r'[0-9a-f]{40}', head):
            raise DiagnosticFailure('CHECKOUT_HEAD_UNAVAILABLE')
        # check.py records rev-parse HEAD here. Never substitute a source/PR head.
        result.update(checkout_head=head, status='available', reason='OK')
        rows = [row for row in value['checks'] if row['status'] in ('failed', 'blocked')]
        if not rows:
            result['reason'] = 'CHECK_PLAN_BLOCKED' if value.get('status') == 'blocked' else 'NO_FAILED_CHECKS'
            return result
        index = SourceIndex(managed)
        if len(rows) > MAX_FAILURES or index.limited: result['truncated'] = True
        for row in rows[:MAX_FAILURES]:
            name = row.get('name')
            if not isinstance(name, str) or name not in CHECKS:
                result['failures'].append(dict(check='UNKNOWN', records=[dict(reason='CHECK_NAME_UNKNOWN')]))
                continue
            if 'evidence' not in row:
                records, clipped = [dict(reason='LOG_NOT_RECORDED')], False
            else:
                try:
                    log = managed.evidence_path(row['evidence'], 'LOG')
                    records, clipped = parse_log(managed.read(log, MAX_LOG_BYTES, 'LOG'), index, name in ('python-regressions', 'delegator-tests'))
                except DiagnosticFailure as error:
                    records, clipped = [dict(reason=error.code)], False
            result['failures'].append(dict(check=name, records=records))
            result['truncated'] |= clipped
    except DiagnosticFailure as error:
        result.update(status='unavailable', reason=error.code)
    except Exception:
        # Never let an unexpected exception publish argv, paths, payloads or a traceback.
        result.update(status='unavailable', reason='UNKNOWN')
    finally:
        if managed is not None: managed.close()
    return result


class SafeArguments(argparse.ArgumentParser):
    def error(self, message):
        raise DiagnosticFailure('INVALID_ARGUMENT')


def main(argv=None):
    parser = SafeArguments(description=__doc__, add_help=False)
    parser.add_argument('--repo', default='.')
    parser.add_argument('--summary', default=DEFAULT_SUMMARY)
    try:
        args = parser.parse_args(argv)
        result = diagnose(args.repo, args.summary)
    except (DiagnosticFailure, KeyboardInterrupt) as error:
        code = error.code if isinstance(error, DiagnosticFailure) else 'INTERRUPTED'
        result = dict(schema=1, checkout_head=None, status='unavailable', reason=code, failures=[], truncated=False)
    print(json.dumps(result, sort_keys=True, separators=(',', ':')))
    return 1 if result['status'] == 'unavailable' else 0


if __name__ == '__main__':
    raise SystemExit(main())
