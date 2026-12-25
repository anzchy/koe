"""Rebuild public contracts in an isolated tree; compare exact bytes, never rewrite."""
import argparse
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile


class CheckFailure(Exception):
    def __init__(self,code):self.code=code;super().__init__(code)


def verify_contract(root):
    root=Path(root)
    source=root/'contracts/p0/v1/receive.json'
    generator=root/'tools/p0/build_vectors.py'
    try:
        expected=source.read_bytes()
        with tempfile.TemporaryDirectory(prefix='koe-ci-contract-') as temp:
            isolated=Path(temp)
            (isolated/'tools/p0').mkdir(parents=True)
            (isolated/'contracts/p0/v1').mkdir(parents=True)
            copied=isolated/'tools/p0/build_vectors.py'
            shutil.copyfile(generator,copied)
            run=subprocess.run([sys.executable,'-I','-B',str(copied)],cwd=isolated,
                               capture_output=True,timeout=30)
            if run.returncode:raise CheckFailure('CONTRACT_REBUILD_FAILED')
            rebuilt=(isolated/'contracts/p0/v1/receive.json').read_bytes()
        if expected!=rebuilt:raise CheckFailure('CONTRACT_BYTES_DIFFER')
        payload=json.loads(rebuilt)
    except CheckFailure:raise
    except Exception:raise CheckFailure('CONTRACT_INPUT_OR_REBUILD_INVALID') from None
    counts={section:len(payload.get(section,[])) for section in ('lists','downloads','ogg')}
    if payload.get('schema')!='koe-p0-v1' or counts!=dict(lists=9,downloads=36,ogg=8):
        raise CheckFailure('CONTRACT_SCHEMA_OR_COUNTS_CHANGED')
    for section in counts:
        rows=payload[section]
        if any(not isinstance(r.get('accept'),bool) or not isinstance(r.get('id'),str) for r in rows) or len({r['id'] for r in rows})!=len(rows):
            raise CheckFailure('CONTRACT_CASE_IDENTITIES_INVALID')
    return dict(**counts,total=sum(counts.values()))


def main():
    parser=argparse.ArgumentParser();parser.add_argument('--root',type=Path,default=Path(__file__).resolve().parents[2])
    args=parser.parse_args()
    try:result=dict(check='contract-byte-rebuild',status='PASS',**verify_contract(args.root));code=0
    except CheckFailure as exc:result=dict(check='contract-byte-rebuild',status='FAIL',reason=exc.code);code=1
    print(json.dumps(result,sort_keys=True));return code


if __name__=='__main__':raise SystemExit(main())
