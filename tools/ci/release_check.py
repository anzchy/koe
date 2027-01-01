"""Checks the app and the archive that tools/package_release.sh is about to publish.

Findings are fixed codes. The matching text, file name or path is never printed.
"""
import argparse
import ast
from collections import Counter, namedtuple
import json
import os
from pathlib import Path
import plistlib
import pwd
import re
import stat
import struct
import sys
import zipfile

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / '.agents/skills/koe-delegator/scripts'))
sys.path.insert(0, str(ROOT / 'tools/ci'))
from check import DEMO_MARKER, KEYCHAIN_CHECK_OPTION
from credential_guard import _owner_parameter_node

Facts = namedtuple('Facts', 'version identifier minimum architectures descriptions')
Machine = namedtuple('Machine', 'home user full_name checkout')

EXPECTED = frozenset('Contents/' + name for name in (
    'Info.plist', 'PkgInfo', 'MacOS/koe', 'Resources/Assets.car', '_CodeSignature/CodeResources',
    'Resources/GRDB_GRDB.bundle/Contents/Info.plist', 'Resources/GRDB_GRDB.bundle/Contents/Resources/PrivacyInfo.xcprivacy'))
FOLDERS = frozenset(str(parent) for name in EXPECTED for parent in Path(name).parents if str(parent) != '.')
DESCRIPTIONS = ('NSBluetoothAlwaysUsageDescription', 'NSLocalNetworkUsageDescription')
SENSITIVE_NAME = re.compile(r'^\.env(\..*)?$|^\.signing|\.(provisionprofile|mobileprovision|p12|pfx|pem|key|cer|crt|keychain(-db)?)$', re.I)
# A card key and the transport configuration are 32 hexadecimal digits. The compiler
# writes names of the same form, always after an underscore.
KEY_LIKE = re.compile(rb'(?<![0-9A-Za-z_])[0-9A-Fa-f]{32}(?![0-9A-Za-z])|-----BEGIN ')
CPU = {0x0100000c: 'arm64', 0x01000007: 'x86_64'}


def project_facts(root):
    """What the project says. Raises ValueError if it is written in a way not understood here."""
    apple = Path(root) / 'apps/apple'
    project = (apple / 'project.yml').read_text(encoding='utf-8')
    target = re.split(r'\n  Koe:\n', project)[1]
    target = re.split(r'\n(?:  )?\S', target)[0]

    def one(pattern, text):
        found = re.findall(pattern, text, re.M)
        if len(found) != 1: raise ValueError('PROJECT_NOT_UNDERSTOOD')
        return found[0]

    # No setting means Xcode's standard architectures, which are both of these.
    if re.search(r'ARCHS', project): raise ValueError('PROJECT_NOT_UNDERSTOOD')
    version = one(r"^ +CFBundleShortVersionString: '([0-9]+\.[0-9]+\.[0-9]+)'$", target)
    with (apple / 'KoeApp/Info.plist').open('rb') as stream: info = plistlib.load(stream)
    if info.get('CFBundleShortVersionString') != version: raise ValueError('PROJECT_VERSIONS_DIFFER')
    return Facts(version=version,
                 identifier=one(r'^ +PRODUCT_BUNDLE_IDENTIFIER: ([A-Za-z0-9.-]+)$', target),
                 minimum=one(r"^  deploymentTarget:\n    macOS: '([0-9]+\.[0-9]+)'$", project),
                 architectures={'arm64', 'x86_64'}, descriptions={key: info[key] for key in DESCRIPTIONS})


def this_machine():
    user = pwd.getpwuid(os.getuid())
    return Machine(home=user.pw_dir, user=user.pw_name, full_name=user.pw_gecos.split(',')[0], checkout=str(ROOT))


