"""Native embedding simulations in a fresh private directory; no BLE imports."""
import json
from pathlib import Path
import plistlib
import subprocess
import sys
import sysconfig
import tempfile
import unittest

ROOT=Path(__file__).resolve().parents[1]


@unittest.skipUnless(sys.platform=='darwin','macOS native launcher only')
class NativeLauncherTests(unittest.TestCase):
    def launch(self,bootstrap,*,bad_home=False,bad_history=False,previous_payload=None,prior_exists=True):
        with tempfile.TemporaryDirectory(prefix='pr7-native-',dir='/private/tmp') as temp:
            root=Path(temp);app=root/'Simulation.app';macos=app/'Contents/MacOS';macos.mkdir(parents=True)
            result=root/'result.json'
            if bad_history:(root/'history').write_text('not a directory')
            previous=previous_payload or b'{"status":"PREVIOUS_SYNTHETIC_RESULT","counter":17}\n'
            if prior_exists:
                result.write_bytes(previous);result.chmod(0o600)
            info=dict(CFBundleIdentifier='local.koe.pr7.native-simulation',CFBundleExecutable='Simulation',CFBundlePackageType='APPL',
                      NSBluetoothAlwaysUsageDescription='Offline fixture only; does not access Bluetooth.')
            with open(app/'Contents/Info.plist','wb') as stream:plistlib.dump(info,stream)
            script=('import json\nfrom pathlib import Path\n'
                    f'result=Path({str(result)!r})\n'+bootstrap)
            constants=dict(PY_BASE=str(root/'missing-python') if bad_home else sys.base_prefix,
                PY_PROGRAM=str(macos/'Simulation'),RESULT_PATH=str(result),RESULT_SCHEMA='koe-pr7-synthetic',
                BUNDLE_ID='local.koe.pr7.native-simulation',PY_BOOTSTRAP=script)
            (root/'LaunchConfig.h').write_text('\n'.join('#define '+k+' '+json.dumps(v) for k,v in constants.items())+'\n')
            lib=Path(sysconfig.get_config_var('LIBDIR'))/sysconfig.get_config_var('LDLIBRARY')
            built=subprocess.run(['xcrun','clang','-fobjc-arc','-framework','Foundation',
                '-I'+sysconfig.get_config_var('INCLUDEPY'),'-I'+str(root),str(ROOT/'tools/p0/ReadOnlyLauncher.m'),
                str(lib),'-Wl,-rpath,'+str(lib.parent),'-o',str(macos/'Simulation')],capture_output=True,text=True)
            self.assertEqual(built.returncode,0,'Native fixture compile failed')
            signed=subprocess.run(['codesign','--force','--sign','-',str(app)],capture_output=True)
            self.assertEqual(signed.returncode,0,'Native fixture signing failed')
            # Direct fixture executable, not LaunchServices/open. Python script
            # imports only stdlib, never user modules, credentials, or BLE APIs.
            outcome=subprocess.run([str(macos/'Simulation')],capture_output=True,timeout=20,
                                   env={'PATH':'/usr/bin:/bin:/usr/sbin:/sbin','LC_ALL':'C'})
            payload=json.loads(result.read_text())
            history=[p.read_bytes() for p in (root/'history').glob('*.json')] if (root/'history').is_dir() else []
            self.archived_results={str(p):json.loads(p.read_text()) for p in (root/'history').glob('*.json')} if (root/'history').is_dir() else {}
            self.launcher_errors=[json.loads(p.read_text()) for p in root.glob('launcher-error-*.json')]
            return outcome.returncode,payload,history,previous

    def test_business_blocked_is_nonzero_and_previous_result_archived(self):
        code,payload,history,previous=self.launch("result.write_text(json.dumps({'status':'BLOCKED'}))\n_koe_exit_code=3\n")
        self.assertEqual(code,3)
        self.assertEqual(payload['status'],'BLOCKED')
        self.assertIn(previous,history)

    def test_business_success_sees_no_startup_overwrite(self):
        code,payload,history,previous=self.launch("assert json.loads(result.read_text())['status']=='PREVIOUS_SYNTHETIC_RESULT'\nresult.write_text(json.dumps({'status':'SUCCESS'}))\n_koe_exit_code=0\n")
        self.assertEqual(code,0)
        self.assertEqual(payload['status'],'SUCCESS')
        self.assertIn(previous,history)

    def test_python_initialization_failure_archives_before_writing_failure(self):
        code,payload,history,previous=self.launch('_koe_exit_code=0\n',bad_home=True)
        self.assertNotEqual(code,0)
        self.assertEqual(payload['reason'],'PYTHON_EMBED_INITIALIZATION_FAILED')
        self.assertIn(previous,history)

    def test_archive_failure_preserves_old_result_and_prevents_business(self):
        code,payload,history,previous=self.launch("result.write_text(json.dumps({'status':'MUST_NOT_RUN'}))\n_koe_exit_code=0\n",bad_history=True)
        self.assertNotEqual(code,0)
        self.assertEqual(payload['status'],'PREVIOUS_SYNTHETIC_RESULT')
        self.assertEqual(history,[])

    def test_bootstrap_failure_and_invalid_business_return_are_nonzero(self):
        for script in ("raise RuntimeError('synthetic failure')\n",'_koe_exit_code=None\n'):
            code,payload,history,previous=self.launch(script)
            self.assertNotEqual(code,0)
            self.assertEqual(payload['status'],'BLOCKED')
            self.assertIn(previous,history)

    def test_written_success_survives_throw_or_invalid_business_return(self):
        saved=dict(status='SUCCESS',audio_downloaded=True,
                   local_copy=dict(path='synthetic-copy.ogg',bytes=73,sha256='0'*64))
        for ending in ("raise OSError('synthetic post-save failure')\n",'_koe_exit_code=None\n',
                       '_koe_exit_code=True\n','_koe_exit_code=256\n','_koe_exit_code=2**1000\n'):
            code,payload,history,previous=self.launch('result.write_text('+repr(json.dumps(saved))+')\n'+ending)
            self.assertNotEqual(code,0)
            # The main failure envelope must not deny a possible completed save.
            self.assertEqual(payload['status'],'BLOCKED')
            self.assertIsNone(payload['audio_downloaded'])
            self.assertEqual(payload['preserved_result_scope'],'unverified_pre_failure_result')
            self.assertEqual(self.archived_results[payload['preserved_result']],saved)
            self.assertIn(previous,history)

    def test_no_current_write_failure_cannot_relabel_old_success_as_current(self):
        old=b'{"status":"SUCCESS","audio_downloaded":true,"local_copy":{"path":"old-synthetic.ogg"}}\n'
        for prior in (True,False):
            for ending in ("raise OSError('synthetic pre-result failure')\n",'_koe_exit_code=None\n'):
                code,payload,history,previous=self.launch(ending,previous_payload=old,prior_exists=prior)
                self.assertNotEqual(code,0)
                self.assertEqual(payload['status'],'BLOCKED')
                self.assertIsNone(payload['audio_downloaded'])
                self.assertNotIn('local_copy',payload)
                if prior:
                    self.assertIn(previous,history)
                    self.assertEqual(self.archived_results[payload['preserved_result']]['status'],'SUCCESS')
                    self.assertEqual(payload['preserved_result_scope'],'unverified_pre_failure_result')
                else:
                    self.assertNotIn('preserved_result',payload)

    def test_post_python_archive_failure_preserves_current_result_and_uses_sidecar(self):
        saved=dict(status='SUCCESS',audio_downloaded=True,local_copy=dict(path='synthetic-copy.ogg',bytes=73))
        script=('result.write_text('+repr(json.dumps(saved))+')\n'
                '(result.parent/"history").rename(result.parent/"initial-history")\n'
                '(result.parent/"history").write_text("archive blocked")\n'
                'raise OSError("synthetic post-save failure")\n')
        code,payload,history,previous=self.launch(script)
        self.assertNotEqual(code,0)
        self.assertEqual(payload,saved)
        self.assertEqual(len(self.launcher_errors),1)
        self.assertEqual(self.launcher_errors[0]['status'],'BLOCKED')
        self.assertIsNone(self.launcher_errors[0]['audio_downloaded'])

    def test_valid_business_failure_return_preserves_its_own_saved_copy_flags(self):
        saved=dict(status='BLOCKED',audio_downloaded=True,local_copy=dict(path='synthetic-copy.ogg',bytes=73))
        code,payload,history,previous=self.launch('result.write_text('+repr(json.dumps(saved))+')\n_koe_exit_code=3\n')
        self.assertEqual(code,3)
        self.assertEqual(payload,saved)
        self.assertEqual(self.launcher_errors,[])
        self.assertIn(previous,history)


if __name__=='__main__':unittest.main()
