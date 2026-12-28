"""Verify an actual SwiftPM lock. Does not fetch dependencies or create a lock."""
import json
import re
import sys
from pathlib import Path


def verify(path):
    try:
        data = json.loads(Path(path).read_text())
    except (OSError, ValueError):
        raise ValueError('PIN_MISSING_OR_INVALID') from None
    if not isinstance(data, dict) or data.get('version') not in (2, 3):
        raise ValueError('PIN_SCHEMA')
    pins = data.get('pins')
    if not isinstance(pins, list) or len(pins) != 1:
        raise ValueError('PIN_COUNT')
    pin = pins[0]
    if not isinstance(pin, dict):
        raise ValueError('PIN_IDENTITY')
    if pin.get('identity') != 'grdb.swift' or pin.get('location') not in (
        'https://github.com/groue/GRDB.swift.git', 'https://github.com/groue/GRDB.swift'
    ) or pin.get('kind') != 'remoteSourceControl':
        raise ValueError('PIN_IDENTITY')
    state = pin.get('state', {})
    if not isinstance(state, dict):
        raise ValueError('PIN_STATE')
    revision = state.get('revision', '')
    if state.get('version') != '7.12.1' or state.get('branch') is not None:
        raise ValueError('PIN_VERSION')
    if not isinstance(revision, str) or not re.fullmatch(r'[0-9a-f]{40}', revision) or not revision.startswith('ba709ef'):
        raise ValueError('PIN_REVISION')
    return {'schema': 1, 'status': 'verified', 'version': '7.12.1', 'revision': revision}


if __name__ == '__main__':
    try:
        if len(sys.argv) != 2:
            raise ValueError('ARGUMENTS')
        print(json.dumps(verify(sys.argv[1]), sort_keys=True))
    except ValueError as error:
        print(json.dumps({'schema': 1, 'status': 'failed', 'reason': str(error)}))
        sys.exit(1)
