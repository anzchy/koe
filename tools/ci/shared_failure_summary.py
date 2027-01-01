"""Bounded private snapshot transport to the existing diagnostic CLI, not a parser."""
import argparse
from contextlib import ExitStack
import json
import os
from pathlib import Path
import re
import stat
import subprocess
import sys
import uuid

# Transport mirrors the frozen consumer's 1 MiB limit, plus one oversize sentinel
# byte. The existing consumer remains authoritative about parsing and attribution.
LOG_LIMIT = 1024 * 1024
SUMMARY_LIMIT = 65536
DIRECTORY = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
UNAVAILABLE = 'SHARED_FAILURE_DIAGNOSTICS_UNAVAILABLE'


def unavailable(head=None):
    return dict(schema=1, checkout_head=head, status='unavailable', reason=UNAVAILABLE,
                failures=[], truncated=False)


def path_parts(value):
    text = os.fspath(value)
    if (not isinstance(text, str) or '\\' in text or '..' in Path(text).parts
            or any(ord(c) < 32 or ord(c) == 127 for c in text)):
        raise ValueError()
    return Path(os.path.abspath(text))


def absolute_directory(path, stack):
    current = os.open('/', DIRECTORY)
    stack.callback(os.close, current)
    for part in path.parts[1:]:
        current = os.open(part, DIRECTORY, dir_fd=current)
        stack.callback(os.close, current)
    return current


def owned_directory(parent, name, stack, *, create=False, private=False):
    if create:
        os.mkdir(name, mode=0o700, dir_fd=parent)  # Exclusive: never reuse a leaf.
    fd = os.open(name, DIRECTORY, dir_fd=parent)
    stack.callback(os.close, fd)
    info = os.fstat(fd)
    mode = stat.S_IMODE(info.st_mode)
    if info.st_uid != os.getuid() or mode & 0o022 or private and mode != 0o700:
        raise ValueError()
    return fd


def same_directory(parent, name, fd):
    named = os.stat(name, dir_fd=parent, follow_symlinks=False)
    held = os.fstat(fd)
    return stat.S_ISDIR(named.st_mode) and (named.st_dev, named.st_ino) == (held.st_dev, held.st_ino)


def write_new(directory, name, data):
    fd = os.open(name, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600, dir_fd=directory)
    with os.fdopen(fd, 'wb') as stream:
        stream.write(data)
        stream.flush()
        info = os.fstat(stream.fileno())
        if (not stat.S_ISREG(info.st_mode) or info.st_nlink != 1
                or info.st_uid != os.getuid() or stat.S_IMODE(info.st_mode) != 0o600):
            raise ValueError()


