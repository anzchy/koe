"""The public package: what the check refuses, and that a refusal leaves no package."""
import contextlib
import hashlib
import io
import os
from pathlib import Path
import plistlib
import shutil
import stat
import struct
import subprocess
import sys
import tempfile
import unittest
from unittest import mock
import zipfile

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / 'tools/ci'))
import release_check as rc

SCRIPT = ROOT / 'tools/package_release.sh'
# Synthetic. None of these belongs to a real person, Mac or card.
MACHINE = rc.Machine(home='/Users/synthetic-owner', user='synthetic-owner', full_name='Synthetic Person',
                     checkout='/Volumes/synthetic-disk/checkout')
HOTSPOT = 'synthetic-hotspot-value'
HEX = '0123456789abcdef' * 2
ARM, INTEL = 0x0100000c, 0x01000007
NOTICES = ROOT / 'apps/apple/KoeApp/App' / rc.NOTICES
NOTICES_IN_APP = 'Contents/Resources/' + rc.NOTICES
SOURCES = ('KoeApp/App', 'KoeApp/Sources', 'KoeKit/Sources') # not taken from the check


def signature(team=False, certificate=False, adhoc=True):
    """A minimal embedded signature: one code directory and the slot for a certificate."""
    name, group = b'com.anzchy.koe\0', b'SYNTHETIC0\0'
    directory = struct.pack('>10I', 0xfade0c02, 52 + len(name) + len(group), 0x20400, 2 if adhoc else 0, 0, 52, 0, 0, 0, 0)
    directory += struct.pack('>3I', 0, 0, 52 + len(name) if team else 0) + name + group
    wrapper = struct.pack('>2I', 0xfade0b01, 8 + (16 if certificate else 0)) + b'c' * (16 if certificate else 0)
    header = 12 + 16
    return struct.pack('>7I', 0xfade0cc0, header + len(directory) + len(wrapper), 2, 0, header,
                       0x10000, header + len(directory)) + directory + wrapper


def thin(cpu, text=b'', minimum=26 << 16, signed=True, **options):
    body = text + b'\0'
    start = 32 + 24 + (16 if signed else 0)
    commands = struct.pack('<6I', 0x32, 24, 1, minimum, 27 << 16, 0)
    blob = signature(**options) if signed else b''
    if signed:
        commands += struct.pack('<4I', 0x1d, 16, start + len(body), len(blob))
    return struct.pack('<8I', 0xfeedfacf, cpu, 0, 2, 2 if signed else 1, len(commands), 0, 0) + commands + body + blob


def fat(*parts):
    offset, header, body = 8 + 20 * len(parts), struct.pack('>2I', 0xcafebabe, len(parts)), b''
    for cpu, data in parts:
        header += struct.pack('>5I', cpu, 0, offset + len(body), len(data), 0)
        body += data
    return header + body


def binary(text=b'', **options):
    return fat((INTEL, thin(INTEL, text, **options)), (ARM, thin(ARM, text, **options)))


def make_app(folder, program=None, info=None):
    app = Path(folder) / 'koe.app'
    for name in rc.EXPECTED:
        (app / name).parent.mkdir(parents=True, exist_ok=True)
        (app / name).write_bytes(b'synthetic')
    with (ROOT / 'apps/apple/KoeApp/Info.plist').open('rb') as stream:
        values = plistlib.load(stream)
    values.update(CFBundleExecutable='koe', CFBundleIdentifier='com.anzchy.koe', LSMinimumSystemVersion='26.0')
    values.update(info or {})
    (app / 'Contents/Info.plist').write_bytes(plistlib.dumps({k: v for k, v in values.items() if v is not None}))
    (app / 'Contents/MacOS/koe').write_bytes(binary() if program is None else program)
    (app / NOTICES_IN_APP).write_bytes(NOTICES.read_bytes())
    set_modes(app, 0o755, 0o644)
    (app / 'Contents/MacOS/koe').chmod(0o755)
    return app


def set_modes(app, folder, file):
    for path in (app, *app.rglob('*')): path.chmod(folder if path.is_dir() else file)


class AppTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.temp = Path(temp.name)
        self.facts = rc.project_facts(ROOT)

    def codes(self, app):
        return rc.check_app(app, self.facts, MACHINE, [HOTSPOT])

    def program(self, *arguments, **options):
        folder = Path(tempfile.mkdtemp(dir=self.temp))
        return self.codes(make_app(folder, binary(*arguments, **options)))

    def test_a_clean_app_passes(self):
        self.assertEqual(self.codes(make_app(self.temp)), [])

    def test_any_certificate_team_or_missing_signature_is_refused(self):
        self.assertEqual(self.program(certificate=True), ['SIGNED_WITH_A_CERTIFICATE'])
        self.assertEqual(self.program(team=True), ['SIGNED_WITH_A_TEAM'])
        self.assertEqual(self.program(adhoc=False), ['NOT_AD_HOC_SIGNED'])
        self.assertEqual(self.program(signed=False), ['NOT_AD_HOC_SIGNED'])

    def test_every_architecture_is_checked_for_a_signature(self):
        mixed = fat((INTEL, thin(INTEL, team=True)), (ARM, thin(ARM)))
        self.assertEqual(self.codes(make_app(self.temp, mixed)), ['SIGNED_WITH_A_TEAM'])

    def test_sensitive_files_are_refused(self):
        for name in ('.env', '.env.local', '.signing.local', 'embedded.provisionprofile', 'id.p12', 'a.pem', 'a.key', 'a.cer'):
            with self.subTest(name=name):
                app = make_app(Path(tempfile.mkdtemp(dir=self.temp)))
                (app / 'Contents/Resources' / name).write_text('synthetic')
                (app / 'Contents/Resources' / name).chmod(0o644)
                self.assertEqual(self.codes(app), ['SENSITIVE_FILE'])

    def test_only_the_expected_files_are_accepted(self):
        def extra(app): (app / 'Contents/Resources/transport.json').write_text('{}')
        def missing(app): (app / 'Contents/Resources/Assets.car').unlink()
        def folder(app): (app / 'Contents/Empty').mkdir()
        def link(app):
            (app / 'Contents/PkgInfo').unlink()
            (app / 'Contents/PkgInfo').symlink_to('Info.plist')
        def mode(app): (app / 'Contents/MacOS/koe').chmod(0o644)
        for change, code in ((extra, 'UNEXPECTED_FILE'), (missing, 'MISSING_FILE'), (folder, 'UNEXPECTED_FILE'),
                             (link, 'LINK_IN_APP'), (mode, 'NOT_EXECUTABLE')):
            with self.subTest(change=change.__name__):
                app = make_app(Path(tempfile.mkdtemp(dir=self.temp)))
                change(app)
                self.assertIn(code, self.codes(app))
        self.assertEqual(self.codes(self.temp / 'absent.app'), ['APP_MISSING'])

    def test_every_file_and_folder_has_the_same_permissions_on_every_mac(self):
        for name, mode in (('Contents/Info.plist', 0o600), ('Contents/PkgInfo', 0o666), ('Contents/Resources/Assets.car', 0o755),
                           ('Contents/Resources', 0o700), ('Contents/MacOS', 0o777), ('.', 0o700),
                           ('Contents/MacOS/koe', 0o711), ('Contents/MacOS/koe', 0o777)):
            with self.subTest(name=name, mode=oct(mode)):
                app = make_app(Path(tempfile.mkdtemp(dir=self.temp)))
                (app / name).chmod(mode)
                self.assertEqual(self.codes(app), ['PERMISSIONS_DIFFER'])

    def test_license_notices_must_be_complete(self):
        for text in (b'', b' \n', NOTICES.read_bytes()[:-20]):
            with self.subTest(length=len(text)):
                app = make_app(Path(tempfile.mkdtemp(dir=self.temp)))
                (app / NOTICES_IN_APP).write_bytes(text)
                self.assertEqual(self.codes(app), ['LICENSE_NOTICE_DIFFERS'])
        app = make_app(Path(tempfile.mkdtemp(dir=self.temp)))
        (app / NOTICES_IN_APP).unlink()
        self.assertEqual(self.codes(app), ['MISSING_FILE'])

    def test_an_empty_notice_in_the_project_is_no_excuse(self):
        app = make_app(self.temp)
        (app / NOTICES_IN_APP).write_bytes(b'')
        self.facts = self.facts._replace(notices=b'')
        self.assertEqual(self.codes(app), ['LICENSE_NOTICE_DIFFERS'])

    def test_keys_configuration_and_hotspot_values_are_refused(self):
        self.assertEqual(self.program(b'x ' + HEX.encode() + b' y'), ['KEY_LIKE_VALUE'])
        self.assertEqual(self.program(b'-----BEGIN PRIVATE KEY-----'), ['KEY_LIKE_VALUE'])
        self.assertEqual(self.program(HOTSPOT.encode()), ['HOTSPOT_VALUE'])
        self.assertEqual(self.program(HOTSPOT.encode('utf-16-le')), ['HOTSPOT_VALUE'])

    def test_keys_in_utf_16_are_refused(self):
        key = HEX.encode('utf-16-le')
        for text in (key, b'Name\0' + key + b'\0\0' + 'Next'.encode('utf-16-le'), '-----BEGIN PRIVATE KEY-----'.encode('utf-16-le')):
            with self.subTest(length=len(text)): self.assertEqual(self.program(b'\0\0' + text), ['KEY_LIKE_VALUE'])
        for text in (HEX * 2, '_' + HEX): # a digest, a name made by the compiler
            with self.subTest(length=len(text)): self.assertEqual(self.program(b'\0\0' + text.encode('utf-16-le')), [])

    def test_keys_after_0x_are_refused(self):
        for prefix in ('0x', '0X', 'key=0x', '_0x', 'a0x'):
            for encoding in ('utf-8', 'utf-16-le'):
                with self.subTest(prefix=prefix, encoding=encoding):
                    self.assertEqual(self.program(b'\0\0' + (prefix + HEX + ' y').encode(encoding)), ['KEY_LIKE_VALUE'])

    def test_a_digest_after_0x_is_not_a_key(self):
        for text in ('0x' + HEX * 2, '0X' + HEX.upper() * 2, '0x' + HEX + 'ab', '0x' + HEX[:-1]):
            for encoding in ('utf-8', 'utf-16-le'):
                with self.subTest(length=len(text), encoding=encoding):
                    self.assertEqual(self.program(b'\0\0' + (text + ' y').encode(encoding)), [])

    def test_names_made_by_the_compiler_are_not_keys(self):
        self.assertEqual(self.program(b'$s3App4Item33_' + HEX.upper().encode() + b'LLV (Item in _' + HEX.upper().encode() + b')'), [])
        self.assertEqual(self.program((HEX * 2).encode()), []) # a digest

    def test_demo_and_keychain_check_are_refused(self):
        self.assertEqual(self.program(rc.DEMO_MARKER), ['DEMO_CONTENT'])
        self.assertEqual(self.program(rc.KEYCHAIN_CHECK_OPTION), ['KEYCHAIN_CHECK'])

    def test_paths_and_names_of_the_build_machine_are_refused(self):
        for text, code in ((MACHINE.home + '/x.o', 'BUILD_PATH'), ('/Users/somebody/x.o', 'BUILD_PATH'), (MACHINE.checkout, 'BUILD_PATH'),
                           ('by Synthetic-Owner.', 'BUILD_USER'), (MACHINE.full_name, 'BUILD_USER')):
            with self.subTest(text=text):
                self.assertIn(code, self.program(text.encode()))
                self.assertIn(code, self.program(text.encode('utf-16-le')))
        self.assertEqual(self.program(b'synthetic-ownership'), []) # part of another word

    def test_a_name_is_found_between_other_text(self):
        """A program stores its text end to end, with zero bytes between."""
        for name in (MACHINE.user, MACHINE.full_name):
            wide = name.encode('utf-16-le')
            for text in (b'Before\0' + name.encode() + b'\0NextString\0',
                         'Before\0'.encode('utf-16-le') + wide + '\0NextString\0'.encode('utf-16-le'),
                         b'Before\0' + wide + b'\0\0NextString\0'):
                with self.subTest(text=text): self.assertEqual(self.program(text), ['BUILD_USER'])

    def test_a_name_inside_another_word_is_not_reported(self):
        for name in (MACHINE.user, MACHINE.full_name):
            for word in ('un' + name, name + 'ship', name + '2', '7' + name):
                for encoding in ('utf-8', 'utf-16-le'):
                    with self.subTest(word=word, encoding=encoding):
                        self.assertEqual(self.program(f'\0{word}\0Next\0'.encode(encoding)), [])

    def test_every_file_is_searched_not_only_the_program(self):
        for name in rc.EXPECTED - {'Contents/Info.plist', 'Contents/MacOS/koe'}:
            with self.subTest(name=name):
                app = make_app(Path(tempfile.mkdtemp(dir=self.temp)))
                (app / name).write_text(MACHINE.home) # keeps the mode
                self.assertIn('BUILD_PATH', self.codes(app))

    def test_version_identity_system_and_descriptions_follow_the_project(self):
        for change, code in (({'CFBundleShortVersionString': '0.0.2'}, 'VERSION_DIFFERS'),
                             ({'CFBundleIdentifier': 'synthetic.other'}, 'IDENTITY_DIFFERS'),
                             ({'LSMinimumSystemVersion': '15.0'}, 'MINIMUM_SYSTEM_DIFFERS'),
                             ({'NSLocalNetworkUsageDescription': None}, 'DESCRIPTION_DIFFERS'),
                             ({'NSBluetoothAlwaysUsageDescription': 'other'}, 'DESCRIPTION_DIFFERS')):
            with self.subTest(code=code):
                self.assertEqual(self.codes(make_app(Path(tempfile.mkdtemp(dir=self.temp)), info=change)), [code])
        app = make_app(Path(tempfile.mkdtemp(dir=self.temp)))
        (app / 'Contents/Info.plist').write_text('synthetic')
        self.assertEqual(self.codes(app), ['INFO_UNREADABLE'])

    def test_architectures_and_minimum_system_of_the_program(self):
        self.assertEqual(self.program(minimum=15 << 16), ['MINIMUM_SYSTEM_DIFFERS'])
        for program, code in ((thin(ARM), 'ARCHITECTURES_DIFFER'), (fat((ARM, thin(ARM))), 'ARCHITECTURES_DIFFER'),
                              (b'synthetic', 'PROGRAM_UNREADABLE'), (binary()[:120], 'PROGRAM_UNREADABLE')):
            with self.subTest(code=code):
                self.assertEqual(self.codes(make_app(Path(tempfile.mkdtemp(dir=self.temp)), program)), [code])

    def test_a_program_that_ends_early_is_unreadable(self):
        whole = thin(ARM, certificate=True)
        # The last load command claims more than there is; then a signature without its end.
        long_command = bytearray(thin(ARM, signed=False))
        long_command[36:40] = struct.pack('<I', 4096)
        for part in (bytes(long_command), whole[:-4]):
            with self.subTest(length=len(part)):
                app = make_app(Path(tempfile.mkdtemp(dir=self.temp)), fat((INTEL, thin(INTEL)), (ARM, part)))
                self.assertEqual(self.codes(app), ['PROGRAM_UNREADABLE'])

    def test_output_names_the_rule_and_never_the_content(self):
        text = ' '.join((MACHINE.home, MACHINE.full_name, HOTSPOT, HEX)).encode()
        app = make_app(self.temp, binary(text))
        (app / 'Contents/Resources/synthetic-private-name.pem').write_bytes(text)
        output = io.StringIO()
        with contextlib.redirect_stdout(output):
            self.assertEqual(rc.report('app', self.codes(app)), 1)
        for code in ('BUILD_PATH', 'BUILD_USER', 'HOTSPOT_VALUE', 'KEY_LIKE_VALUE', 'SENSITIVE_FILE'):
            self.assertIn(code, output.getvalue())
        for hidden in ('synthetic-owner', 'Synthetic Person', HOTSPOT, HEX, 'synthetic-private-name'):
            self.assertNotIn(hidden, output.getvalue())


