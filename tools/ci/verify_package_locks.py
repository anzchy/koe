#!/usr/bin/env python3
"""Read-only C1 production pins and multi-product Swift execution receipts."""
import argparse
import json
import os
from pathlib import Path
import re
import stat

VERSION='7.12.1'
REVISION='ba709ef3c4976c5bde0eea7e997d6a7e31ac1c8d'
LOCATION='https://github.com/groue/GRDB.swift.git'
PACKAGES=('KoeKit','KoeCLI','KoeProbe')
class PackageLockFailure(ValueError):pass

def _read(path):
    path=Path(path)
    if any(parent.is_symlink() and str(parent) not in ('/var','/tmp') for parent in (path,*path.parents)):
        raise PackageLockFailure('PACKAGE_LOCK_UNSAFE')
    try:
        fd=os.open(path,os.O_RDONLY|getattr(os,'O_NOFOLLOW',0))
        with os.fdopen(fd,'rb') as stream:
            info=os.fstat(stream.fileno())
            if not stat.S_ISREG(info.st_mode) or info.st_nlink!=1 or info.st_size>1024*1024:
                raise PackageLockFailure('PACKAGE_LOCK_UNSAFE')
            return stream.read()
    except FileNotFoundError:raise PackageLockFailure('PACKAGE_LOCK_MISSING') from None
    except OSError:raise PackageLockFailure('PACKAGE_LOCK_UNREADABLE') from None

def uses_store(repo):
    repo=Path(repo)
    manifest=repo/'apps/apple/KoeKit/Package.swift'
    if manifest.is_symlink():raise PackageLockFailure('KOEKIT_MANIFEST_UNSAFE')
    try:text=manifest.read_text(encoding='utf-8')
    except (OSError,UnicodeError):raise PackageLockFailure('KOEKIT_MANIFEST_UNAVAILABLE') from None
    return (repo/'apps/apple/KoeKit/Sources/KoeStore').is_dir() or bool(re.search(r'\bKoeStore\b|\bGRDB\b|groue/GRDB',text))

def _pairs(values):
    result={}
    for key,value in values:
        if key in result:raise PackageLockFailure('PACKAGE_LOCK_INVALID')
        result[key]=value
    return result

def verify_lock(path):
    try:
        data=json.loads(_read(path),object_pairs_hook=_pairs)
        if data.get('version') not in (2,3) or not isinstance(data.get('pins'),list):raise ValueError()
        if 'originHash' in data and not re.fullmatch(r'[a-f0-9]{64}',data['originHash']):raise ValueError()
        pins=data['pins']
        if len(pins)!=1:raise PackageLockFailure('PACKAGE_LOCK_PIN_MISMATCH')
        pin=pins[0];state=pin.get('state',{})
        if (pin.get('identity')!='grdb.swift' or pin.get('kind')!='remoteSourceControl' or pin.get('location')!=LOCATION
            or state.get('version')!=VERSION or state.get('revision')!=REVISION or state.get('branch') is not None):
            raise PackageLockFailure('PACKAGE_LOCK_PIN_MISMATCH')
        return True
    except PackageLockFailure:raise
    except (ValueError,TypeError,AttributeError,KeyError):raise PackageLockFailure('PACKAGE_LOCK_INVALID') from None

def production_packages(repo):
    """KoeApp joins once its directory exists; older checkouts stay valid."""
    app=Path(repo)/'apps/apple/KoeApp'
    return PACKAGES+(('KoeApp',) if app.exists() or app.is_symlink() else ())

def verify_production_locks(repo):
    if not uses_store(repo):return False # P1-only fixtures/older checkouts have no Store dependency
    for package in production_packages(repo):verify_lock(Path(repo)/'apps/apple'/package/'Package.resolved')
    return True

_ANSI=re.compile(r'\x1b\[[0-?]*[ -/]*[@-~]')
_SUMMARY=re.compile(r'(?m)^\s*(?:[✔✓✘◇-]\s*)?Test run with (\d+) tests? in [^\n]*?\b(passed|failed)\b[^\n]*')
_START=re.compile(r'(?m)^\s*(?:[◇✔✓-]\s*)?Test run started\.[^\n]*')
def _skips(text):
    summaries=[int(n) for n in re.findall(r'(?i)\b(\d+)\s+(?:tests?\s+)?(?:skipped|disabled)\b',text)]
    lines={line.strip() for line in text.splitlines() if re.search(r'(?i)^\s*(?:[➜↷◇✔✘✓-]\s*)?Test(?: Case)?\s+.+\s+(?:was\s+)?(?:skipped|disabled)(?=[:.\s]|$)',line)}
    suites=any(re.search(r'(?i)^\s*(?:[➜↷◇✔✘✓-]\s*)?Suite\s+.+\s+(?:skipped|disabled)(?=[:.\s]|$)',line) for line in text.splitlines())
    return max([len(lines),int(suites),*summaries])

def swift_summary(output,expected_products=None):
    """Every Swift Testing run must finish nonzero and unskipped. XCTest0 is not a Swift product."""
    text=_ANSI.sub('',output);starts=list(_START.finditer(text));products=[]
    if starts:
        segments=[text[m.start():starts[i+1].start() if i+1<len(starts) else len(text)] for i,m in enumerate(starts)]
    else:
        matches=list(_SUMMARY.finditer(text))
        segments=[text[matches[i-1].end() if i else 0: m.end() if i+1<len(matches) else len(text)] for i,m in enumerate(matches)]
    for segment in segments:
        matches=list(_SUMMARY.finditer(segment));skipped=_skips(segment)
        total=int(matches[0].group(1)) if len(matches)==1 else 0
        passed=len(matches)==1 and matches[0].group(2)=='passed' and total>0 and skipped==0
        products.append(dict(test_count=total,executed=max(0,total-skipped),skipped=skipped,passed=passed))
    valid=bool(products) and all(p['passed'] for p in products)
    if expected_products is not None:valid=valid and len(products)==expected_products
    return dict(passed=valid,executed=sum(p['executed'] for p in products),skipped=sum(p['skipped'] for p in products),products=products)

def main():
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--repo',type=Path,default=Path.cwd());parser.add_argument('--project-lock',type=Path)
    parser.add_argument('--requires-store',action='store_true');parser.add_argument('--swift-report',type=Path)
    parser.add_argument('--expected-products',type=int)
    args=parser.parse_args()
    try:
        if args.swift_report:
            try:summary=swift_summary(args.swift_report.read_text(encoding='utf-8'),args.expected_products)
            except (OSError,UnicodeError):raise PackageLockFailure('SWIFT_REPORT_MISSING_OR_INVALID') from None
            payload=dict(check='swift-product-execution',status='PASS' if summary['passed'] else 'FAIL',**summary)
            print(json.dumps(payload,sort_keys=True));return 0 if summary['passed'] else 1
        if args.requires_store:return 0 if uses_store(args.repo) else 3
        required=verify_production_locks(args.repo)
        if args.project_lock:verify_lock(args.project_lock)
        print(json.dumps(dict(check='production-package-locks',status='PASS',locks=len(production_packages(args.repo)) if required else 0,project=bool(args.project_lock)),sort_keys=True))
        return 0
    except PackageLockFailure as error:
        print(json.dumps(dict(check='production-package-locks',status='FAIL',reason=str(error)),sort_keys=True));return 1
if __name__=='__main__':raise SystemExit(main())