def known_hotspot_values(root):
    """The one hotspot value this repository holds, as identified by the credential policy."""
    name = 'getseed-cli/wifi_download_probe.py'
    path = Path(root) / name
    if not path.exists(): return []
    node = _owner_parameter_node(ast.parse(path.read_text(encoding='utf-8')), name)
    if node is None: raise ValueError('HOTSPOT_VALUE_NOT_IDENTIFIED')
    return [node.value]


def slices(data):
    """(architecture, bytes) for each part of a program."""
    if struct.unpack_from('>I', data)[0] == 0xcafebabe:
        count = struct.unpack_from('>I', data, 4)[0]
        if count > 8: raise ValueError()
        for index in range(count):
            cpu, _, offset, size, _ = struct.unpack_from('>5I', data, 8 + 20 * index)
            if offset + size > len(data): raise ValueError()
            yield CPU.get(cpu, 'other'), data[offset:offset + size]
    else:
        yield CPU.get(struct.unpack_from('<I', data, 4)[0], 'other'), data


def signature_codes(blob):
    """codesign shows one architecture only, so the embedded signature is read here."""
    magic, _, count = struct.unpack_from('>3I', blob)
    if magic != 0xfade0cc0 or count > 32: raise ValueError()
    codes, directories = set(), 0
    for index in range(count):
        offset = struct.unpack_from('>2I', blob, 12 + 8 * index)[1]
        magic, length = struct.unpack_from('>2I', blob, offset)
        if magic == 0xfade0c02: # code directory
            directories += 1
            version, flags = struct.unpack_from('>2I', blob, offset + 8)
            if not flags & 2: codes.add('NOT_AD_HOC_SIGNED')
            if version >= 0x20200 and struct.unpack_from('>I', blob, offset + 48)[0]: codes.add('SIGNED_WITH_A_TEAM')
        elif magic == 0xfade0b01 and length > 8: # holds the certificates
            codes.add('SIGNED_WITH_A_CERTIFICATE')
    return codes if directories else codes | {'NOT_AD_HOC_SIGNED'}


def program_codes(data, facts):
    codes, found = set(), []
    major, minor = map(int, facts.minimum.split('.'))
    try:
        for architecture, part in slices(data):
            found.append(architecture)
            magic, _, _, _, count = struct.unpack_from('<5I', part)
            if magic != 0xfeedfacf: raise ValueError()
            offset, minimum, signed = 32, None, False
            for _ in range(count):
                command, size = struct.unpack_from('<2I', part, offset)
                if size < 8: raise ValueError()
                if command == 0x32: minimum = struct.unpack_from('<2I', part, offset + 8)
                if command == 0x1d:
                    start, length = struct.unpack_from('<2I', part, offset + 8)
                    codes |= signature_codes(part[start:start + length])
                    signed = True
                offset += size
            if not signed: codes.add('NOT_AD_HOC_SIGNED')
            if minimum != (1, major << 16 | minor << 8): codes.add('MINIMUM_SYSTEM_DIFFERS') # 1 is macOS
    except (struct.error, ValueError):
        return {'PROGRAM_UNREADABLE'}
    if sorted(found) != sorted(facts.architectures): codes.add('ARCHITECTURES_DIFFER')
    return codes


def info_codes(data, facts):
    try: info = plistlib.loads(data)
    except Exception: return {'INFO_UNREADABLE'}
    codes = set()
    if info.get('CFBundleShortVersionString') != facts.version: codes.add('VERSION_DIFFERS')
    if (info.get('CFBundleIdentifier'), info.get('CFBundleExecutable')) != (facts.identifier, 'koe'): codes.add('IDENTITY_DIFFERS')
    if info.get('LSMinimumSystemVersion') != facts.minimum: codes.add('MINIMUM_SYSTEM_DIFFERS')
    if any(info.get(key) != text for key, text in facts.descriptions.items()): codes.add('DESCRIPTION_DIFFERS')
    return codes