class ArchiveTests(unittest.TestCase):
    def codes(self, change=None):
        with tempfile.TemporaryDirectory() as temp:
            app, package = make_app(temp), Path(temp) / 'package'
            with zipfile.ZipFile(package, 'w') as target:
                for path in sorted(app.rglob('*')):
                    target.write(path, path.relative_to(temp))
                if change: change(target)
            return rc.check_archive(package)

    def test_only_the_app_is_in_the_archive(self):
        def sidecar(target): target.writestr('__MACOSX/koe.app/Contents/._Info.plist', 'x')
        def second(target): target.writestr('koe.app/../other', 'x')
        def comment(target): target.comment = b'synthetic'
        def link(target):
            item = zipfile.ZipInfo('koe.app/Contents/Link')
            item.external_attr = 0o120777 << 16
            target.writestr(item, 'Info.plist')
        self.assertEqual(self.codes(), [])
        for change in (sidecar, second, comment, link):
            with self.subTest(change=change.__name__):
                self.assertEqual(self.codes(change), ['ARCHIVE_CONTENT_DIFFERS'])

    def test_permissions_in_the_archive_are_checked(self):
        for name, mode in (('Contents/Info.plist', 0o600), ('Contents/Resources', 0o700), ('Contents/MacOS/koe', 0o644),
                           ('Contents/MacOS/koe', 0o711), ('Contents/PkgInfo', 0o666)):
            with self.subTest(name=name, mode=oct(mode)), tempfile.TemporaryDirectory() as temp:
                app, package = make_app(temp), Path(temp) / 'package'
                with zipfile.ZipFile(package, 'w') as target:
                    for path in sorted(app.rglob('*')):
                        if path == app / name: path.chmod(mode)
                        target.write(path, path.relative_to(temp))
                        if path == app / name: path.chmod(0o755)
                self.assertEqual(rc.check_archive(package), ['PERMISSIONS_DIFFER'])

    def test_a_missing_file_or_damaged_archive_is_refused(self):
        with tempfile.TemporaryDirectory() as temp:
            package = Path(temp) / 'package'
            with zipfile.ZipFile(package, 'w') as target: target.writestr('koe.app/Contents/PkgInfo', 'x')
            self.assertEqual(rc.check_archive(package), ['ARCHIVE_CONTENT_DIFFERS'])
            package.write_text('synthetic')
            self.assertEqual(rc.check_archive(package), ['ARCHIVE_UNREADABLE'])


