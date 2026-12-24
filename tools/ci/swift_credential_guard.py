"""Use the selected Swift toolchain's bundled syntax parser; never echo source."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import subprocess
import tempfile
from credential_guard import fixture_path,repository_paths
from apple_environment import tool_environment


class SwiftGuardFailure(Exception):pass


def clean_environment():
    return tool_environment()


def build_guard(destination):
    try:
        # Keep argv[0]=swiftc: resolving its symlink can select frontend mode.
        environment=clean_environment()
        compiler=Path(subprocess.check_output(['xcrun','--find','swiftc'],text=True,stderr=subprocess.DEVNULL,env=environment).strip()).absolute()
        host=compiler.parent.parent/'lib/swift/host'
        binary=Path(destination)/'swift-credential-guard'
        command=[str(compiler),'-parse-as-library','-module-cache-path',str(Path(destination)/'modules'),
            '-I',str(host),'-L',str(host),'-lSwiftParser','-lSwiftSyntax','-Xlinker','-rpath','-Xlinker',str(host),
            str(Path(__file__).with_name('SwiftCredentialGuard.swift')),'-o',str(binary)]
        developer=next((p for p in compiler.parents if p.name=='Developer' and (p/'Toolchains').is_dir()),None)
        if developer is not None and 'DEVELOPER_DIR' not in environment:environment['DEVELOPER_DIR']=str(developer)
        environment['SDKROOT']=subprocess.check_output(['xcrun','--sdk','macosx','--show-sdk-path'],text=True,env=environment,stderr=subprocess.DEVNULL).strip()
        result=subprocess.run(command,capture_output=True,env=environment,timeout=120)
        if result.returncode:raise SwiftGuardFailure('SWIFT_PARSER_GUARD_BUILD_FAILED')
        return binary
    except SwiftGuardFailure:raise
    except Exception:raise SwiftGuardFailure('SWIFT_PARSER_TOOLCHAIN_UNAVAILABLE') from None


def scan_file(binary,path,*,synthetic=False):
    try:
        result=subprocess.run([str(binary),*(['--synthetic'] if synthetic else []),str(path)],capture_output=True,text=True,timeout=30,env=clean_environment())
        payload=json.loads(result.stdout)
        if payload.get('status') not in ('PASS','FAIL') or result.returncode not in (0,1):raise ValueError()
        rows=payload['findings']
        if any(set(row)!={'line','code'} or type(row['line']) is not int or row['code'] not in ('CREDENTIAL_LITERAL','CREDENTIAL_LOG_FLOW','SOURCE_READ_FAILED','SOURCE_PARSE_FAILED') for row in rows):raise ValueError()
        if (not rows)!=(result.returncode==0):raise ValueError()
        return rows
    except Exception:raise SwiftGuardFailure('SWIFT_SOURCE_GUARD_FAILED') from None


def main():
    parser=argparse.ArgumentParser();parser.add_argument('--root',type=Path,default=Path(__file__).resolve().parents[2]);args=parser.parse_args()
    try:
        findings=[]
        paths=[p for p in repository_paths(args.root) if p.suffix=='.swift']
        with tempfile.TemporaryDirectory(prefix='koe-ci-swift-guard-') as temp:
            binary=build_guard(temp)
            for path in paths:
                absolute=args.root/path
                if absolute.is_symlink() or args.root.resolve() not in absolute.resolve().parents:raise SwiftGuardFailure('UNSAFE_SWIFT_SOURCE_PATH')
                rows=scan_file(binary,absolute,synthetic=fixture_path(path))
                findings.extend(dict(source_id=hashlib.sha256(str(path).encode()).hexdigest()[:12],**row) for row in rows)
        print(json.dumps(dict(check='swift-credential-policy',status='FAIL' if findings else 'PASS',findings=findings),sort_keys=True))
        return 1 if findings else 0
    except SwiftGuardFailure as exc:
        print(json.dumps(dict(check='swift-credential-policy',status='FAIL',reason=str(exc))));return 1


if __name__=='__main__':raise SystemExit(main())
