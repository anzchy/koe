"""Build a separate private one-shot app; never launch or access BLE."""
import argparse
from datetime import datetime
import hashlib
import json
import os
from pathlib import Path
import plistlib
import subprocess
import sys
import tempfile
import uuid

ROOT=Path(__file__).resolve().parents[2]
sys.path.insert(0,str(ROOT/'getseed-cli'))
from p0_single_download import checked_inventory, grant_digest, read_private_json

OWNER_VENV=Path(sys.prefix) if sys.prefix != sys.base_prefix else ROOT / '.venv'
BUNDLE_ID='local.koe.p0.single-download.gptimple1'


def main():
    parser=argparse.ArgumentParser(description='Build only; one local selected target, no BLE')
    parser.add_argument('--baseline',default='/private/tmp/koe-p0-list-v1/result.json')
    parser.add_argument('--target-alias',required=True)
    parser.add_argument('--human-stopped-confirmed',action='store_true')
    args=parser.parse_args()
    if subprocess.check_output(['git','branch','--show-current'],cwd=ROOT,text=True).strip()!='task/koe-p0-validation':
        raise SystemExit('Wrong worktree branch')
    baseline_path=Path(args.baseline).resolve(strict=True)
    baseline,baseline_sha=read_private_json(baseline_path)
    inventory=checked_inventory(baseline)
    if len([r for r in inventory if r['sample']==args.target_alias])!=1:
        raise SystemExit('Target alias is not unique in verified baseline')
    run_dir=Path(tempfile.mkdtemp(prefix='koe-p0-single-',dir='/private/tmp'))
    os.chmod(run_dir,0o700)
    app=run_dir/'GetSeedP0Single.app'
    macos=app/'Contents/MacOS'
    macos.mkdir(parents=True)
    result=run_dir/'result.json'
    config_path=run_dir/'single-target.json'
    grant=dict(schema='koe-p0-single-grant-v1',grant_id=uuid.uuid4().hex,
               baseline_path=str(baseline_path),baseline_sha256=baseline_sha,inventory=inventory,
               target_alias=args.target_alias,output_root=str(Path.home()/'GetSeed'),download_authorized=True,
               human_confirmed_recording_stopped=args.human_stopped_confirmed,
               human_confirmed_at=datetime.now().astimezone().isoformat() if args.human_stopped_confirmed else None,
               human_confirmation_source='explicit user stopped and will remain stopped')
    with open(config_path,'x',encoding='utf-8') as stream:
        os.chmod(config_path,0o600)
        json.dump(grant,stream,ensure_ascii=True,indent=2);stream.write('\n')
    digest=grant_digest(grant)
    query="import json,sys,sysconfig; print(json.dumps(dict(base=sys.base_prefix,include=sysconfig.get_config_var('INCLUDEPY'),lib=sysconfig.get_config_var('LIBDIR'),dylib=sysconfig.get_config_var('LDLIBRARY'),site=sysconfig.get_path('purelib'))))"
    python=json.loads(subprocess.check_output([str(OWNER_VENV/'bin/python'),'-I','-c',query],text=True))
    purpose=('One-time owner-authorized validation: authenticate the sole owner GetSeed, recheck its recording list, '
             'download only one locally selected recording after human confirmation that recording is stopped, '
             'then read lists to check retention. No other recording downloads, time sync, deletion, firmware update, or upload.')
    info=dict(CFBundleIdentifier=BUNDLE_ID,CFBundleName='GetSeed P0 Single Download',
              CFBundleDisplayName='GetSeed P0 Single Download',CFBundleExecutable='GetSeedP0Single',
              CFBundlePackageType='APPL',CFBundleVersion='1',CFBundleShortVersionString='1.0',
              LSMinimumSystemVersion='14.0',LSUIElement=True,
              NSBluetoothAlwaysUsageDescription=purpose,NSBluetoothPeripheralUsageDescription=purpose)
    with open(app/'Contents/Info.plist','wb') as stream: plistlib.dump(info,stream)
    bootstrap=('import sys\nsys.dont_write_bytecode=True\n'
               f'sys.path.insert(0,{str(python["site"])!r})\n'
               f'sys.path.insert(0,{str(ROOT/"getseed-cli")!r})\n'
               'import p0_single_download\n'
               f'_koe_exit_code=p0_single_download.app_main({str(config_path)!r},{str(result)!r},{digest!r})\n')
    constants=dict(PY_BASE=python['base'],PY_PROGRAM=str(macos/'GetSeedP0Single'),
                   RESULT_PATH=str(result),BUNDLE_ID=BUNDLE_ID,PY_BOOTSTRAP=bootstrap)
    (run_dir/'LaunchConfig.h').write_text('\n'.join('#define '+k+' '+json.dumps(v) for k,v in constants.items())+'\n')
    # Derive a separate launcher without touching the authorized read-only app.
    launcher=(ROOT/'tools/p0/ReadOnlyLauncher.m').read_text()
    launcher=launcher.replace('@"koe-p0-list-v1"','@"koe-p0-single-result-v1"')
    launcher=launcher.replace('    NSDictionary *payload =',
        '    if ([[NSFileManager defaultManager] fileExistsAtPath:@RESULT_PATH]) return;\n    NSDictionary *payload =')
    launcher=launcher.replace('        startupResult(@"LAUNCHER_STARTED", @"");','')
    launcher=launcher.replace('        return code == 0 ? 0 : 3;',
        '        PyObject *mainModule = PyImport_AddModule("__main__");\n'
        '        PyObject *value = mainModule ? PyDict_GetItemString(PyModule_GetDict(mainModule), "_koe_exit_code") : NULL;\n'
        '        return code == 0 && value && PyLong_Check(value) && PyLong_AsLong(value) == 0 ? 0 : 3;')
    source=run_dir/'SingleDownloadLauncher.m'
    source.write_text(launcher)
    binary=macos/'GetSeedP0Single'
    subprocess.run(['xcrun','clang','-fobjc-arc','-framework','Foundation','-I'+python['include'],
                    '-I'+str(run_dir),str(source),str(Path(python['lib'])/python['dylib']),
                    '-Wl,-rpath,'+python['lib'],'-o',str(binary)],check=True)
    subprocess.run(['codesign','--force','--sign','-',str(app)],check=True,capture_output=True)
    subprocess.run(['codesign','--verify','--strict',str(app)],check=True,capture_output=True)
    receipt=dict(schema='koe-p0-single-build-v1',app=str(app),result=str(result),local_config=str(config_path),
                 claim=str(run_dir/'download.claim'),bundle_id=BUNDLE_ID,human_stopped_confirmed=args.human_stopped_confirmed,
                 signing='ad hoc strict verify passed',launched=False,
                 binary_sha256=hashlib.sha256(binary.read_bytes()).hexdigest(),
                 baseline_comparison='exact independent count and canonical public time/size; raw names bound at live A',
                 readonly_app_modified=False)
    (run_dir/'build-receipt.json').write_text(json.dumps(receipt,indent=2)+'\n')
    print(json.dumps(receipt,indent=2))


if __name__=='__main__': main()
