"""Fail closed when SwiftPM's filtered safety run did not execute real test cases."""
import argparse
import json
from pathlib import Path
import re
import xml.etree.ElementTree as ET


class ReportFailure(Exception):pass


def verify_report(path):
    try:root=ET.parse(path).getroot()
    except Exception:raise ReportFailure('SAFETY_REPORT_MISSING_OR_INVALID') from None
    if root.tag.rsplit('}',1)[-1] not in ('testsuite','testsuites'):
        raise ReportFailure('SAFETY_REPORT_MISSING_OR_INVALID')
    cases=[]
    for node in root.iter():
        tag=node.tag.rsplit('}',1)[-1]
        if tag in ('failure','error'):raise ReportFailure('SAFETY_TEST_FAILURE')
        if tag in ('testsuite','testsuites'):
            for key in ('failures','errors','skipped'):
                try:
                    if int(node.get(key,'0'))!=0:raise ReportFailure('SAFETY_TEST_FAILURE')
                except ValueError:raise ReportFailure('SAFETY_REPORT_INVALID_COUNTS') from None
        if tag=='testcase':cases.append(node)
    executed=[]
    for case in cases:
        if any(n.tag.rsplit('}',1)[-1]=='skipped' for n in case):
            raise ReportFailure('COMMAND_SAFETY_SKIPPED_TESTS')
        identity=case.get('classname','')+'/'+case.get('name','')
        if not re.search(r'(^|[./\s])CommandSafety([./\s(]|$)',identity):
            raise ReportFailure('SAFETY_REPORT_UNRELATED_TEST')
        executed.append(case)
    if not executed:raise ReportFailure('COMMAND_SAFETY_ZERO_EXECUTED_TESTS')
    return len(executed)


def main():
    parser=argparse.ArgumentParser();parser.add_argument('report',type=Path);args=parser.parse_args()
    try:result=dict(check='command-safety-execution',status='PASS',executed=verify_report(args.report));code=0
    except ReportFailure as exc:result=dict(check='command-safety-execution',status='FAIL',reason=str(exc));code=1
    print(json.dumps(result,sort_keys=True));return code


if __name__=='__main__':raise SystemExit(main())
