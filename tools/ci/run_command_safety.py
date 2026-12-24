"""Execute the mandatory filtered Swift tests; never echo untrusted test output."""
import argparse
import json
import os
from pathlib import Path
import subprocess
import tempfile
from verify_safety_report import verify_report,ReportFailure


def run_safety(package,*,swift='swift',disable_manifest_sandbox=False):
    if not (Path(package)/'Package.swift').is_file():
        raise ReportFailure('KOEKIT_NOT_INTEGRATED_BLOCKED')
    with tempfile.TemporaryDirectory(prefix='koe-ci-safety-') as temp:
        report=Path(temp)/'command-safety.xml'
        command=[swift,'test','--package-path',str(package),'--filter','CommandSafety',
                 '--enable-swift-testing','--disable-xctest','--xunit-output',str(report),
                 '--disable-automatic-resolution','--cache-path',str(Path(temp)/'cache'),
                 '--config-path',str(Path(temp)/'config'),'--security-path',str(Path(temp)/'security'),
                 '-Xswiftc','-strict-concurrency=complete']
        if disable_manifest_sandbox:command.append('--disable-sandbox')
        environment={key:os.environ[key] for key in ('PATH','DEVELOPER_DIR','SDKROOT','LANG','LC_ALL','TMPDIR') if key in os.environ}
        environment.update(CLANG_MODULE_CACHE_PATH=str(Path(temp)/'modules'),SWIFTPM_MODULECACHE_OVERRIDE=str(Path(temp)/'modules'))
        try:completed=subprocess.run(command,capture_output=True,timeout=300,env=environment)
        except Exception:raise ReportFailure('COMMAND_SAFETY_EXECUTION_FAILED') from None
        if completed.returncode:raise ReportFailure('COMMAND_SAFETY_TEST_PROCESS_FAILED')
        return verify_report(report)


def main():
    parser=argparse.ArgumentParser();parser.add_argument('--package',type=Path,default=Path('apps/apple/KoeKit'))
    args=parser.parse_args()
    try:payload=dict(check='swift-command-safety',status='PASS',executed=run_safety(args.package));code=0
    except ReportFailure as exc:payload=dict(check='swift-command-safety',status='FAIL',reason=str(exc));code=1
    print(json.dumps(payload,sort_keys=True));return code


if __name__=='__main__':raise SystemExit(main())