def content_codes(data, machine, hotspot):
    codes = set()

    def holds(text, word=False):
        for encoding in ('utf-8', 'utf-16-le'):
            pattern = re.escape(text.encode(encoding))
            if word: pattern = rb'(?<![0-9A-Za-z])' + pattern + rb'(?!\0?[0-9A-Za-z])'
            if re.search(pattern, data, re.I): return True
        return False

    if DEMO_MARKER in data: codes.add('DEMO_CONTENT')
    if KEYCHAIN_CHECK_OPTION in data: codes.add('KEYCHAIN_CHECK')
    if KEY_LIKE.search(data): codes.add('KEY_LIKE_VALUE')
    if any(holds(value) for value in hotspot): codes.add('HOTSPOT_VALUE')
    if any(holds(path) for path in ('/Users/', machine.home, machine.checkout) if len(path) > 1): codes.add('BUILD_PATH')
    if any(holds(name, word=True) for name in (machine.user, machine.full_name) if name): codes.add('BUILD_USER')
    return codes


def check_app(app, facts, machine, hotspot):
    """Sorted codes of everything wrong with the app; empty if it may be published."""
    app = Path(app)
    if app.is_symlink() or not app.is_dir(): return ['APP_MISSING']
    codes, found = set(), set()
    for path in app.rglob('*'):
        name = path.relative_to(app).as_posix()
        mode = path.lstat().st_mode
        if stat.S_ISDIR(mode):
            if name not in FOLDERS: codes.add('UNEXPECTED_FILE')
            continue
        found.add(name)
        if name not in EXPECTED: codes.add('SENSITIVE_FILE' if SENSITIVE_NAME.search(path.name) else 'UNEXPECTED_FILE')
        if not stat.S_ISREG(mode):
            codes.add('LINK_IN_APP')
            continue
        data = path.read_bytes()
        codes |= content_codes(data, machine, hotspot)
        if name == 'Contents/Info.plist': codes |= info_codes(data, facts)
        if name == 'Contents/MacOS/koe':
            codes |= program_codes(data, facts)
            if mode & 0o111 != 0o111: codes.add('NOT_EXECUTABLE')
    if EXPECTED - found: codes.add('MISSING_FILE')
    return sorted(codes)


def check_archive(path):
    """Names and kinds only. The unpacked app is checked again as a whole."""
    try:
        with zipfile.ZipFile(path) as archive:
            items, comment = archive.infolist(), archive.comment
            if archive.testzip() is not None: return ['ARCHIVE_UNREADABLE']
    except (OSError, zipfile.BadZipFile): return ['ARCHIVE_UNREADABLE']
    files = Counter(item.filename for item in items if not item.is_dir())
    folders = {item.filename.rstrip('/') for item in items if item.is_dir()}
    plain = all(stat.S_IFMT(item.external_attr >> 16) in (0, stat.S_IFREG, stat.S_IFDIR) for item in items)
    if (files != Counter('koe.app/' + name for name in EXPECTED) or comment or not plain
            or not folders <= {'koe.app', *('koe.app/' + name for name in FOLDERS)}):
        return ['ARCHIVE_CONTENT_DIFFERS']
    return []


def report(kind, codes):
    print(json.dumps(dict(check='release-' + kind, status='FAIL' if codes else 'PASS', findings=codes), sort_keys=True))
    return 1 if codes else 0


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('kind', choices=('version', 'app', 'archive'))
    parser.add_argument('path', nargs='?', type=Path)
    args = parser.parse_args(argv)
    if (args.path is None) != (args.kind == 'version'): parser.error('app and archive need a path')
    try:
        if args.kind == 'archive': return report('archive', check_archive(args.path))
        facts = project_facts(ROOT)
        if args.kind == 'version':
            print(facts.version)
            return 0
        return report('app', check_app(args.path, facts, this_machine(), known_hotspot_values(ROOT)))
    except Exception: # the text of an error may hold a path
        return report(args.kind, ['CHECK_COULD_NOT_RUN'])


if __name__ == '__main__':
    raise SystemExit(main())
