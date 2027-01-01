"""The local signed build needs an explicit identity and never prints it."""
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / 'tools/build_signed_app.sh'
IDENTITY = 'Synthetic Identity 0000'

# Stand-ins for the Apple tools. They record their arguments and sign nothing.
XCODEGEN = '#!/bin/bash\nexit 0\n'
XCODEBUILD = '''#!/bin/bash
echo "$@" >> "$FAKE_LOG"
while [[ $# -gt 0 ]]; do
  case $1 in -derivedDataPath) derived=$2; shift;; -configuration) configuration=$2; shift;; esac
  shift
done
contents="$derived/Build/Products/$configuration/koe.app/Contents"
mkdir -p "$contents"
cp "$FAKE_PLIST" "$contents/Info.plist"
'''
CODESIGN = '''#!/bin/bash
echo "codesign $*" >> "$FAKE_LOG"
case "$*" in
  *--display*) echo "Authority=Apple Development: $FAKE_IDENTITY" >&2; echo "TeamIdentifier=$FAKE_TEAM" >&2;;
  *--sign*) exit "${FAKE_SIGN_EXIT:-0}";;
esac
'''
# Only where the system has none (Linux CI); a Mac runs its own.
PLUTIL = '''#!/bin/bash
[[ $# -eq 5 && "$1 $2 $3" == "-replace CFBundleVersion -string" && -f $5 ]] || exit 1
echo "build number $4" >> "$5"
'''
SYSTEM_PATH = '/usr/bin:/bin'


class SignedBuildTests(unittest.TestCase):
    def run_script(self, *arguments, identity=None, local=None, team='SYNTHETIC0', sign_exit='0'):
        with tempfile.TemporaryDirectory() as temp:
            temp = Path(temp)
            repo = temp / 'repo'
            for name in ('KoeKit', 'KoeProbe', 'KoeApp'):
                (repo / 'apps/apple' / name).mkdir(parents=True)
            (repo / 'apps/apple/project.yml').write_text('name: synthetic\n')
            (repo / 'tools').mkdir()
            script = repo / 'tools' / SCRIPT.name
            script.write_text(SCRIPT.read_text())
            if local is not None:
                (repo / 'apps/apple/KoeApp/.signing.local').write_text(local)
            tools = temp / 'bin'
            tools.mkdir()
            stand_ins = {'xcodegen': XCODEGEN, 'xcodebuild': XCODEBUILD, 'codesign': CODESIGN}
            if shutil.which('plutil', path=SYSTEM_PATH) is None:
                stand_ins['plutil'] = PLUTIL
            for name, text in stand_ins.items():
                (tools / name).write_text(text)
                (tools / name).chmod(0o755)
            log = temp / 'log'
            log.touch()
            environment = {'PATH': f'{tools}:{SYSTEM_PATH}', 'HOME': str(temp), 'FAKE_LOG': str(log), 'FAKE_IDENTITY': IDENTITY,
                           'FAKE_PLIST': str(ROOT / 'apps/apple/KoeApp/Info.plist'), 'FAKE_TEAM': team, 'FAKE_SIGN_EXIT': sign_exit}
            if identity is not None:
                environment['KOE_SIGN_IDENTITY'] = identity
            result = subprocess.run(['/bin/bash', str(script), *arguments], capture_output=True, text=True, env=environment)
            return result.returncode, result.stdout + result.stderr, log.read_text()

    def test_a_missing_or_ad_hoc_identity_stops_before_any_build(self):
        for options in ({}, {'identity': ''}, {'local': '\n'}, {'identity': '-'}, {'local': '-\n'},
                        {'local': '\r\n'}, {'local': ' \t \n'}, {'local': '-\r\n'}, {'identity': '  '}):
            code, output, log = self.run_script(**options)
            self.assertEqual(code, 78)
            self.assertIn('KOE_SIGN_IDENTITY', output)
            self.assertIn('.signing.local', output)
            self.assertEqual(log, '')

    def test_the_identity_is_used_for_signing_and_never_printed(self):
        for options in ({'identity': IDENTITY}, {'local': IDENTITY + '\n'}, {'local': IDENTITY + '\r\n'}, {'identity': IDENTITY, 'local': 'Other\n'}):
            code, output, log = self.run_script(**options)
            self.assertEqual(code, 0, output)
            self.assertNotIn(IDENTITY, output)
            self.assertNotIn('SYNTHETIC0', output)
            self.assertIn('--sign ' + IDENTITY + ' /', log) # nothing is left behind the name
            build = log.splitlines()[0]
            self.assertIn('-configuration Release', build)
            self.assertIn('CODE_SIGNING_ALLOWED=NO', build)
            self.assertNotIn(IDENTITY, build)

    def test_a_debug_build_can_be_asked_for_and_other_arguments_are_refused(self):
        code, _, log = self.run_script('Debug', identity=IDENTITY)
        self.assertEqual(code, 0)
        self.assertIn('-configuration Debug', log)
        code, _, log = self.run_script('Other', identity=IDENTITY)
        self.assertEqual((code, log), (64, ''))
        code, _, log = self.run_script('Debug', 'Release', identity=IDENTITY)
        self.assertEqual((code, log), (64, ''))

    def test_a_failed_or_unstable_signature_is_an_error(self):
        code, output, _ = self.run_script(identity=IDENTITY, sign_exit='1')
        self.assertEqual(code, 1)
        self.assertIn('FAIL: signing.', output)
        self.assertNotIn(IDENTITY, output)
        code, output, _ = self.run_script(identity=IDENTITY, team='not set')
        self.assertEqual(code, 1)
        self.assertIn('no developer team', output)
        self.assertNotIn(IDENTITY, output)


class RepositoryTests(unittest.TestCase):
    def test_local_signing_configuration_is_ignored(self):
        self.assertIn('.signing.local', (ROOT / 'apps/apple/KoeApp/.gitignore').read_text().splitlines())

    def test_shared_project_keeps_ad_hoc_signing(self):
        project = (ROOT / 'apps/apple/project.yml').read_text()
        self.assertIn("CODE_SIGN_IDENTITY: '-'", project)
        self.assertIn("DEVELOPMENT_TEAM: ''", project)

    def test_app_explains_its_use_of_bluetooth_and_the_local_network(self):
        with (ROOT / 'apps/apple/KoeApp/Info.plist').open('rb') as stream:
            info = plistlib.load(stream)
        target = (ROOT / 'apps/apple/project.yml').read_text().split('\n  Koe:\n', 1)[1]
        for key in ('NSBluetoothAlwaysUsageDescription', 'NSLocalNetworkUsageDescription'):
            self.assertEqual(re.search(key + r': (.+)', target).group(1), info[key])

    def test_app_uses_only_the_public_kit_interface(self):
        for path in (ROOT / 'apps/apple/KoeApp').glob('[AST]*/**/*.swift'):
            self.assertNotIn('@_spi', path.read_text(), path.name)


if __name__ == '__main__':
    unittest.main()
