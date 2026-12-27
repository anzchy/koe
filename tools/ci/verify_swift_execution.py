#!/usr/bin/env python3
"""Verify fresh Swift xUnit identities against completed console execution.

The caller creates a new empty directory before invoking Swift. Swift versions
may emit NAME.xml, NAME-swift-testing.xml, or both (an empty XCTest report).
Summary cardinality is deliberately not a test-domain identity signal.
"""
import argparse
import json
from pathlib import Path
import re
import xml.etree.ElementTree as ET
from verify_package_locks import PackageLockFailure, _read, swift_summary


def verify_execution(output, requested, domains):
    requested = Path(requested)
    if not domains or any(not re.fullmatch(r'[A-Za-z][A-Za-z0-9]*Tests', d) for d in domains):
        raise PackageLockFailure('SWIFT_DOMAIN_REQUIREMENT_INVALID')
    allowed = {requested.name, requested.stem + '-swift-testing.xml'}
    try:
        files = list(requested.parent.iterdir())
        if not files or any(p.name not in allowed for p in files):
            raise ValueError()
        identities = set()
        counts = {d: 0 for d in domains}
        for path in files:
            raw = _read(path)
            if b'<!DOCTYPE' in raw.upper() or b'<!ENTITY' in raw.upper():
                raise ValueError()
            root = ET.fromstring(raw)
            if root.tag not in ('testsuites', 'testsuite'):
                raise ValueError()
            if root.tag == 'testsuites':
                if any(c.tag != 'testsuite' for c in root): raise ValueError()
                if 'tests' in root.attrib and int(root.get('tests')) != len(list(root.iter('testcase'))): raise ValueError()
                for key in ('failures', 'errors', 'skipped', 'disabled'):
                    if int(root.get(key, '0')) != 0: raise ValueError()
            for suite in root.iter('testsuite'):
                cases = list(suite.iter('testcase'))
                if int(suite.attrib['tests']) != len(cases):
                    raise ValueError()
                for key in ('failures', 'errors', 'skipped', 'disabled'):
                    if int(suite.get(key, '0')) != 0:
                        raise ValueError()
            for case in root.iter('testcase'):
                cls, name = case.get('classname', ''), case.get('name', '')
                if not cls or not name or list(case):
                    # Swift's successful cases are leaves; no failure/error,
                    # skipped/disabled or unknown result state is accepted.
                    raise ValueError()
                identity = (cls, name)
                if identity in identities:
                    raise ValueError()
                identities.add(identity)
                for domain in domains:
                    if cls.startswith(domain + '.'):
                        counts[domain] += 1
        summary = swift_summary(output)
        if not summary['passed'] or summary['executed'] != len(identities) or not all(counts.values()):
            raise ValueError()
        return dict(passed=True, executed=len(identities), skipped=0, domains=counts,
                    products=summary['products'])
    except (OSError, ValueError, TypeError, KeyError, ET.ParseError):
        raise PackageLockFailure('SWIFT_DOMAIN_EXECUTION_UNVERIFIED') from None


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--log', type=Path, required=True)
    parser.add_argument('--xunit', type=Path, required=True)
    parser.add_argument('--domain', action='append', required=True)
    args = parser.parse_args()
    try:
        result = verify_execution(_read(args.log).decode('utf-8'), args.xunit, args.domain)
        print(json.dumps(dict(check='swift-domain-execution', status='PASS', **result), sort_keys=True))
        return 0
    except (PackageLockFailure, UnicodeError) as error:
        reason = str(error) if isinstance(error, PackageLockFailure) else 'SWIFT_DOMAIN_EXECUTION_UNVERIFIED'
        print(json.dumps(dict(check='swift-domain-execution', status='FAIL', reason=reason), sort_keys=True))
        return 1


if __name__ == '__main__':
    raise SystemExit(main())