class ProjectTests(unittest.TestCase):
    def test_facts_come_from_the_project(self):
        project = (ROOT / 'apps/apple/project.yml').read_text()
        facts = rc.project_facts(ROOT)
        self.assertIn(f"CFBundleShortVersionString: '{facts.version}'", project.split('\n  Koe:\n')[1])
        self.assertEqual((facts.identifier, facts.minimum, facts.architectures), ('com.anzchy.koe', '26.0', {'arm64', 'x86_64'}))

    def changed(self, old, new):
        with tempfile.TemporaryDirectory() as temp:
            apple = Path(temp) / 'apps/apple'
            (apple / 'KoeApp/App').mkdir(parents=True)
            shutil.copy(NOTICES, apple / 'KoeApp/App')
            text = (ROOT / 'apps/apple/project.yml').read_text()
            self.assertIn(old, text)
            (apple / 'project.yml').write_text(text.replace(old, new))
            shutil.copy(ROOT / 'apps/apple/KoeApp/Info.plist', apple / 'KoeApp/Info.plist')
            return rc.project_facts(temp)

    def test_a_project_the_check_does_not_understand_is_refused(self):
        for old, new in (("CFBundleShortVersionString: '0.0.1'", "CFBundleShortVersionString: '0.0.2'"),
                         ("CFBundleShortVersionString: '0.0.1'", "CFBundleShortVersionString: '../0.0.1'"),
                         ("    SWIFT_VERSION: '6.0'", "    SWIFT_VERSION: '6.0'\n    ARCHS: arm64"),
                         ('com.anzchy.koe\n', '$(OTHER)\n')):
            with self.subTest(new=new), self.assertRaises(ValueError):
                self.changed(old, new)

    def test_the_known_hotspot_value_is_found_without_being_repeated_here(self):
        self.assertTrue(len(rc.known_hotspot_values(ROOT)) == 1)
        with tempfile.TemporaryDirectory() as temp:
            with self.assertRaises(rc.HotspotValueUnknown): rc.known_hotspot_values(temp)
            (Path(temp) / 'getseed-cli').mkdir()
            for text in (b'', b'synthetic = 1\n', b'not python (', b'\xff'):
                (Path(temp) / 'getseed-cli/wifi_download_probe.py').write_bytes(text)
                with self.subTest(length=len(text)), self.assertRaises(rc.HotspotValueUnknown): rc.known_hotspot_values(temp)

    def test_without_a_hotspot_value_source_and_app_are_refused(self):
        with tempfile.TemporaryDirectory() as temp, mock.patch.object(rc, 'known_hotspot_values', side_effect=rc.HotspotValueUnknown):
            for arguments in (['source'], ['app', str(make_app(temp))]):
                output = io.StringIO()
                with self.subTest(kind=arguments[0]), contextlib.redirect_stdout(output):
                    self.assertEqual(rc.main(arguments), 1)
                self.assertIn('"findings": ["HOTSPOT_VALUE_UNKNOWN"]', output.getvalue())


class SourceTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        for name in SOURCES:
            (self.root / 'apps/apple' / name / 'Inner').mkdir(parents=True)
            (self.root / 'apps/apple' / name / 'Inner/Some.swift').write_text('let synthetic = 1\n')

    def test_the_hotspot_value_is_refused_in_all_source_of_the_app(self):
        self.assertEqual(rc.source_codes(self.root, [HOTSPOT]), [])
        for name in SOURCES:
            with self.subTest(name=name):
                path = self.root / 'apps/apple' / name / 'Inner/Other.swift'
                path.write_text(f'let value = "{HOTSPOT}"\n')
                self.assertEqual(rc.source_codes(self.root, [HOTSPOT]), ['HOTSPOT_VALUE'])
                path.unlink()

    def test_source_that_is_not_where_it_should_be_is_refused(self):
        shutil.rmtree(self.root / 'apps/apple' / SOURCES[0])
        self.assertEqual(rc.source_codes(self.root, [HOTSPOT]), ['SOURCE_MISSING'])

    def test_the_source_of_this_repository_passes(self):
        self.assertEqual(rc.source_codes(ROOT, rc.known_hotspot_values(ROOT)), [])


class LicenseTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.checkouts = Path(temp.name)
        self.source = self.checkouts / 'GRDB.swift/GRDB/Some.swift'
        self.source.parent.mkdir(parents=True)
        self.source.write_text('// Copyright (c) 2001 Second Synthetic\n')
        self.header = self.checkouts / 'GRDB.swift/Sources/Shim/shim.h'
        self.header.parent.mkdir(parents=True)
        self.header.write_text('#include <synthetic.h>\n')
        (self.checkouts / 'GRDB.swift/LICENSE').write_text('Copyright (C) 2000 First Synthetic\n\nSynthetic terms.\n')
        self.notices = b'x\nCopyright (C) 2000 First Synthetic\n\nSynthetic terms.\n\nCopyright (c) 2001 Second Synthetic\n'

    def test_the_license_and_every_copyright_of_the_source_are_needed(self):
        self.assertEqual(rc.license_codes(self.checkouts, self.notices), [])
        for missing in (b'Synthetic terms.', b'Copyright (c) 2001 Second Synthetic'):
            with self.subTest(missing=missing):
                self.assertEqual(rc.license_codes(self.checkouts, self.notices.replace(missing, b'')), ['LICENSE_NOTICE_INCOMPLETE'])
        (self.checkouts / 'GRDB.swift/LICENSE').write_text('')
        self.assertEqual(rc.license_codes(self.checkouts, self.notices), ['LICENSE_NOTICE_INCOMPLETE'])

    def test_every_way_to_write_a_copyright_is_found(self):
        for line in ('\u00a9 2002 Third Synthetic', 'Copyright 2002 Third Synthetic', 'Copyright \u00a9 2002 Third Synthetic', '(c) 2002 Third Synthetic',
                     'Copyright Third Synthetic', 'COPYRIGHT: Third Synthetic', 'SPDX-FileCopyrightText: 2002 Third Synthetic',
                     '&copy; 2002 Third Synthetic', 'Portions (C)2002 Third Synthetic'):
            for form in ('// {}\n', '/* {} */\n', ' *   {}\r\n', '# {}', 'let x = 1\n\n/// {}\n'):
                with self.subTest(line=line, form=form):
                    self.source.write_bytes(form.format(line).encode('utf-8'))
                    self.assertEqual(rc.license_codes(self.checkouts, self.notices), ['LICENSE_NOTICE_INCOMPLETE'])
                    self.assertEqual(rc.license_codes(self.checkouts, self.notices + line.encode('utf-8') + b'\n'), [])

    def test_part_of_a_copyright_line_is_not_enough(self):
        self.source.write_text('// Copyright 2001 Second\n')
        notices = self.notices + b'Copyright 2001 Second Synthetic\n'
        self.assertEqual(rc.license_codes(self.checkouts, notices), ['LICENSE_NOTICE_INCOMPLETE'])

    def test_every_kind_of_source_file_is_searched(self):
        for name in ('GRDB/Some.c', 'GRDB/Some.h', 'GRDB/Inner/Some.mm', 'GRDB/Some.metal', 'GRDB/Some', 'Sources/Shim/Other.h'):
            with self.subTest(name=name):
                path = self.checkouts / 'GRDB.swift' / name
                path.parent.mkdir(exist_ok=True)
                path.write_text('/* Copyright 2002 Third Synthetic */\n')
                self.assertEqual(rc.license_codes(self.checkouts, self.notices), ['LICENSE_NOTICE_INCOMPLETE'])
                path.unlink()

    def test_code_and_pictures_are_not_a_copyright(self):
        self.source.write_text('// Copyright (c) 2001 Second Synthetic\nlet value = call(c)\nlet other = (c) + 2002\n')
        (self.source.parent / 'Some.png').write_bytes(b'\x89PNG\0\xc2\xa9\n')
        self.assertEqual(rc.license_codes(self.checkouts, self.notices), [])

    def test_a_source_folder_that_moved_is_refused(self):
        shutil.rmtree(self.header.parent)
        self.assertEqual(rc.license_codes(self.checkouts, self.notices), ['THIRD_PARTY_CODE_DIFFERS'])

    def test_a_new_package_is_refused_until_it_is_listed(self):
        (self.checkouts / 'Another').mkdir()
        self.assertEqual(rc.license_codes(self.checkouts, self.notices), ['THIRD_PARTY_CODE_DIFFERS'])

    def test_the_notices_of_this_repository_name_the_authors_and_are_a_resource(self):
        text = NOTICES.read_text(encoding='utf-8')
        for line in ('Copyright (C) 2015-2025 Gwendal Roué', 'Copyright (c) 2005-2019 David Heinemeier Hansson',
                     'Copyright (c) 2014 - 2020 Apple Inc. and the Swift project authors', 'Runtime Library Exception to the Apache 2.0 License'):
            self.assertIn(line, text)
        self.assertIn('    sources:\n      - path: KoeApp/App\n', (ROOT / 'apps/apple/project.yml').read_text()) # all of it goes in


