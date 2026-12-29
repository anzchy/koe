#!/usr/bin/env python3
"""Prepare the actual tracked PR46 synthetic process host; never execute Swift.

The fixed destination is part of the frozen process-test contract. Refresh only
an owned, marked host by archiving it, never accepting an old executable. A
pre-existing unmarked experiment must be archived explicitly by its owner.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import stat
import subprocess
import sys
import uuid

INPUTS = ('apps/apple/KoeKit/Tests/KoeStoreTests/PR46RegressionSupport.swift',
          'apps/apple/KoeCLI/Tests/KoeCLITests/PR46FailureHost.swift')
RELATIVE = '.koe-evidence/c2-pr46-r1-red/host'
MARKER = '.pr46-ci-owned.json'
class HostPreparationFailure(ValueError): pass

def regular(path, limit=1024*1024):
    try:
        fd=os.open(path, os.O_RDONLY | os.O_NOFOLLOW)
        with os.fdopen(fd, 'rb') as stream:
            info=os.fstat(stream.fileno())
            if not stat.S_ISREG(info.st_mode) or info.st_nlink!=1 or info.st_uid!=os.getuid() or info.st_size>limit:
                raise HostPreparationFailure('PR46_INPUT_UNSAFE')
            data=stream.read(limit+1)
            after=os.fstat(stream.fileno())
            if len(data)>limit or (info.st_size,info.st_mtime_ns,info.st_ctime_ns)!=(after.st_size,after.st_mtime_ns,after.st_ctime_ns):
                raise HostPreparationFailure('PR46_INPUT_CHANGED')
            return data
    except OSError:
        raise HostPreparationFailure('PR46_INPUT_UNAVAILABLE') from None

def within(repo, relative, create=False):
    current=repo
    for part in Path(relative).parts:
        if part in ('..','.') or part.startswith('/'):
            raise HostPreparationFailure('PR46_PATH_UNSAFE')
        current=current/part
        try: info=current.lstat()
        except FileNotFoundError:
            if not create: continue
            current.mkdir(mode=0o700); info=current.lstat()
        if stat.S_ISLNK(info.st_mode) or info.st_uid!=os.getuid():
            raise HostPreparationFailure('PR46_PATH_UNSAFE')
        if current!=repo/relative and not stat.S_ISDIR(info.st_mode):
            raise HostPreparationFailure('PR46_PATH_UNSAFE')
        if stat.S_ISDIR(info.st_mode) and stat.S_IMODE(info.st_mode)&0o022:
            raise HostPreparationFailure('PR46_PATH_UNSAFE')
    return current

def write_new(path, data):
    fd=os.open(path,os.O_WRONLY|os.O_CREAT|os.O_EXCL|os.O_NOFOLLOW,0o600)
    with os.fdopen(fd,'wb') as stream: stream.write(data)

def applicable(repo):
    present=[(repo/p).exists() or (repo/p).is_symlink() for p in INPUTS]
    if any(present) and not all(present): raise HostPreparationFailure('PR46_SOURCE_INCOMPLETE')
    return all(present)

def prepare(repo):
    repo=Path(repo).absolute()
    if repo.is_symlink() or not repo.is_dir(): raise HostPreparationFailure('PR46_REPO_UNSAFE')
    if not applicable(repo): return None
    source={}
    for name in (*INPUTS,'apps/apple/KoeKit/Package.swift'):
        source[name]=regular(within(repo,name))
    base=within(repo,str(Path(RELATIVE).parent),create=True)
    # All outputs are private. Never chmod or erase a pre-existing foreign root.
    if stat.S_IMODE((repo/'.koe-evidence').stat().st_mode)&0o022: raise HostPreparationFailure('PR46_OUTPUT_NOT_PRIVATE')
    if stat.S_IMODE(base.stat().st_mode)&0o077: raise HostPreparationFailure('PR46_OUTPUT_NOT_PRIVATE')
    lock=base/'.pr46-prepare-lock'
    try: lock.mkdir(mode=0o700)
    except FileExistsError: raise HostPreparationFailure('PR46_PREPARATION_BUSY') from None
    try:
        host=within(repo,RELATIVE)
        marker={'schema':1,'repository':str(repo)}
        if host.exists():
            if not host.is_dir(): raise HostPreparationFailure('PR46_OUTPUT_UNSAFE')
            try: previous=json.loads(regular(host/MARKER))
            except (ValueError,HostPreparationFailure): raise HostPreparationFailure('PR46_UNOWNED_OUTPUT') from None
            if previous!=marker: raise HostPreparationFailure('PR46_UNOWNED_OUTPUT')
        stage=base/('.pr46-host-new-'+uuid.uuid4().hex); stage.mkdir(mode=0o700)
        directory=stage/'Sources';directory.mkdir(mode=0o700)
        directory=directory/'PR46Host';directory.mkdir(mode=0o700)
        for name in INPUTS: write_new(directory/Path(name).name,source[name])
        manifest='''// swift-tools-version: 6.0
import PackageDescription
let package = Package(name: "PR46RegressionHost", platforms: [.macOS("26.0")],
 products: [.executable(name: "PR46Host", targets: ["PR46Host"])],
 dependencies: [.package(path: %s)],
 targets: [.executableTarget(name: "PR46Host", dependencies: [%s],
 swiftSettings: [.define("PR46_HOST")])], swiftLanguageModes: [.v6])
''' % (json.dumps(str(repo/'apps/apple/KoeKit')), ','.join('.product(name: '+json.dumps(p)+', package: "KoeKit")' for p in ('KoeStore','KoeDownload','KoeSession','KoeProtocol')))
        write_new(stage/'Package.swift',manifest.encode())
        write_new(stage/MARKER,(json.dumps(marker,sort_keys=True)+'\n').encode())
        write_new(stage/'inputs.json',(json.dumps({k:hashlib.sha256(v).hexdigest() for k,v in source.items()},sort_keys=True)+'\n').encode())
        if host.exists(): host.rename(base/('.pr46-host-archive-'+uuid.uuid4().hex))
        stage.rename(host)
        return host
    finally: lock.rmdir()

def build_host(repo, logs, run, swift_options=()):
    """A build prerequisite, never a test receipt. Any failure stops full tests."""
    from verify_package_locks import verify_lock, verify_production_locks
    repo=Path(repo); logs=Path(logs)
    if not applicable(repo): return None
    info=logs.lstat()
    if not stat.S_ISDIR(info.st_mode) or info.st_uid!=os.getuid() or stat.S_IMODE(info.st_mode)&0o077:
        raise HostPreparationFailure('PR46_LOG_ROOT_UNSAFE')
    host=prepare(repo)
    if host is None: return None
    verify_production_locks(repo)
    commands=[['swift','package','--package-path',str(host),*swift_options,'resolve'],
              ['swift','build','--package-path',str(host),'--product','PR46Host',
               '--disable-automatic-resolution','-Xswiftc','-strict-concurrency=complete',
               '-Xswiftc','-enable-testing',*swift_options]]
    for index,argv in enumerate(commands):
        process=run(argv,cwd=repo)
        path=logs/('pr46-host-'+str(index)+'.log')
        write_new(path,(process.stdout+process.stderr).encode())
        if process.returncode: raise HostPreparationFailure('PR46_HOST_BUILD_FAILED')
        verify_lock(host/'Package.resolved'); verify_production_locks(repo)
    executable=host/'.build/debug/PR46Host'
    if not executable.is_file() or not os.access(executable,os.X_OK) or host.resolve() not in executable.resolve().parents:
        raise HostPreparationFailure('PR46_HOST_EXECUTABLE_MISSING')
    return commands[-1]

def main():
    parser=argparse.ArgumentParser();parser.add_argument('--repo',type=Path,default=Path.cwd())
    parser.add_argument('--build',action='store_true');parser.add_argument('--logs',type=Path)
    for name in ('cache-path','config-path','security-path'):parser.add_argument('--'+name)
    args=parser.parse_args()
    try:
        if args.build:
            if args.logs is None or not args.logs.is_dir() or args.logs.is_symlink(): raise HostPreparationFailure('PR46_LOG_ROOT_UNSAFE')
            options=[]
            for name in ('cache_path','config_path','security_path'):
                if getattr(args,name):options.extend(['--'+name.replace('_','-'),getattr(args,name)])
            result=build_host(args.repo,args.logs,lambda argv,**kw: subprocess.run(argv,text=True,capture_output=True,check=False,**kw),options)
        else:result=prepare(args.repo)
        print('PR46_HOST_READY' if result else 'PR46_HOST_NOT_APPLICABLE')
        return 0
    except (ValueError,OSError,subprocess.SubprocessError):
        print('PR46_HOST_PREPARATION_FAILED',file=sys.stderr);return 78
if __name__=='__main__':raise SystemExit(main())
