"""Build only. Never launch the app or modify TCC/host configuration."""
import hashlib
import json
import os
from pathlib import Path
import plistlib
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[2]
OWNER_VENV = Path(sys.prefix) if sys.prefix != sys.base_prefix else ROOT / '.venv'
BUILD = Path('/private/tmp/koe-p0-list-v1')
APP = BUILD / 'GetSeedP0List.app'
RESULT = BUILD / 'result.json'
BUNDLE_ID = 'local.koe.p0.readonly.gptimple1'


def main():
    branch = subprocess.check_output(['git', 'branch', '--show-current'], cwd=ROOT, text=True).strip()
    if branch != 'task/koe-p0-validation':
        raise SystemExit('Wrong branch; build stopped')
    query = "import json,sys,sysconfig; print(json.dumps(dict(base=sys.base_prefix,include=sysconfig.get_config_var('INCLUDEPY'),lib=sysconfig.get_config_var('LIBDIR'),dylib=sysconfig.get_config_var('LDLIBRARY'),site=sysconfig.get_path('purelib'))))"
    config = json.loads(subprocess.check_output([str(OWNER_VENV/'bin/python'), '-I', '-c', query], text=True))
    BUILD.mkdir(parents=True, exist_ok=True)
    os.chmod(BUILD, 0o700)
    macos = APP/'Contents/MacOS'
    macos.mkdir(parents=True, exist_ok=True)
    purpose = 'Connect only to the owner\'s GetSeed card to read device metadata and recording lists for P0 validation. This program does not sync time, download recordings, delete data, or upload anything.'
    info = dict(CFBundleIdentifier=BUNDLE_ID, CFBundleName='GetSeed P0 Read Only',
                CFBundleDisplayName='GetSeed P0 Read Only', CFBundleExecutable='GetSeedP0List',
                CFBundlePackageType='APPL', CFBundleVersion='1', CFBundleShortVersionString='1.0',
                LSMinimumSystemVersion='14.0', LSUIElement=True,
                NSBluetoothAlwaysUsageDescription=purpose,
                NSBluetoothPeripheralUsageDescription=purpose)
    with open(APP/'Contents/Info.plist', 'wb') as stream:
        plistlib.dump(info, stream)
    bootstrap = (
        'import sys\n'
        'sys.dont_write_bytecode = True\n'
        f'sys.path.insert(0, {str(config["site"])!r})\n'
        f'sys.path.insert(0, {str(ROOT/"getseed-cli")!r})\n'
        'import p0_readonly\n'
        f'p0_readonly.app_main({str(RESULT)!r})\n'
    )
    constants = dict(PY_BASE=config['base'], PY_PROGRAM=str(macos/'GetSeedP0List'),
                     RESULT_PATH=str(RESULT), BUNDLE_ID=BUNDLE_ID, PY_BOOTSTRAP=bootstrap)
    header = '\n'.join('#define '+key+' '+json.dumps(value) for key,value in constants.items())+'\n'
    (BUILD/'LaunchConfig.h').write_text(header)
    binary = macos/'GetSeedP0List'
    command = ['xcrun', 'clang', '-fobjc-arc', '-framework', 'Foundation',
               '-I'+config['include'], '-I'+str(BUILD),
               str(ROOT/'tools/p0/ReadOnlyLauncher.m'), str(Path(config['lib'])/config['dylib']),
               '-Wl,-rpath,'+config['lib'], '-o', str(binary)]
    subprocess.run(command, check=True)
    subprocess.run(['codesign','--force','--sign','-',str(APP)],check=True,capture_output=True)
    subprocess.run(['codesign','--verify','--strict',str(APP)],check=True,capture_output=True)
    receipt = dict(schema='koe-p0-list-app-build-v1',bundle_id=BUNDLE_ID,app=str(APP),result=str(RESULT),
                   native_embedded_python=True,uses_owner_venv=True,
                   code_signature='local ad hoc; strict verification passed',launched=False,
                   bundled_files=sorted(str(p.relative_to(APP)) for p in APP.rglob('*') if p.is_file()),
                   executable_sha256=hashlib.sha256(binary.read_bytes()).hexdigest())
    (BUILD/'build-receipt.json').write_text(json.dumps(receipt,indent=2)+'\n')
    print(json.dumps(receipt,indent=2))


if __name__=='__main__':
    main()
