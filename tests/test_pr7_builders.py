"""Real builds in synthetic private worktrees, never old P0 apps or evidence."""
from datetime import datetime,timezone
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest
import venv

ROOT=Path(__file__).resolve().parents[1]
sys.path.insert(0,str(ROOT/'tools/p0'))
from build_support import validate_source_root


@unittest.skipUnless(sys.platform=='darwin','macOS builder and native executable integration only')
class BuilderIntegrationTests(unittest.TestCase):
    def test_three_builders_on_renamed_detached_and_master_with_business_codes(self):
        with tempfile.TemporaryDirectory(prefix='pr7-builders-',dir='/private/tmp') as temp:
            private=Path(temp);fixture=private/'source';fixture.mkdir()
            subprocess.run(['git','init','-q',str(fixture)],check=True,capture_output=True)
            common=Path(subprocess.check_output(['git','rev-parse','--git-common-dir'],cwd=ROOT,text=True).strip())
            if not common.is_absolute():common=(ROOT/common).resolve()
            alternates=fixture/'.git/objects/info/alternates';alternates.parent.mkdir(parents=True,exist_ok=True)
            alternates.write_text(str(common/'objects')+'\n')
            head=subprocess.check_output(['git','rev-parse','HEAD'],cwd=ROOT,text=True).strip()
            # Only explicitly selected implementation files are copied. No
            # credentials, .env, recordings, auth key material, or repository clone.
            for folder,names in [('getseed-cli',('getseed.py','validation.py','credentials.py','result_history.py',
                'p0_readonly.py','p0_pages.py','p0_single_download.py','p0_batch_download.py')),
                ('tools/p0',('ReadOnlyLauncher.m','build_support.py','build_macos_list_app.py',
                'build_single_download_app.py','build_batch_download_app.py'))]:
                (fixture/folder).mkdir(parents=True,exist_ok=True)
                for name in names:shutil.copyfile(ROOT/folder/name,fixture/folder/name)
            (fixture/'getseed-cli/getseed_auth.py').write_text("raise AssertionError('Authentication must not run in native simulation')\n")
            # Provision the owner interpreter locally even for a bare runner.
            # No pip/network or borrowed owner configuration/site packages. Symlinks
            # preserve the base executable's framework/standalone dylib origin.
            owner=fixture/'.venv'
            venv.EnvBuilder(with_pip=False,system_site_packages=False,symlinks=True).create(owner)
            owner_python=owner/'bin/python'
            self.assertTrue(owner_python.is_file())
            environments=(('bare',sys._base_executable),('fixture-venv',str(owner_python)))
            business=private/'business-code.txt';business.write_text('0')
            # Each business stub avoids BLE/configuration and writes in place.
            # This independently catches regressions to shared-inode archives.
            for module,position in [('p0_readonly.py',0),('p0_single_download.py',1),('p0_batch_download.py',1)]:
                with open(fixture/'getseed-cli'/module,'a',encoding='utf-8') as stream:
                    stream.write('\ndef app_main(*args,**kwargs):\n'
                        '    from pathlib import Path\n    import json\n'
                        f'    code=int(Path({str(business)!r}).read_text())\n'
                        f'    Path(args[{position}]).write_text(json.dumps(dict(status="BLOCKED" if code else "SUCCESS")))\n'
                        '    return code\n')
            baseline=private/'baseline.json'
            baseline.write_text(json.dumps(dict(schema='koe-p0-list-v1',status='LIST_OBSERVED',firmware='0.2.5',
                audio_downloaded=False,download_authorized=False,complete_by_storage_count=True,storage_count=8,list_count=8,
                samples=[dict(sample=f'S{i:03d}',recorded_at=f'2026-01-01T00:00:{i:02d}',bytes=1000+i) for i in range(1,9)])))
            baseline.chmod(0o600)
            output=private/'build-output';output.mkdir(mode=0o700)
            builders=[('build_macos_list_app.py',[]),
                      ('build_single_download_app.py',['--baseline',str(baseline),'--target-alias','S004']),
                      ('build_batch_download_app.py',['--baseline',str(baseline),'--targets','S002','S004','S007'])]
            for state in ('renamed-audit','detached','master'):
                git=fixture/'.git'
                if state=='detached':(git/'HEAD').write_text(head+'\n')
                else:
                    ref=git/'refs/heads'/state;ref.parent.mkdir(parents=True,exist_ok=True);ref.write_text(head+'\n')
                    (git/'HEAD').write_text('ref: refs/heads/'+state+'\n')
                self.assertEqual(subprocess.check_output(['git','rev-parse','HEAD^{commit}'],cwd=fixture,text=True).strip(),head)
                validate_source_root(fixture)
                for name,arguments in builders:
                    for environment,python in environments:
                        with self.subTest(branch=state,builder=name,environment=environment):
                            command=[python,str(fixture/'tools/p0'/name),'--build-parent',str(output),*arguments]
                            built=subprocess.run(command,capture_output=True,text=True,timeout=30)
                            self.assertEqual(built.returncode,0,'Synthetic builder failed: '+built.stderr)
                            receipt=json.loads(built.stdout);app=Path(receipt['app']);result=Path(receipt['result'])
                            self.assertTrue(app.is_relative_to(output))
                            self.assertEqual(app.parent.stat().st_mode & 0o777,0o700)
                            signed=subprocess.run(['codesign','--verify','--strict',str(app)],capture_output=True)
                            self.assertEqual(signed.returncode,0)
                            import plistlib
                            with open(app/'Contents/Info.plist','rb') as stream:info=plistlib.load(stream)
                            binary=app/'Contents/MacOS'/info['CFBundleExecutable']
                            previous=b'{"status":"OLD_SYNTHETIC_EVIDENCE"}\n'
                            result.write_bytes(previous);result.chmod(0o600)
                            for code in (0,3):
                                business.write_text(str(code))
                                before=result.read_bytes()
                                run=subprocess.run([str(binary)],capture_output=True,timeout=20,
                                    env={'PATH':'/usr/bin:/bin:/usr/sbin:/sbin','LC_ALL':'C'})
                                self.assertEqual(run.returncode,code)
                                self.assertEqual(json.loads(result.read_text())['status'],'BLOCKED' if code else 'SUCCESS')
                                self.assertIn(before,[p.read_bytes() for p in (result.parent/'history').glob('*.json')])
                            if name!='build_macos_list_app.py':
                                cfg=json.loads(Path(receipt['local_config']).read_text())
                                self.assertFalse(cfg['human_confirmed_recording_stopped'])
                                self.assertTrue(cfg['download_authorized'])  # Scoped grant stays separate from stop gate.
                            for marker in app.parent.rglob('*.claim'):self.fail('Build/simulation consumed download grant')

    def test_single_requires_explicit_current_baseline_before_build(self):
        # Argument parsing must stop before worktree/build/config reads.
        result=subprocess.run([sys.executable,str(ROOT/'tools/p0/build_single_download_app.py'),
                               '--target-alias','S004'],capture_output=True,text=True,timeout=10)
        self.assertEqual(result.returncode,2)
        self.assertIn('--baseline',result.stderr)


class WorktreeGuardTests(unittest.TestCase):
    def test_non_worktree_rejected_without_branch_assumptions(self):
        with tempfile.TemporaryDirectory() as temp:
            with self.assertRaises(SystemExit):validate_source_root(temp)


if __name__=='__main__':unittest.main()