# Stand-ins for the Apple tools. They record their arguments; nothing is built or signed.
TOOLS = {
    'xcodegen': '#!/bin/bash\necho "xcodegen" >> "$FAKE_LOG"\nexit "${FAKE_XCODEGEN_EXIT:-0}"\n',
    'git': '#!/bin/bash\ncase "$*" in *rev-parse*) echo 0000000000000000000000000000000000000000;; *) printf "%s" "$FAKE_CHANGES";; esac\n',
    'xcrun': '#!/bin/bash\necho "$*" >> "$FAKE_LOG"\nexit "${FAKE_STRIP_EXIT:-0}"\n',
    'codesign': '#!/bin/bash\necho "codesign $*" >> "$FAKE_LOG"\ncase "$*" in *--verify*) exit "${FAKE_VERIFY_EXIT:-0}";; esac\n',
    'xcodebuild': '''#!/bin/bash
echo "xcodebuild $*" >> "$FAKE_LOG"
while [[ $# -gt 0 ]]; do
  if [[ $1 == -derivedDataPath ]]; then derived=$2; fi
  shift
done
mkdir -p "$derived/Build/Products/Release" "$derived/SourcePackages"
cp -R "$FAKE_APP" "$derived/Build/Products/Release/koe.app"
cp -R "$FAKE_CHECKOUTS" "$derived/SourcePackages/checkouts"
release=${derived%/*/*}
case "${FAKE_TAKEN:-}" in
  full) mkdir "$release/koe-0.0.1"; echo old > "$release/koe-0.0.1/old";;
  empty) mkdir "$release/koe-0.0.1";;
  link) mkdir "$release/other"; ln -s other "$release/koe-0.0.1";;
esac
exit "${FAKE_BUILD_EXIT:-0}"
''',
}
# The guards have their own tests and need a whole repository; only the release check runs here.
PYTHON = '''#!/bin/bash
echo "python3 $*" >> "$FAKE_LOG"
case "$*" in
  *release_check.py*) exec "$FAKE_PYTHON" "$@";;
  *swift_credential_guard.py*) exit "${FAKE_SWIFT_GUARD_EXIT:-0}";;
  *credential_guard.py*) exit "${FAKE_GUARD_EXIT:-0}";;
  *os.rename*) if [[ -n ${FAKE_RENAME_EXIT:-} ]]; then exit "$FAKE_RENAME_EXIT"; fi; exec "$FAKE_PYTHON" "$@";;
  *verify_package_locks.py*) exit "${FAKE_LOCK_EXIT:-0}";;
esac
'''
# The real one runs where there is one; the stand-in where there is none (Linux CI).
DITTO = '''#!/bin/bash
echo "ditto $*" >> "$FAKE_LOG"
if [[ $1 == -x ]]; then exit_code=${FAKE_UNPACK_EXIT:-0}; else exit_code=${FAKE_ARCHIVE_EXIT:-0}; fi
if [[ $exit_code != 0 ]]; then exit "$exit_code"; fi
if [[ -z ${FAKE_DITTO:-} && -x /usr/bin/ditto ]]; then
  /usr/bin/ditto "$@" || exit
else
  "$FAKE_PYTHON" - "$@" <<'END' || exit
import pathlib, sys, zipfile
source, target = map(pathlib.Path, sys.argv[-2:])
if '-x' in sys.argv:
    with zipfile.ZipFile(source) as archive:
        paths = [(pathlib.Path(archive.extract(item, target)), item) for item in archive.infolist()]
    for path, item in paths: path.chmod(item.external_attr >> 16 & 0o777)
else:
    with zipfile.ZipFile(target, 'w') as archive:
        for path in (source, *sorted(source.rglob('*'))): archive.write(path, path.relative_to(source.parent))
END
fi
if [[ $1 == -c && -n ${FAKE_DAMAGE:-} ]]; then echo damaged > "${@: -1}"; fi
'''


