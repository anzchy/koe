"""The public package: what the check refuses, and that a refusal leaves no package."""
import contextlib
import hashlib
import io
import os
from pathlib import Path
import plistlib
import shutil
import struct
import subprocess
import sys
import tempfile
import unittest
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
    (app / 'Contents/MacOS/koe').chmod(0o755)
    return app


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

    def test_keys_configuration_and_hotspot_values_are_refused(self):
        self.assertEqual(self.program(b'x ' + HEX.encode() + b' y'), ['KEY_LIKE_VALUE'])
        self.assertEqual(self.program(b'-----BEGIN PRIVATE KEY-----'), ['KEY_LIKE_VALUE'])
        self.assertEqual(self.program(HOTSPOT.encode()), ['HOTSPOT_VALUE'])
        self.assertEqual(self.program(HOTSPOT.encode('utf-16-le')), ['HOTSPOT_VALUE'])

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

    def test_every_file_is_searched_not_only_the_program(self):
        for name in rc.EXPECTED - {'Contents/Info.plist', 'Contents/MacOS/koe'}:
            with self.subTest(name=name):
                app = make_app(Path(tempfile.mkdtemp(dir=self.temp)))
                (app / name).write_text(MACHINE.home)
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
            (apple / 'KoeApp').mkdir(parents=True)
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
            self.assertEqual(rc.known_hotspot_values(temp), [])
            (Path(temp) / 'getseed-cli').mkdir()
            (Path(temp) / 'getseed-cli/wifi_download_probe.py').write_text('synthetic = 1\n')
            with self.assertRaises(ValueError): rc.known_hotspot_values(temp)


# Stand-ins for the Apple tools. They record their arguments; nothing is built or signed.
TOOLS = {
    'xcodegen': '#!/bin/bash\necho "xcodegen" >> "$FAKE_LOG"\n',
    'git': '#!/bin/bash\ncase "$*" in *rev-parse*) echo 0000000000000000000000000000000000000000;; *) printf "%s" "$FAKE_CHANGES";; esac\n',
    'xcrun': '#!/bin/bash\necho "$*" >> "$FAKE_LOG"\nexit "${FAKE_STRIP_EXIT:-0}"\n',
    'codesign': '#!/bin/bash\necho "codesign $*" >> "$FAKE_LOG"\ncase "$*" in *--verify*) exit "${FAKE_VERIFY_EXIT:-0}";; esac\n',
    'xcodebuild': '''#!/bin/bash
echo "xcodebuild $*" >> "$FAKE_LOG"
while [[ $# -gt 0 ]]; do
  if [[ $1 == -derivedDataPath ]]; then derived=$2; fi
  shift
done
mkdir -p "$derived/Build/Products/Release"
cp -R "$FAKE_APP" "$derived/Build/Products/Release/koe.app"
''',
}
# The guards have their own tests and need a whole repository; only the release check runs here.
PYTHON = '''#!/bin/bash
echo "python3 $*" >> "$FAKE_LOG"
case "$*" in
  *release_check.py*) exec "$FAKE_PYTHON" "$@";;
  *credential_guard.py*) exit "${FAKE_GUARD_EXIT:-0}";;
  *verify_package_locks.py*) exit "${FAKE_LOCK_EXIT:-0}";;
esac
'''
# Only where the system has none (Linux CI); a Mac runs its own.
DITTO = '''#!/bin/bash
exec "$FAKE_PYTHON" - "$@" <<'END'
import pathlib, sys, zipfile
source, target = map(pathlib.Path, sys.argv[-2:])
if '-x' in sys.argv:
    with zipfile.ZipFile(source) as archive:
        for item in archive.infolist():
            path = pathlib.Path(archive.extract(item, target))
            if not item.is_dir(): path.chmod(item.external_attr >> 16)
else:
    with zipfile.ZipFile(target, 'w') as archive:
        for path in sorted(source.rglob('*')): archive.write(path, path.relative_to(source.parent))
END
'''


class ScriptTests(unittest.TestCase):
    def package(self, program=None, again=False, changes='', arguments=(), **environment):
        """Runs the real script and check in a synthetic repository."""
        temp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, str(temp), True)
        repo, tools = temp / 'repo', temp / 'bin'
        for name in ('KoeKit', 'KoeProbe', 'KoeApp'): (repo / 'apps/apple' / name).mkdir(parents=True)
        for name in ('apps/apple/project.yml', 'apps/apple/KoeApp/Info.plist'): shutil.copy(ROOT / name, repo / name)
        (repo / 'apps/apple/KoeApp/.signing.local').write_text('Synthetic Identity 0000\n')
        for folder in ('tools/ci', '.agents/skills/koe-delegator/scripts'):
            (repo / folder).mkdir(parents=True)
            for path in (ROOT / folder).glob('*.py'): shutil.copy(path, repo / folder)
        shutil.copy(SCRIPT, repo / 'tools')
        tools.mkdir()
        stand_ins = dict(TOOLS, python3=PYTHON)
        if shutil.which('ditto', path='/usr/bin:/bin') is None: stand_ins['ditto'] = DITTO
        for name, text in stand_ins.items():
            (tools / name).write_text(text)
            (tools / name).chmod(0o755)
        log = temp / 'log'
        log.touch()
        environment = dict(environment, PATH=f'{tools}:/usr/bin:/bin', HOME=str(temp), FAKE_LOG=str(log), FAKE_CHANGES=changes,
                           FAKE_PYTHON=sys.executable, FAKE_APP=str(make_app(temp, program)), KOE_SIGN_IDENTITY='Synthetic Identity 0000')
        command = ['/bin/bash', str(repo / 'tools' / SCRIPT.name), *arguments]
        # Some Macs make new files private. The package must not depend on that.
        run = lambda: subprocess.run(command, capture_output=True, text=True, env=environment, umask=0o077)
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

    def test_paths_are_removed_before_an_ad_hoc_signature_and_no_identity_is_used(self):
        _, output, log = self.package()
        build, strip, sign = (log.index(text) for text in ('xcodebuild ', 'strip -S ', 'codesign --force --sign - '))
        self.assertTrue(build < strip < sign < log.index('release_check.py app'))
        self.assertIn('-configuration Release', log)
        self.assertIn('CODE_SIGNING_ALLOWED=NO', log)
        self.assertEqual(log.count('release_check.py app'), 2) # again after unpacking
        self.assertNotIn('Synthetic Identity', log + output)

    def test_any_failure_leaves_no_package(self):
        cases = (dict(program=binary(team=True)), dict(program=binary(rc.DEMO_MARKER)), dict(FAKE_GUARD_EXIT='1'),
                 dict(FAKE_LOCK_EXIT='1'), dict(FAKE_STRIP_EXIT='1'), dict(FAKE_VERIFY_EXIT='1'))
        for case in cases:
            with self.subTest(case=list(case)):
                code, output, _ = self.package(**case)
                self.assertEqual(code, 1)
                self.assertIn('FAIL: ', output)
                self.assertNotIn('PASS: package', output)
                self.assertEqual(self.packages(), [])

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
