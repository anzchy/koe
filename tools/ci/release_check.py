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

Facts = namedtuple('Facts', 'version identifier minimum architectures descriptions notices')
Machine = namedtuple('Machine', 'home user full_name checkout')

PROGRAM = 'Contents/MacOS/koe'
NOTICES = 'ThirdPartyLicenses.txt'
EXPECTED = frozenset('Contents/' + name for name in (
    'Info.plist', 'PkgInfo', 'MacOS/koe', 'Resources/Assets.car', 'Resources/' + NOTICES, '_CodeSignature/CodeResources',
    'Resources/GRDB_GRDB.bundle/Contents/Info.plist', 'Resources/GRDB_GRDB.bundle/Contents/Resources/PrivacyInfo.xcprivacy'))
FOLDERS = frozenset(str(parent) for name in EXPECTED for parent in Path(name).parents if str(parent) != '.')
# Everything that is compiled into the app and is not ours: package and its source folders.
THIRD_PARTY = {'GRDB.swift': ('GRDB', 'Sources')}
# Any line that speaks of a copyright, however it is written. Too much is found rather than
# too little: a line that is not in the notices stops the package until somebody has looked.
COPYRIGHT = re.compile(r'copyright|\u00a9|&copy;|\(c\)\s*[0-9]{4}', re.I)
# What is compiled into the app and is ours. Tests are not.
SOURCES = ('KoeApp/App', 'KoeApp/Sources', 'KoeKit/Sources')
DESCRIPTIONS = ('NSBluetoothAlwaysUsageDescription', 'NSLocalNetworkUsageDescription')
SENSITIVE_NAME = re.compile(r'^\.env(\..*)?$|^\.signing|\.(provisionprofile|mobileprovision|p12|pfx|pem|key|cer|crt|keychain(-db)?)$', re.I)
# A card key and the transport configuration are 32 hexadecimal digits. The compiler
# writes names of the same form, always after an underscore. Of the letters and digits that
# can stand in front, only 0x is looked for.
KEY_LIKE = re.compile(rb'(?:(?<![0-9A-Za-z_])|(?<=0[xX]))[0-9A-Fa-f]{32}(?![0-9A-Za-z])|-----BEGIN |'
                      rb'(?:(?<!\0[0-9A-Za-z_]\0)|(?<=0\0[xX]\0))(?:[0-9A-Fa-f]\0){32}(?![0-9A-Za-z]\0)|' + re.escape('-----BEGIN '.encode('utf-16-le')))
# Where a word ends. In UTF-8 a zero byte ends the text and the next one may follow at once.
# In UTF-16 it is half of a letter; the zero before that letter tells it from the end of UTF-8 text.
WORD = {'utf-8': (rb'(?<![0-9A-Za-z])', rb'(?![0-9A-Za-z])'),
        'utf-16-le': (rb'(?<!\0[0-9A-Za-z]\0)', rb'(?![0-9A-Za-z]\0)')}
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
                 architectures={'arm64', 'x86_64'}, descriptions={key: info[key] for key in DESCRIPTIONS},
                 notices=(apple / 'KoeApp/App' / NOTICES).read_bytes())


def this_machine():
    user = pwd.getpwuid(os.getuid())
    return Machine(home=user.pw_dir, user=user.pw_name, full_name=user.pw_gecos.split(',')[0], checkout=str(ROOT))


class HotspotValueUnknown(Exception):
    """There is nothing to compare with, so nothing can be said about the hotspot value."""


def known_hotspot_values(root):
    """The one hotspot value this repository holds, as identified by the credential policy."""
    name = 'getseed-cli/wifi_download_probe.py'
    path = Path(root) / name
    try: node = _owner_parameter_node(ast.parse(path.read_text(encoding='utf-8')), name)
    except (OSError, ValueError, SyntaxError): node = None
    if node is None: raise HotspotValueUnknown() from None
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
                if size < 8 or offset + size > len(part): raise ValueError()
                if command == 0x32: minimum = struct.unpack_from('<2I', part, offset + 8)
                if command == 0x1d:
                    start, length = struct.unpack_from('<2I', part, offset + 8)
                    if start + length > len(part): raise ValueError()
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


def holds(data, text, word=False):
    for encoding, (before, after) in WORD.items():
        pattern = re.escape(text.encode(encoding))
        if word: pattern = before + pattern + after
        if re.search(pattern, data, re.I): return True
    return False


def source_codes(root, hotspot):
    """Swift keeps literals of up to 15 bytes inside the code, where a search of the app can miss them."""
    codes = set()
    for name in SOURCES:
        files = [path for path in (Path(root) / 'apps/apple' / name).rglob('*') if path.is_file()]
        if not files: codes.add('SOURCE_MISSING')
        if any(holds(path.read_bytes(), value) for path in files for value in hotspot): codes.add('HOTSPOT_VALUE')
    return sorted(codes)


