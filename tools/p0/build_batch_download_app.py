"""Build only: private ordered three-target grant and a separately signed app."""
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
from p0_single_download import checked_inventory,read_private_json
from p0_batch_download import digest_grant

OWNER_VENV=Path(sys.prefix) if sys.prefix != sys.base_prefix else ROOT / '.venv'
BUNDLE_ID='local.koe.p0.batch-three.gptimple1'


def main():
    parser=argparse.ArgumentParser(description='Build only, never launch or access BLE')
    parser.add_argument('--baseline',required=True)
    parser.add_argument('--targets',nargs=3,required=True)
    parser.add_argument('--human-stopped-confirmed',action='store_true')
    args=parser.parse_args()
    if subprocess.check_output(['git','branch','--show-current'],cwd=ROOT,text=True).strip()!='task/koe-p0-validation':
        raise SystemExit('Wrong branch')
    baseline_path=Path(args.baseline).resolve(strict=True)
    baseline,baseline_hash=read_private_json(baseline_path)
    inventory=checked_inventory(baseline)
    if len(inventory)!=8 or len(set(args.targets))!=3 or any(a not in {r['sample'] for r in inventory} for a in args.targets):
        raise SystemExit('Exactly three unique selected targets from the complete eight-record baseline required')
    run=Path(tempfile.mkdtemp(prefix='koe-p0-batch3-',dir='/private/tmp'))
    os.chmod(run,0o700);(run/'claims').mkdir(mode=0o700)
    app=run/'GetSeedP0Batch.app';macos=app/'Contents/MacOS';macos.mkdir(parents=True)
    config_path=run/'batch-targets.json';result=run/'result.json'
    grant=dict(schema='koe-p0-batch-grant-v1',grant_id=uuid.uuid4().hex,
        baseline_path=str(baseline_path),baseline_sha256=baseline_hash,inventory=inventory,target_order=args.targets,
        output_root=str(Path.home()/'GetSeed'),download_authorized=True,
        human_confirmed_recording_stopped=args.human_stopped_confirmed,
        human_confirmed_at=datetime.now().astimezone().isoformat() if args.human_stopped_confirmed else None,
        human_confirmation_source='explicit user stopped, will hold stopped, phone Bluetooth off')
    with open(config_path,'x',encoding='utf-8') as stream:
        os.chmod(config_path,0o600)
        json.dump(grant,stream,ensure_ascii=True,indent=2);stream.write('\n')
    digest=digest_grant(grant)
    query="import json,sys,sysconfig; print(json.dumps(dict(base=sys.base_prefix,include=sysconfig.get_config_var('INCLUDEPY'),lib=sysconfig.get_config_var('LIBDIR'),dylib=sysconfig.get_config_var('LDLIBRARY'),site=sysconfig.get_path('purelib'))))"
    python=json.loads(subprocess.check_output([str(OWNER_VENV/'bin/python'),'-I','-c',query],text=True))
    purpose=('Owner-authorized one-time validation of exactly three locally selected GetSeed recordings in configured order, '
             'only after human confirmation that recording is stopped. Reauthenticate the same sole card, read its full list, '
             'download each chosen recording at most once, and compare lists after each and after reconnection. '
             'No other recording downloads, time sync, deletion, firmware updates, or uploads.')
    info=dict(CFBundleIdentifier=BUNDLE_ID,CFBundleName='GetSeed P0 Three Recordings',CFBundleDisplayName='GetSeed P0 Three Recordings',
        CFBundleExecutable='GetSeedP0Batch',CFBundlePackageType='APPL',CFBundleVersion='1',CFBundleShortVersionString='1.0',
        LSMinimumSystemVersion='14.0',LSUIElement=True,
        NSBluetoothAlwaysUsageDescription=purpose,NSBluetoothPeripheralUsageDescription=purpose)
    with open(app/'Contents/Info.plist','wb') as stream:plistlib.dump(info,stream)
    bootstrap=('import sys\nsys.dont_write_bytecode=True\n'
        f'sys.path.insert(0,{str(python["site"])!r})\n'
        f'sys.path.insert(0,{str(ROOT/"getseed-cli")!r})\n'
        'import p0_batch_download\n'
        f'_koe_exit_code=p0_batch_download.app_main({str(config_path)!r},{str(result)!r},{digest!r})\n')
    constants=dict(PY_BASE=python['base'],PY_PROGRAM=str(macos/'GetSeedP0Batch'),RESULT_PATH=str(result),BUNDLE_ID=BUNDLE_ID,PY_BOOTSTRAP=bootstrap)
    (run/'LaunchConfig.h').write_text('\n'.join('#define '+k+' '+json.dumps(v) for k,v in constants.items())+'\n')
    launcher=(ROOT/'tools/p0/ReadOnlyLauncher.m').read_text()
    launcher=launcher.replace('@"koe-p0-list-v1"','@"koe-p0-batch-result-v1"')
    launcher=launcher.replace('    NSDictionary *payload =','    if ([[NSFileManager defaultManager] fileExistsAtPath:@RESULT_PATH]) return;\n    NSDictionary *payload =')
    launcher=launcher.replace('        startupResult(@"LAUNCHER_STARTED", @"");','')
    launcher=launcher.replace('        return code == 0 ? 0 : 3;',
        '        PyObject *mainModule=PyImport_AddModule("__main__");\n'
        '        PyObject *value=mainModule ? PyDict_GetItemString(PyModule_GetDict(mainModule),"_koe_exit_code") : NULL;\n'
        '        return code==0 && value && PyLong_Check(value) && PyLong_AsLong(value)==0 ? 0 : 3;')
    source=run/'BatchLauncher.m';source.write_text(launcher)
    binary=macos/'GetSeedP0Batch'
    subprocess.run(['xcrun','clang','-fobjc-arc','-framework','Foundation','-I'+python['include'],'-I'+str(run),str(source),
        str(Path(python['lib'])/python['dylib']),'-Wl,-rpath,'+python['lib'],'-o',str(binary)],check=True)
    subprocess.run(['codesign','--force','--sign','-',str(app)],check=True,capture_output=True)
    subprocess.run(['codesign','--verify','--strict',str(app)],check=True,capture_output=True)
    receipt=dict(schema='koe-p0-batch-build-v1',app=str(app),result=str(result),local_config=str(config_path),
        claims=str(run/'claims'),bundle_id=BUNDLE_ID,human_stopped_confirmed=args.human_stopped_confirmed,
        signing='ad hoc strict verification passed',launched=False,target_count=3,baseline_count=8,
        first_bluetooth_permission_timeout_seconds=180,other_apps_modified=False,
        executable_sha256=hashlib.sha256(binary.read_bytes()).hexdigest())
    (run/'build-receipt.json').write_text(json.dumps(receipt,indent=2)+'\n')
    print(json.dumps(receipt,indent=2))


if __name__=='__main__':main()