class ScriptTests(unittest.TestCase):
    def package(self, program=None, again=False, changes='', arguments=(), umask=0o077, prepare=None, link=False, **environment):
        """Runs the real script and check in a synthetic repository."""
        temp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, str(temp), True)
        repo, tools = temp / 'repo', temp / 'bin'
        for name in ('KoeKit', 'KoeProbe', 'KoeApp'): (repo / 'apps/apple' / name).mkdir(parents=True)
        for name in SOURCES:
            (repo / 'apps/apple' / name).mkdir(parents=True)
            (repo / 'apps/apple' / name / 'Some.swift').write_text('let synthetic = 1\n')
        for name in ('apps/apple/project.yml', 'apps/apple/KoeApp/Info.plist', f'apps/apple/KoeApp/App/{rc.NOTICES}'):
            shutil.copy(ROOT / name, repo / name)
        package = temp / 'checkouts/GRDB.swift'
        for name in ('GRDB', 'Sources'):
            (package / name).mkdir(parents=True)
            (package / name / 'Some.swift').write_text('let synthetic = 1\n')
        (repo / 'getseed-cli').mkdir()
        shutil.copy(ROOT / 'getseed-cli/wifi_download_probe.py', repo / 'getseed-cli')
        (package / 'LICENSE').write_text('Copyright (C) 2015-2025 Gwendal Roué\n', encoding='utf-8')
        (repo / 'apps/apple/KoeApp/.signing.local').write_text('Synthetic Identity 0000\n')
        for folder in ('tools/ci', '.agents/skills/koe-delegator/scripts'):
            (repo / folder).mkdir(parents=True)
            for path in (ROOT / folder).glob('*.py'): shutil.copy(path, repo / folder)
        shutil.copy(SCRIPT, repo / 'tools')
        tools.mkdir()
        for name, text in dict(TOOLS, python3=PYTHON, ditto=DITTO).items():
            (tools / name).write_text(text)
            (tools / name).chmod(0o755)
        log = temp / 'log'
        log.touch()
        app = make_app(temp, program)
        # As from a checkout made with umask 077. cp keeps these whatever the umask is.
        set_modes(app, 0o700, 0o600)
        (app / 'Contents/MacOS/koe').chmod(0o700)
        if prepare: prepare(temp)
        start = repo
        if link:
            start = temp / 'link'
            start.symlink_to(repo)
        environment = dict(environment, PATH=f'{tools}:/usr/bin:/bin', HOME=str(temp), FAKE_LOG=str(log), FAKE_CHANGES=changes,
                           FAKE_PYTHON=sys.executable, FAKE_APP=str(app), FAKE_CHECKOUTS=str(temp / 'checkouts'), KOE_SIGN_IDENTITY='Synthetic Identity 0000')
        command = ['/bin/bash', str(start / 'tools' / SCRIPT.name), *arguments]
        # Some Macs make new files private (077). The package must not depend on that.
        run = lambda: subprocess.run(command, capture_output=True, text=True, env=environment, umask=umask)
        result = run()
        if again: result = run()
        self.release = repo / 'apps/apple/KoeApp/.build/release'
        return result.returncode, result.stdout + result.stderr, log.read_text()

    def packages(self):
        return [path for path in self.release.rglob('*') if path.suffix in ('.zip', '.dmg', '.sha256')]

    def test_the_package_carries_the_version_and_its_digest(self):
        code, output, log = self.package()
        self.assertEqual(code, 0, output)
        package = self.release / 'koe-0.0.1/koe-0.0.1-macos.zip'
        digest = hashlib.sha256(package.read_bytes()).hexdigest()
        self.assertEqual((package.parent / (package.name + '.sha256')).read_text(), f'{digest}  {package.name}\n')
        self.assertIn(digest, output)
        self.assertEqual(rc.check_archive(package), [])
        self.assertNotIn('do not publish', output)

    def test_permissions_do_not_depend_on_this_mac(self):
        for options in (dict(umask=0o022), dict(umask=0o077), dict(umask=0o077, FAKE_DITTO='1')):
            with self.subTest(**options):
                code, output, _ = self.package(**options)
                self.assertEqual(code, 0, output)
                folder = self.release / 'koe-0.0.1'
                self.assertEqual({path.name: stat.S_IMODE(path.stat().st_mode) for path in (folder, *folder.iterdir())},
                                 {'koe-0.0.1': 0o755, 'koe-0.0.1-macos.zip': 0o644, 'koe-0.0.1-macos.zip.sha256': 0o644})
                with zipfile.ZipFile(folder / 'koe-0.0.1-macos.zip') as archive:
                    modes = {item.filename: stat.S_IMODE(item.external_attr >> 16) for item in archive.infolist()}
                self.assertEqual({name for name, mode in modes.items() if mode != 0o644},
                                 {'koe.app/', 'koe.app/Contents/MacOS/koe', *(f'koe.app/{name}/' for name in rc.FOLDERS)})
                self.assertEqual(set(modes.values()), {0o755, 0o644})

    def test_paths_are_removed_before_an_ad_hoc_signature_and_no_identity_is_used(self):
        _, output, log = self.package()
        build, strip, sign = (log.index(text) for text in ('xcodebuild ', 'strip -S ', 'codesign --force --sign - '))
        self.assertTrue(build < strip < sign < log.index('release_check.py app'))
        self.assertIn('-configuration Release', log)
        self.assertIn('CODE_SIGNING_ALLOWED=NO', log)
        self.assertEqual(log.count('release_check.py app'), 2) # again after unpacking
        pack, archive, unpack = (log.index(text) for text in ('ditto -c ', 'release_check.py archive', 'ditto -x '))
        self.assertTrue(pack < archive < unpack)
        self.assertTrue(log.index('release_check.py source') < build < log.index('release_check.py licenses') < strip)
        self.assertNotIn('Synthetic Identity', log + output)

    def test_any_failure_leaves_no_package(self):
        cases = (dict(program=binary(team=True)), dict(program=binary(rc.DEMO_MARKER)), dict(FAKE_GUARD_EXIT='1'),
                 dict(FAKE_SWIFT_GUARD_EXIT='1'), dict(FAKE_XCODEGEN_EXIT='1'), dict(FAKE_BUILD_EXIT='1'), dict(FAKE_LOCK_EXIT='1'),
                 dict(FAKE_STRIP_EXIT='1'), dict(FAKE_VERIFY_EXIT='1'), dict(FAKE_ARCHIVE_EXIT='1'), dict(FAKE_DAMAGE='1'),
                 dict(FAKE_UNPACK_EXIT='1'), dict(FAKE_RENAME_EXIT='1'))
        reasons = ('app check', 'app check', 'credential check', 'Swift credential check', 'project generation', 'build', 'dependency lock',
                   'removing debug symbols', 'signature verification', 'archive', 'archive check', 'unpacking', 'publishing the folder')
        for case, reason in zip(cases, reasons, strict=True):
            with self.subTest(reason=reason):
                code, output, _ = self.package(**case)
                self.assertEqual(code, 1)
                self.assertIn(f'FAIL: {reason}. ', output)
                self.assertFalse((self.release / 'koe-0.0.1').exists())
                self.assertNotIn('PASS: package', output)
                self.assertEqual(self.packages(), [])

    def test_source_with_the_hotspot_value_is_refused_before_the_build(self):
        value = rc.known_hotspot_values(ROOT)[0]
        def prepare(temp):
            (temp / 'repo/apps/apple/KoeKit/Sources/Some.swift').write_text(f'let synthetic = "{value}"\n')
        code, output, log = self.package(prepare=prepare)
        self.assertEqual(code, 1)
        self.assertIn('HOTSPOT_VALUE', output)
        self.assertFalse(value in output + log) # without showing it if this fails
        self.assertNotIn('xcodebuild ', log)
        self.assertEqual(self.packages(), [])

    def test_without_a_hotspot_value_to_compare_there_is_no_package(self):
        value = rc.known_hotspot_values(ROOT)[0]
        name = 'repo/getseed-cli/wifi_download_probe.py'
        def other(temp): # no longer the value the credential policy knows
            (temp / name).write_text((temp / name).read_text(encoding='utf-8').replace(value, value + '0'), encoding='utf-8')
        for prepare in (lambda temp: (temp / name).unlink(), other):
            code, output, log = self.package(prepare=prepare)
            self.assertEqual(code, 1)
            self.assertIn('HOTSPOT_VALUE_UNKNOWN', output)
            self.assertIn('FAIL: source check. ', output)
            self.assertFalse(value in output + log) # without showing it if this fails
            self.assertNotIn('xcodebuild ', log)
            self.assertEqual(self.packages(), [])

    def test_missing_or_empty_license_notices_leave_no_package(self):
        notices = f'repo/apps/apple/KoeApp/App/{rc.NOTICES}'
        in_app = f'koe.app/{NOTICES_IN_APP}'
        for change in (lambda temp: (temp / notices).unlink(), lambda temp: (temp / notices).write_text(''),
                       lambda temp: (temp / in_app).unlink(), lambda temp: (temp / in_app).write_text(''),
                       lambda temp: (temp / 'checkouts/Another').mkdir()):
            code, output, _ = self.package(prepare=change)
            self.assertEqual(code, 1, output)
            self.assertEqual(self.packages(), [])

    def test_a_folder_that_appears_during_the_build_is_left_alone(self):
        for taken, inside in (('full', ['old']), ('empty', []), ('link', [])):
            with self.subTest(taken=taken):
                code, output, _ = self.package(FAKE_TAKEN=taken)
                self.assertEqual(code, 73, output)
                self.assertIn('already exists', output)
                self.assertNotIn('PASS: package', output)
                self.assertEqual([path.name for path in (self.release / 'koe-0.0.1').iterdir()], inside)
                self.assertEqual(self.packages(), [])

    def test_a_repository_reached_through_a_link_is_used_by_its_real_path(self):
        code, output, log = self.package(link=True)
        self.assertEqual(code, 0, output)
        self.assertNotIn('/link/', log.split('\n', 1)[1] + output) # the first line is how the script was started

    def test_an_existing_package_is_never_replaced(self):
        code, output, log = self.package(again=True)
        self.assertEqual(code, 73)
        self.assertIn('already exists', output)
        self.assertEqual(log.count('xcodebuild '), 1)
        self.assertEqual(len(self.packages()), 2)

    def test_uncommitted_changes_are_pointed_out(self):
        code, output, _ = self.package(changes=' M synthetic')
        self.assertEqual(code, 0, output)
        self.assertIn('do not publish', output)

    def test_arguments_are_refused(self):
        code, _, log = self.package(arguments=['Debug'])
        self.assertEqual((code, log), (64, ''))


if __name__ == '__main__':
    unittest.main()