def copyright_lines(path):
    """Each line of a text file that speaks of a copyright, without the marks of a comment."""
    data = path.read_bytes()
    if b'\0' in data: return [] # a picture or another binary file
    lines = data.decode('utf-8', 'replace').splitlines()
    return [' '.join(re.sub(r'^[\s/*#;<!-]+|[\s*/>-]+$', '', line).split()) for line in lines if COPYRIGHT.search(line)]


def license_codes(checkouts, notices):
    """The notices must hold the license and every copyright line of what was really compiled."""
    checkouts, notices = Path(checkouts), notices.decode('utf-8')
    if {path.name for path in checkouts.iterdir() if path.is_dir()} != set(THIRD_PARTY): return ['THIRD_PARTY_CODE_DIFFERS']
    licenses, lines = [], []
    for package, folders in THIRD_PARTY.items():
        licenses.append((checkouts / package / 'LICENSE').read_text(encoding='utf-8').strip())
        for folder in folders:
            files = [path for path in (checkouts / package / folder).rglob('*') if path.is_file()]
            if not files: return ['THIRD_PARTY_CODE_DIFFERS']
            for path in files: lines += copyright_lines(path)
    given = {' '.join(line.split()) for line in notices.splitlines()}
    complete = all(text and text in notices for text in licenses) and given.issuperset(lines)
    return [] if complete else ['LICENSE_NOTICE_INCOMPLETE']


def content_codes(data, machine, hotspot):
    codes = set()
    if DEMO_MARKER in data: codes.add('DEMO_CONTENT')
    if KEYCHAIN_CHECK_OPTION in data: codes.add('KEYCHAIN_CHECK')
    if KEY_LIKE.search(data): codes.add('KEY_LIKE_VALUE')
    if any(holds(data, value) for value in hotspot): codes.add('HOTSPOT_VALUE')
    if any(holds(data, path) for path in ('/Users/', machine.home, machine.checkout) if len(path) > 1): codes.add('BUILD_PATH')
    if any(holds(data, name, word=True) for name in (machine.user, machine.full_name) if name): codes.add('BUILD_USER')
    return codes


def permissions(name, folder):
    """The same on every Mac: readable by everybody, changed by the owner only."""
    return 0o755 if folder or name == PROGRAM else 0o644


def check_app(app, facts, machine, hotspot):
    """Sorted codes of everything wrong with the app; empty if it may be published."""
    app = Path(app)
    if app.is_symlink() or not app.is_dir(): return ['APP_MISSING']
    codes, found = set(), set()
    if stat.S_IMODE(app.stat().st_mode) != permissions('', True): codes.add('PERMISSIONS_DIFFER')
    for path in app.rglob('*'):
        name = path.relative_to(app).as_posix()
        mode = path.lstat().st_mode
        if not stat.S_ISLNK(mode) and stat.S_IMODE(mode) != permissions(name, stat.S_ISDIR(mode)): codes.add('PERMISSIONS_DIFFER')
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
        if name == 'Contents/Resources/' + NOTICES and (not data.strip() or data != facts.notices): codes.add('LICENSE_NOTICE_DIFFERS')
        if name == PROGRAM:
            codes |= program_codes(data, facts)
            if mode & 0o111 != 0o111: codes.add('NOT_EXECUTABLE')
    if EXPECTED - found: codes.add('MISSING_FILE')
    return sorted(codes)


def check_archive(path):
    """Names, kinds and permissions only. The unpacked app is checked again as a whole."""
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
    if any(stat.S_IMODE(item.external_attr >> 16) != permissions(item.filename[len('koe.app/'):], item.is_dir()) for item in items):
        return ['PERMISSIONS_DIFFER']
    return []


def report(kind, codes):
    print(json.dumps(dict(check='release-' + kind, status='FAIL' if codes else 'PASS', findings=codes), sort_keys=True))
    return 1 if codes else 0


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('kind', choices=('version', 'source', 'licenses', 'app', 'archive'))
    parser.add_argument('path', nargs='?', type=Path)
    args = parser.parse_args(argv)
    if (args.path is None) != (args.kind in ('version', 'source')): parser.error('licenses, app and archive need a path')
    try:
        if args.kind == 'archive': return report('archive', check_archive(args.path))
        if args.kind == 'source': return report('source', source_codes(ROOT, known_hotspot_values(ROOT)))
        facts = project_facts(ROOT)
        if args.kind == 'licenses': return report('licenses', license_codes(args.path, facts.notices))
        if args.kind == 'version':
            print(facts.version)
            return 0
        return report('app', check_app(args.path, facts, this_machine(), known_hotspot_values(ROOT)))
    except HotspotValueUnknown: return report(args.kind, ['HOTSPOT_VALUE_UNKNOWN'])
    except Exception: # the text of an error may hold a path
        return report(args.kind, ['CHECK_COULD_NOT_RUN'])


if __name__ == '__main__':
    raise SystemExit(main())
