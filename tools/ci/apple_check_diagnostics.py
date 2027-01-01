#!/usr/bin/env python3
"""Bounded console diagnostics with opt-in private hosted Apple failure bundles."""
import argparse
import ast
import errno
import hashlib
import json
import os
from pathlib import Path
import re
import stat
import platform
import subprocess
import sysconfig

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
CHECKS = frozenset(('koekit-tests', 'koe-app-tests', 'probe-tests', 'cli-replay', 'ios-shared-build',
                   'native-app-build', 'contracts', 'command-safety', 'credentials',
                   'swift-credentials', 'python-regressions', 'python-native-regressions', 'delegator-tests'))
EXCEPTIONS = frozenset(('AssertionError', 'ImportError', 'ModuleNotFoundError', 'TypeError',
    'NameError', 'AttributeError', 'ValueError', 'KeyError', 'IndexError', 'OSError',
    'FileNotFoundError', 'PermissionError', 'RuntimeError', 'TimeoutError', 'SyntaxError',
    'IndentationError', 'CalledProcessError', 'TimeoutExpired', 'JSONDecodeError',
    'NotImplementedError', 'RecursionError', 'UnicodeDecodeError'))
# Closed, public type names only. Match the complete empty-value spelling in a
# verified Swift Testing issue; never guess a type from a message or source line.
SWIFT_CAUGHT_EXCEPTIONS = frozenset(('DownloadTestTimeout', 'CancellationError'))
SOURCE_ROOTS = ('apps/apple/KoeKit/Sources', 'apps/apple/KoeKit/Tests',
    'apps/apple/KoeProbe/Core', 'apps/apple/KoeProbe/Tests', 'apps/apple/KoeProbe/App',
    'apps/apple/KoeApp/App', 'apps/apple/KoeApp/Sources', 'apps/apple/KoeApp/Tests',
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

    def read_bytes(self, relative, limit, kind):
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
            return bytes(content)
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

    def read(self, relative, limit, kind):
        return self.read_bytes(relative, limit, kind).decode('utf-8', errors='replace')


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
        self.public_symbols = set()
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
        for package in ('KoeKit', 'KoeProbe', 'KoeCLI', 'KoeApp'):
            self.add(Path('apps/apple') / package / 'Package.swift')
        # One known repository launcher source supplies public C API names for
        # compiler/linker diagnostics. Never read installed headers or emit code.
        self.add(Path('tools/p0/ReadOnlyLauncher.m'))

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
        if relative.suffix == '.m':
            code = re.sub(r"'(?:\\.|[^'\\])*'",' ',swift_code(text))
            symbols = set(re.findall(r'\bPy[A-Za-z0-9_]{0,100}\b',code))
            self.public_symbols.update(symbols | {'_'+name for name in symbols})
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
                names = [alias.name for alias in node.names] if isinstance(node,ast.Import) else [node.module] if isinstance(node,ast.ImportFrom) else []
                self.public_symbols.update(name for name in names if isinstance(name,str) and len(name) <= 180 and re.fullmatch(r'[A-Za-z_][A-Za-z0-9_.]*',name))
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


def swift_issue_details(line, index):
    result = dict(issue_kind='unknown')
    # Support the unparameterized reporter envelope only. Parameter values and
    # unverified locations cannot supply a forged issue body or exception type.
    match = re.fullmatch(r'\s*✘ Test (?:' + IDENTIFIER + r'\.)*(' + IDENTIFIER +
        r')\([A-Za-z0-9_,: ]*\) recorded an issue at ([^:\r\n]+\.swift):([0-9]{1,7}):[1-9][0-9]{0,6}: (.*)', line)
    if not match or match.group(1) not in index.swift_tests or not index.location(match.group(2), match.group(3)):
        return result
    detail = match.group(4)
    if detail.startswith('Caught error: '):
        result['issue_kind'] = 'caught-error'
        rendered = detail[len('Caught error: '):]
        for name in SWIFT_CAUGHT_EXCEPTIONS:
            if rendered == name + '()':
                result['exception'] = name
                break
    elif detail.startswith('Expectation failed: '):
        result['issue_kind'] = 'expectation'
    return result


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
                if issue and not compile_error: record.update(swift_issue_details(line, index))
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
                    records, clipped = parse_log(managed.read(log, MAX_LOG_BYTES, 'LOG'), index, name in ('python-regressions', 'python-native-regressions', 'delegator-tests'))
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


BUNDLE_DIRECTORY = 'koe-apple-failure-bundle'
BUNDLE_CHECKS = ('probe-tests', 'python-regressions')
BUNDLE_FILES = ('probe-tests.log', 'python-regressions.log', 'manifest.json', 'toolchain.json')
BUNDLE_MAX_BYTES = 256 * 1024
BUNDLE_MAX_LINES = 2000
SYSCONFIG_KEYS = ('INCLUDEPY', 'LIBDIR', 'LDLIBRARY', 'PYTHONFRAMEWORK', 'PYTHONFRAMEWORKPREFIX', 'Py_ENABLE_SHARED')


def create_bundle(repo, summary=DEFAULT_SUMMARY, *, failure=False, runner_environment='',
                  runner_os='', runner_label='', private_repo=False, source_head=None,
                  runner_paths=None, config_getter=None, versions_getter=None):
    return _create_bundle(repo, summary, failure=failure, runner_environment=runner_environment,
        runner_os=runner_os, runner_label=runner_label, private_repo=private_repo, source_head=source_head,
        runner_paths=runner_paths, config_getter=config_getter, versions_getter=versions_getter)


class SafeArguments(argparse.ArgumentParser):
    def error(self, message):
        raise DiagnosticFailure('INVALID_ARGUMENT')


def main(argv=None):
    parser = SafeArguments(description=__doc__, add_help=False)
    parser.add_argument('--repo', default='.')
    parser.add_argument('--summary', default=DEFAULT_SUMMARY)
    parser.add_argument('--bundle', action='store_true')
    parser.add_argument('--failure', action='store_true')
    parser.add_argument('--runner-environment', default='')
    parser.add_argument('--runner-os', default='')
    parser.add_argument('--runner-label', default='')
    parser.add_argument('--private-repo', choices=('true','false'), default='false')
    parser.add_argument('--source-head')
    try:
        args = parser.parse_args(argv)
        result = diagnose(args.repo, args.summary)
        if args.bundle:
            result['bundle'] = create_bundle(args.repo,args.summary,failure=args.failure,
                runner_environment=args.runner_environment,runner_os=args.runner_os,runner_label=args.runner_label,
                private_repo=args.private_repo == 'true',source_head=args.source_head)
    except (DiagnosticFailure, KeyboardInterrupt) as error:
        code = error.code if isinstance(error, DiagnosticFailure) else 'INTERRUPTED'
        result = dict(schema=1, checkout_head=None, status='unavailable', reason=code, failures=[], truncated=False)
    except Exception:
        result = dict(schema=1,checkout_head=None,status='unavailable',reason='UNKNOWN',failures=[],truncated=False)
    print(json.dumps(result, sort_keys=True, separators=(',', ':')))
    return 1 if result['status'] == 'unavailable' or result.get('bundle',{}).get('status','created') != 'created' else 0


BUNDLE_INPUT_BYTES = 8 * 1024 * 1024
BUNDLE_INPUT_LINES = 50000
RUNNER_PATH_KEYS = ('HOME', 'GITHUB_WORKSPACE', 'RUNNER_TEMP')
SAFE_COMPONENTS = frozenset(('Library', 'Frameworks', 'Python.framework', 'Versions', 'Current',
    'Python', 'Python.h', 'bin', 'lib', 'include', 'opt', 'usr', 'local', 'homebrew', 'Cellar',
    'hostedtoolcache', 'arm64', 'x86_64', 'Applications', 'Contents', 'Developer', 'SDKs'))
PUBLIC_COMPILER_NAMES = frozenset(('Py_Initialize', '_Py_Initialize', 'Py_InitializeFromConfig',
    'Py_InitializeEx', 'Py_Finalize', 'Py_FinalizeEx', 'Py_NewRef', 'Py_XNewRef', 'Py_DecRef',
    'Py_IncRef', 'PyObject', 'PyTypeObject', 'PyStatus', 'PyConfig', 'ob_refcnt', 'ob_type',
    'PyObject_Call', 'PyObject_CallObject', 'PyErr_Occurred', 'PyErr_Print', 'PyErr_SetString',
    'PyRun_SimpleString', 'Testing', 'Foundation', 'Swift', 'Python', 'KoeProbeCore', 'KoeKit'))
SAFE_WORDS = frozenset(('error fatal warning note no member named in struct type identifier undeclared '
    'undefined symbol symbols for architecture scope cannot find module not found expected actual '
    'value received invalid incompatible missing library loaded reason tried referenced from version '
    'failed failure failures errors tests test ran Ran OK FAILED FAIL ERROR AssertionError ImportError '
    'ModuleNotFoundError TypeError ValueError RuntimeError PermissionError FileNotFoundError '
    'SyntaxError NameError AttributeError TimeoutError Traceback most recent call last File line '
    'true false True False None nil null equal unequal return code exit signal SIGABRT SIGSEGV '
    'SIGBUS SIGILL Abort trap abort dyld clang linker command compilation compile build '
    'operation permitted permission denied file directory does exist such or is required unable '
    'open output input include header framework linking link debug debugging Compile CompileSwift '
    'Test Suite passed recorded an issue after with seconds s and of to the as at a on by '
    'Expectation first final marker build complete Build complete began started run run_with '
    'HOME WORKSPACE RUNNER_TEMP ABS PATH STRING TEXT NUMBER HEX ID REDACTED TOKEN URL '
    'LINE_REDACTED SOURCE_CONTEXT_REDACTED COMMAND_REDACTED ASSERTION_DETAIL_REDACTED '
    'Authorization Bearer auth_key token api_key credential secret password').split())


def safe_component(value):
    return (value in SAFE_COMPONENTS or bool(re.fullmatch(r'\d{1,4}(?:\.\d{1,4}){0,3}', value)) or
            bool(re.fullmatch(r'(?:lib)?python\d+(?:\.\d+)*(?:\.(?:dylib|so|a))?', value)) or
            bool(re.fullmatch(r'Xcode[-_\d.]*\.app', value)))


class BundleRedactor:
    def __init__(self, paths, index):
        self.roots = sorted(((value.rstrip('/'), {'HOME':'<HOME>', 'GITHUB_WORKSPACE':'<WORKSPACE>',
            'RUNNER_TEMP':'<RUNNER_TEMP>'}[key]) for key, value in paths.items()), key=lambda item: -len(item[0]))
        self.index = index
        self.words = set(SAFE_WORDS) | set(PUBLIC_COMPILER_NAMES) | index.swift_tests | index.public_symbols
        for canonical in index.python_tests.values():
            self.words.update(canonical.split('.')); self.words.add(canonical)
        for name in index.files:
            self.words.update(Path(name).parts)

    def path(self, raw):
        prefix = '<ABS>'
        tail = raw.lstrip('/')
        for root, label in self.roots:
            if raw == root or raw.startswith(root + '/'):
                prefix, tail = label, raw[len(root):].lstrip('/')
                break
        if prefix == '<WORKSPACE>' and tail in self.index.files:
            return re.sub(r'(?i)[0-9a-f]{32,}', '[HEX]', prefix + '/' + tail)
        components = [part if safe_component(part) or part in {base for base,_ in self.index.files.values()} else '[PATH]' for part in tail.split('/') if part]
        return re.sub(r'(?i)[0-9a-f]{32,}', '[HEX]', prefix + ('/' + '/'.join(components) if components else ''))

    def message(self, text):
        text = ANSI.sub('', text)
        if any(ord(char) < 32 and char not in '\t\r' for char in text):
            raise DiagnosticFailure('UNSAFE_LOG')
        text = re.sub(r'https?://\S+', '[URL]', text)
        text = re.sub(r'(?i)\bBearer\s+[^\s,;]+', 'Bearer [REDACTED]', text)
        text = re.sub(r'(?i)\b(?:auth[_-]?key|token|api[_-]?key|secret|password|credential|serial|sn)\b\s*[:=].*', '[REDACTED]', text)
        text = re.sub(r'\b(?:gh[pousr]_|github_pat_|sk-)[A-Za-z0-9_-]+', '[TOKEN]', text)
        text = re.sub(r'(?i)\b[0-9a-f]{32,}\b', '[HEX]', text)
        text = re.sub(r'(?i)\b[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}\b', '[ID]', text)
        text = re.sub(r'\b\d{8,}\b', '[NUMBER]', text)
        def quoted(match):
            value = match.group(2)
            if value.startswith('/'): value = self.path(value)
            elif value not in PUBLIC_COMPILER_NAMES and value not in self.index.public_symbols and value not in self.index.swift_tests and value not in self.index.files and not safe_component(value): value = '[STRING]'
            return match.group(1) + value + match.group(1)
        text = re.sub(r'''(['"])([^'"\n]*)\1''', quoted, text)
        text = re.sub(r'(?<![A-Za-z0-9_<>\]])/[^\s\x00-\x20<>\[\]"\'(),;:]+', lambda match:self.path(match.group()), text)
        text = text.translate(str.maketrans({'✘':'FAIL', '✔':'PASS', '◇':'TEST', '↳':'DETAIL', '→':'->'}))
        text = re.sub(r'[A-Za-z_][A-Za-z0-9_.-]*',
            lambda match:match.group() if match.group() in self.words or safe_component(match.group()) else '[TEXT]', text)
        if not text.isascii(): raise DiagnosticFailure('UNSAFE_LOG')
        return text.strip()

    def log(self, raw):
        try: text = raw.decode('utf-8', errors='strict')
        except UnicodeError: raise DiagnosticFailure('UNSAFE_LOG') from None
        lines = text.splitlines()
        if len(lines) > BUNDLE_INPUT_LINES: raise DiagnosticFailure('LOG_TOO_MANY_LINES')
        if '\0' in text or re.search(r'\x1b(?!\[[0-?]*[ -/]*[@-~])', text):
            raise DiagnosticFailure('UNSAFE_LOG')
        output, recognized = [], 0
        for number, line in enumerate(lines, 1):
            clean = ANSI.sub('', line)
            if len(clean) > 16384:
                value = '[LINE_REDACTED]'
            elif re.match(r'^\s*(?:\d+\s*\||[|^~]|↳)', clean):
                value = '[SOURCE_CONTEXT_REDACTED]'
            elif re.match(r'^\s*(?:cd |\$ |Command line|Failed frontend command)', clean):
                value = '[COMMAND_REDACTED]'
            elif re.search(r'(?:\.swift|\.m|\.h|\.c|\.cc):\d+(?::\d+)?:\s*(?:fatal )?(?:error|warning|note):', clean) or re.match(r'^(?:error:|fatal error:|ld:|clang:|dyld|Undefined symbols|Abort trap:|SIG[A-Z]+)', clean):
                value = self.message(re.split(r'Command line:', clean, maxsplit=1)[0]); recognized += 1
            elif re.match(r'^\s*File "[^"\n]+", line \d+', clean) or clean.startswith('Traceback ('):
                value = self.message(clean); recognized += 1
            elif re.match(r'^(?:'+'|'.join(sorted(EXCEPTIONS))+r'):', clean):
                value = self.message(clean); recognized += 1
            elif re.search(r'\bTest case passing \d+ arguments?',clean):
                value = '[PARAMETER_CASE_REDACTED]'; recognized += 1
            elif re.match(r'^(?:FAIL|ERROR):', clean) or re.search(r'\b(?:Test|Suite) .*(?:recorded an issue|failed|passed|started)', clean):
                # Remove all subtest/parameter values; retain verified static ID
                # through the original console layer and structural log text.
                clean = re.sub(r'\s+with \d+ arguments?.*?(?= at |$)', ' ', clean)
                clean = re.sub(r'\)\s*\([^)]*=[^)]*\)', ') [REDACTED]', clean)
                value = self.message(clean); recognized += 1
            elif re.match(r'^(?:Ran \d+ tests?|FAILED\s*\(|OK\b|Test run with |[.FE]+$|[-=]{3,}$)', clean):
                value = self.message(clean); recognized += 1
            elif not clean.strip(): value = ''
            else: value = '[LINE_REDACTED]'
            output.append(f'{number}: {value}\n')
        if not recognized: raise DiagnosticFailure('UNSAFE_LOG')
        rendered, clipped = truncate_bundle(output)
        def count(pattern):
            match = re.search(pattern, text, re.M)
            return int(match.group(1)) if match else None
        observations = dict(
            unittest_failures=count(r'^FAILED\s*\([^\n]*?failures=(\d{1,7})'),
            unittest_errors=count(r'^FAILED\s*\([^\n]*?errors=(\d{1,7})'),
            swift_issues=count(r'Test run with[^\n]*failed[^\n]*with (\d{1,7}) issues?'),
            compiler_error=bool(re.search(r'(?m)(?:\.(?:swift|m|h|c|cc):\d+(?::\d+)?:\s*(?:fatal )?error:|^(?:error:|clang:.*error:|ld:))', text)),
            signal=bool(re.search(r'\b(?:SIGABRT|SIGSEGV|SIGBUS|SIGILL|Abort trap:|signal [0-9]+)', text)))
        return rendered, dict(original_lines=len(lines), retained_lines=len(rendered.splitlines()), truncated=clipped, observations=observations)


def truncate_bundle(lines):
    raw = ''.join(lines).encode()
    if len(lines) <= BUNDLE_MAX_LINES and len(raw) <= BUNDLE_MAX_BYTES: return raw.decode(), False
    marker = '[TRUNCATED: bounded head/tail]\n'
    budget = (BUNDLE_MAX_BYTES-len(marker.encode())) // 2
    half = (BUNDLE_MAX_LINES-1) // 2
    head, tail, used = [], [], 0
    for line in lines[:half]:
        size = len(line.encode())
        if used + size > budget: break
        head.append(line); used += size
    used = 0
    for line in reversed(lines[len(head):]):
        size = len(line.encode())
        if len(tail) >= half or used + size > budget: break
        tail.append(line); used += size
    return ''.join(head)+marker+''.join(reversed(tail)), True


def collect_versions():
    versions = dict(python=platform.python_version(), macos=platform.mac_ver()[0], swift=None, xcode=None, xcode_build=None)
    for command, key, pattern in ((['/usr/bin/xcrun','swift','--version'], 'swift', r'Swift version ([0-9]+(?:\.[0-9]+){1,3})'),
                                  (['/usr/bin/xcodebuild','-version'], 'xcode', r'Xcode ([0-9]+(?:\.[0-9]+){1,3})')):
        try:
            process = subprocess.run(command, capture_output=True, text=True, timeout=5, check=False)
            match = re.search(pattern, process.stdout) if process.returncode == 0 else None
            if match: versions[key] = match.group(1)
            if key == 'xcode' and process.returncode == 0:
                build = re.search(r'Build version ([0-9]{1,4}[A-Z][A-Za-z0-9]{1,10})\b', process.stdout)
                if build: versions['xcode_build'] = build.group(1)
        except (OSError, subprocess.SubprocessError): pass
    return versions


def collect_toolchain(redactor, config_getter, versions_getter):
    values = {key:config_getter(key) for key in SYSCONFIG_KEYS}
    config = {}
    for key, value in values.items():
        if key == 'Py_ENABLE_SHARED': config[key] = value if type(value) is int and value in (0,1) else None
        elif value is None or value == '': config[key] = value
        elif not isinstance(value,str) or len(value) > 4096 or any(ord(char) < 32 for char in value) or '\\' in value or '..' in Path(value).parts:
            raise DiagnosticFailure('UNSAFE_TOOLCHAIN')
        elif key in ('INCLUDEPY','LIBDIR','PYTHONFRAMEWORKPREFIX'):
            if not Path(value).is_absolute(): raise DiagnosticFailure('UNSAFE_TOOLCHAIN')
            config[key] = redactor.path(value)
        else: config[key] = value if safe_component(value) else '[VALUE]'
    versions = {}
    actual = versions_getter()
    for key in ('python','macos','swift','xcode','xcode_build'):
        value = actual.get(key) if isinstance(actual,dict) else None
        pattern = r'[0-9]{1,4}[A-Z][A-Za-z0-9]{1,10}' if key == 'xcode_build' else r'[0-9]{1,4}(?:\.[0-9]{1,4}){1,3}'
        versions[key] = value if isinstance(value,str) and len(value) <= 32 and re.fullmatch(pattern,value) else None
    def candidate(parent, child):
        if not isinstance(parent,str) or not parent or not Path(parent).is_absolute() or not child:
            return dict(path=None, exists=None)
        path = Path(parent) / child
        try: exists = path.exists()
        except OSError: exists = None
        return dict(path=redactor.path(str(path)), exists=exists)
    library = values['LDLIBRARY'] if isinstance(values['LDLIBRARY'],str) and safe_component(values['LDLIBRARY']) else None
    framework = values['PYTHONFRAMEWORK']
    framework_child = framework+'.framework/'+framework if framework == 'Python' else None
    return dict(schema=1, versions=versions, sysconfig=config, candidates=dict(
        include_python_h=candidate(values['INCLUDEPY'],'Python.h'),
        library=candidate(values['LIBDIR'],library),
        framework=candidate(values['PYTHONFRAMEWORKPREFIX'],framework_child)))


def selected_runner_paths(values=None):
    values = os.environ if values is None else values
    return {key:values.get(key,'') for key in RUNNER_PATH_KEYS}


def _create_bundle(repo, summary, *, failure, runner_environment, runner_os, runner_label,
                   private_repo, source_head, runner_paths, config_getter, versions_getter):
    result = dict(status='unavailable', reason='UNKNOWN', files=[])
    if failure is not True or runner_environment != 'github-hosted' or runner_os != 'macOS' or runner_label != 'macos-26' or private_repo is not True:
        result['reason'] = 'BUNDLE_CONDITIONS_NOT_MET'; return result
    managed = temporary = None
    output_fd = None
    created = False
    written = []
    try:
        managed = ManagedRepo(repo)
        path = managed.evidence_path(summary,'SUMMARY')
        try: value = json.loads(managed.read(path,MAX_SUMMARY_BYTES,'SUMMARY'))
        except (ValueError,RecursionError): raise DiagnosticFailure('SUMMARY_INVALID') from None
        if not isinstance(value,dict) or type(value.get('schema')) is not int or value['schema'] != 1 or not isinstance(value.get('checks'),list) or len(value['checks']) > 128:
            raise DiagnosticFailure('SUMMARY_INVALID')
        if not all(isinstance(row,dict) and row.get('status') in ('passed','failed','blocked') for row in value['checks']):
            raise DiagnosticFailure('SUMMARY_INVALID')
        environment = value.get('environment',{})
        if not isinstance(environment,dict) or not isinstance(environment.get('os'),str) or not re.fullmatch(r'26\.[0-9]+(?:\.[0-9]+)?',environment['os']):
            raise DiagnosticFailure('BUNDLE_CONDITIONS_NOT_MET')
        head = environment.get('head')
        if not isinstance(head,str) or not re.fullmatch(r'[0-9a-f]{40}',head): raise DiagnosticFailure('CHECKOUT_HEAD_UNAVAILABLE')
        if not isinstance(source_head,str) or not re.fullmatch(r'[0-9a-f]{40}',source_head): raise DiagnosticFailure('BUNDLE_CONTEXT_UNSAFE')
        rows = []
        for name in BUNDLE_CHECKS:
            aliases = (name, 'python-native-regressions') if name == 'python-regressions' else (name,)
            selected = [row for row in value['checks'] if isinstance(row,dict) and row.get('name') in aliases and row.get('status') == 'failed']
            if len(selected) > 1: raise DiagnosticFailure('SUMMARY_INVALID')
            # Keep the fixed upload allowlist and legacy local row support.
            rows.extend(dict(row, name=name) for row in selected)
        if not rows: raise DiagnosticFailure('NO_ELIGIBLE_FAILED_LOGS')
        paths = selected_runner_paths(runner_paths)
        for path_value in paths.values():
            if not isinstance(path_value,str) or not path_value or len(path_value) > 4096 or not Path(path_value).is_absolute() or '\\' in path_value or any(ord(char) < 32 for char in path_value) or '..' in Path(path_value).parts:
                raise DiagnosticFailure('BUNDLE_CONTEXT_UNSAFE')
        if Path(paths['GITHUB_WORKSPACE']) != managed.path: raise DiagnosticFailure('BUNDLE_CONTEXT_UNSAFE')
        try: temporary = ManagedRepo(paths['RUNNER_TEMP'])
        except DiagnosticFailure: raise DiagnosticFailure('BUNDLE_CONTEXT_UNSAFE') from None
        try: os.stat(BUNDLE_DIRECTORY,dir_fd=temporary.fd,follow_symlinks=False)
        except FileNotFoundError: pass
        else: raise DiagnosticFailure('BUNDLE_OUTPUT_EXISTS')
        redactor = BundleRedactor(paths,SourceIndex(managed))
        payloads, entries = {}, []
        for row in rows:
            log = managed.evidence_path(row.get('evidence'),'LOG')
            raw = managed.read_bytes(log,BUNDLE_INPUT_BYTES,'LOG')
            sanitized, metadata = redactor.log(raw)
            name = row['name']+'.log'
            payloads[name] = sanitized.encode()
            entries.append(dict(check=row['name'], file=name, original_sha256=hashlib.sha256(raw).hexdigest(), original_bytes=len(raw), **metadata))
        manifest = dict(schema=1, source_head=source_head, checkout_head=head, logs=entries)
        toolchain = collect_toolchain(redactor,config_getter or sysconfig.get_config_var,versions_getter or collect_versions)
        if not isinstance(toolchain['versions']['macos'],str) or not toolchain['versions']['macos'].startswith('26.'):
            raise DiagnosticFailure('BUNDLE_CONDITIONS_NOT_MET')
        for name, content in (('manifest.json',manifest),('toolchain.json',toolchain)):
            payloads[name] = (json.dumps(content,sort_keys=True,separators=(',',':'))+'\n').encode()
            if len(payloads[name]) > MAX_SUMMARY_BYTES: raise DiagnosticFailure('BUNDLE_METADATA_TOO_LARGE')
        # Never stage raw logs. Create exclusively; on failure remove only files
        # owned by this invocation. Upload is conditional on this step's success.
        os.mkdir(BUNDLE_DIRECTORY,mode=0o700,dir_fd=temporary.fd); created = True
        output_fd = os.open(BUNDLE_DIRECTORY,DIRECTORY,dir_fd=temporary.fd)
        for name in BUNDLE_FILES:
            if name not in payloads: continue
            fd = os.open(name,os.O_WRONLY|os.O_CREAT|os.O_EXCL|os.O_NOFOLLOW,0o600,dir_fd=output_fd)
            written.append(name)
            with os.fdopen(fd,'wb') as stream: stream.write(payloads[name])
        current = os.stat(BUNDLE_DIRECTORY,dir_fd=temporary.fd,follow_symlinks=False)
        held = os.fstat(output_fd)
        if not stat.S_ISDIR(current.st_mode) or (current.st_dev,current.st_ino) != (held.st_dev,held.st_ino) or set(os.listdir(output_fd)) != set(payloads):
            raise DiagnosticFailure('BUNDLE_OUTPUT_UNSAFE')
        for name, content in payloads.items():
            info = os.stat(name,dir_fd=output_fd,follow_symlinks=False)
            if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1 or info.st_size != len(content):
                raise DiagnosticFailure('BUNDLE_OUTPUT_UNSAFE')
        result = dict(status='created',reason='OK',files=[name for name in BUNDLE_FILES if name in payloads])
    except DiagnosticFailure as error: result['reason'] = error.code
    except Exception: result['reason'] = 'UNKNOWN'
    finally:
        if created and result['status'] != 'created':
            if output_fd is not None:
                for name in written:
                    try: os.unlink(name,dir_fd=output_fd)
                    except OSError: pass
            try: os.rmdir(BUNDLE_DIRECTORY,dir_fd=temporary.fd)
            except OSError: pass
        if output_fd is not None: os.close(output_fd)
        if temporary is not None: temporary.close()
        if managed is not None: managed.close()
    return result


if __name__ == '__main__':
    raise SystemExit(main())
