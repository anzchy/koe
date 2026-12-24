"""Whitelist the existing CLI record format using only public contract case IDs.

Never echo unmatched text, paths, raw errors, payloads or partially matched lines.
"""
import argparse
import json
from pathlib import Path
import re

REASONS=frozenset(('malformedFrame','oversizedBody','badCRC','truncated','invalidList',
                   'unknownCount','incompleteList','timeout','transportFailure','unexpectedFailure','unclassified'))
EXECUTION_FAILURES=frozenset(('transportFailure','unexpectedFailure'))
ROW=re.compile(r'(PASS|FAIL) ([a-z][a-z0-9-]{0,63}) expected=(accept|reject) observed=(accept|reject) (entries=([0-9]{1,4})|reason=([A-Za-z]+))')
SUMMARY=re.compile(r'Lists: ([0-9]{1,2})/([0-9]{1,2}) matched\. Download/Ogg vectors: 44 deferred to ticket 04\.')


def summarize(contract,log,exit_code):
    try:
        payload=json.loads(Path(contract).read_text(encoding='utf-8'))
        cases=payload['lists']
        if payload.get('schema')!='koe-p0-v1' or len(cases)!=9:raise ValueError()
        if any(not isinstance(c.get('id'),str) or not re.fullmatch(r'[a-z][a-z0-9-]{0,63}',c['id']) or type(c.get('accept')) is not bool for c in cases):raise ValueError()
        expected={c['id']:'accept' if c['accept'] else 'reject' for c in cases}
        if len(expected)!=9:raise ValueError()
        with open(log,'rb') as stream:raw=stream.read(1024*1024+1)
        if len(raw)>1024*1024:raise ValueError()
        lines=raw.decode('utf-8').splitlines()
    except Exception:return ['FAIL: replay-report INPUT_OR_LOG_INVALID'],1
    output=[];seen={};summaries=[];invalid=False
    for line in lines:
        if not line:continue
        matched=ROW.fullmatch(line)
        if matched:
            status,identity,declared,observed,detail,entries,reason=matched.groups()
            if identity not in expected or identity in seen or (reason is not None and reason not in REASONS):
                invalid=True;continue
            if entries is not None and int(entries)>1000:invalid=True;continue
            if (observed=='accept')!=(entries is not None):invalid=True;continue
            actual='PASS' if status=='PASS' and observed==expected[identity] and reason not in EXECUTION_FAILURES else 'FAIL'
            if declared!=expected[identity] or status!=actual:invalid=True
            canonical_detail='entries='+str(int(entries)) if entries is not None else 'reason='+reason
            output.append(f'{actual} {identity} expected={expected[identity]} observed={observed} {canonical_detail}')
            seen[identity]=actual
            continue
        matched=SUMMARY.fullmatch(line)
        if matched:summaries.append(tuple(int(x) for x in matched.groups()));continue
        # A CLI failure may include stderr text; it must never reach CI logs.
        invalid=True
    passed=sum(value=='PASS' for value in seen.values())
    if len(summaries)!=1 or summaries[0]!=(passed,9):invalid=True
    if set(seen)!=set(expected):invalid=True
    if summaries and len(summaries)==1 and summaries[0]==(passed,9):
        output.append(f'Lists: {passed}/9 matched. Download/Ogg vectors: 44 deferred to ticket 04.')
    failed=invalid or exit_code!=0 or passed!=9
    if failed:output.append('FAIL: replay-report CASE_MISMATCH_OR_UNAPPROVED_OUTPUT')
    return output,1 if failed else 0


def main():
    parser=argparse.ArgumentParser();parser.add_argument('--contract',required=True,type=Path)
    parser.add_argument('--log',required=True,type=Path);parser.add_argument('--exit-code',required=True,type=int)
    args=parser.parse_args();lines,code=summarize(args.contract,args.log,args.exit_code)
    for line in lines:print(line)
    return code


if __name__=='__main__':raise SystemExit(main())