def snapshot(repo, source, head, exit_code):
    repo, source = path_parts(repo), path_parts(source)
    if repo != Path.cwd() or source.name != 'command.log' or not source.parent.name.startswith('koe-apple-ci.'):
        raise ValueError()
    with ExitStack() as stack:
        anchor = absolute_directory(repo, stack)
        owner = os.fstat(anchor)
        if owner.st_uid != os.getuid() or stat.S_IMODE(owner.st_mode) & 0o022:
            raise ValueError()
        try:
            os.mkdir('.koe-evidence', mode=0o700, dir_fd=anchor)
        except FileExistsError:
            pass
        evidence = owned_directory(anchor, '.koe-evidence', stack)
        leaf_name = 'shared-failure-' + uuid.uuid4().hex
        leaf = owned_directory(evidence, leaf_name, stack, create=True, private=True)
        source_parent = absolute_directory(source.parent, stack)
        info = os.fstat(source_parent)
        if info.st_uid != os.getuid() or stat.S_IMODE(info.st_mode) != 0o700:
            raise ValueError()
        fd = os.open(source.name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=source_parent)
        with os.fdopen(fd, 'rb') as stream:
            before = os.fstat(stream.fileno())
            if not stat.S_ISREG(before.st_mode) or before.st_nlink != 1 or before.st_uid != os.getuid():
                raise ValueError()
            data = stream.read(LOG_LIMIT + 1)
            after = os.fstat(stream.fileno())
            if (before.st_size, before.st_mtime_ns, before.st_ctime_ns) != (after.st_size, after.st_mtime_ns, after.st_ctime_ns):
                raise ValueError()
        relative = Path('.koe-evidence') / leaf_name
        write_new(leaf, 'shared.log', data)
        summary = dict(schema=1, status='failed', environment={'head': head}, checks=[
            dict(name='koekit-tests', status='failed', kind='swift', exit_code=exit_code,
                 evidence=str(relative / 'shared.log'))])
        write_new(leaf, 'summary.json', (json.dumps(summary, separators=(',', ':')) + '\n').encode())
        if not same_directory(anchor, '.koe-evidence', evidence) or not same_directory(evidence, leaf_name, leaf):
            raise ValueError()
        # The CLI reopens by its descriptor-relative rules; verify the repository
        # pathname still identifies this anchored directory before handing it off.
        current = absolute_directory(repo, stack)
        held = os.fstat(current)
        if (owner.st_dev, owner.st_ino) != (held.st_dev, held.st_ino):
            raise ValueError()
        return repo, relative / 'summary.json'


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--repo', default='.')
    parser.add_argument('--log', required=True)
    parser.add_argument('--head', required=True)
    parser.add_argument('--exit-code', required=True, type=int)
    parser.add_argument('--realclock', action='store_true')
    args = parser.parse_args(argv)
    if args.realclock:
        return realclock_main(args)
    head = args.head if re.fullmatch(r'[a-f0-9]{40}', args.head) else None
    try:
        if head is None or args.exit_code == 0:
            raise ValueError()
        repo, summary = snapshot(args.repo, args.log, head, args.exit_code)
        consumer = Path(__file__).with_name('apple_check_diagnostics.py')
        if consumer.is_symlink() or not consumer.is_file():
            raise ValueError()
        process = subprocess.run([sys.executable, '-B', str(consumer), '--repo', str(repo), '--summary', str(summary)],
                                 capture_output=True, text=True, check=False)
        # Forward only the bounded envelope produced by the unchanged consumer.
        # Never forward stderr, an interpreter failure or arbitrary raw text.
        if len(process.stdout.encode()) > SUMMARY_LIMIT:
            raise ValueError()
        value = json.loads(process.stdout)
        if (not isinstance(value, dict) or set(value) != {'schema', 'checkout_head', 'status', 'reason', 'failures', 'truncated'}
                or type(value.get('schema')) is not int or value['schema'] != 1
                or value.get('status') not in ('available', 'unavailable')
                or not isinstance(value.get('failures'), list) or type(value.get('truncated')) is not bool):
            raise ValueError()
        if process.returncode and value['status'] != 'unavailable':
            raise ValueError()
        if value['status'] == 'available' and value['checkout_head'] != head:
            raise ValueError()
        print(json.dumps(value, sort_keys=True, separators=(',', ':')))
        return process.returncode
    except (OSError, ValueError, TypeError, KeyError, subprocess.SubprocessError):
        print(json.dumps(unavailable(head), sort_keys=True, separators=(',', ':')))
        return 1


def realclock_main(args):
    # Separate envelope: existing schema-1 failure output remains byte-compatible.
    import realclock_observation as observation
    head = args.head if re.fullmatch(r'[a-f0-9]{40}', args.head) else None
    source = None
    try:
        if head is None or args.exit_code == 0:
            raise ValueError()
        source = observation.cli_binding(Path(args.repo).resolve(), head)
        repo, summary = snapshot(args.repo, args.log, head, args.exit_code)
        value = observation.read_snapshot(repo, summary, head, source)
    except Exception:
        value = observation.unavailable(head, source)
    print(observation.SAFE_PREFIX + json.dumps(value, sort_keys=True, separators=(',', ':')))
    return 0 if value['status'] == 'available' else 1


if __name__ == '__main__':
    raise SystemExit(main())
