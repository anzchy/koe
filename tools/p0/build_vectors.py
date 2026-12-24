"""Build public synthetic v1 vectors, independently of the receiver implementation.

No audio generation: Ogg payloads are arbitrary container-test bytes, not music,
speech or playable Opus. CRC reference uses polynomial long division.
"""
import hashlib
import json
from pathlib import Path
import struct
import sys
import zlib

ROOT = Path(__file__).resolve().parents[2]


def frame(cmd, body=b''):
    head = b'\xfc'*4 + struct.pack('<HH', cmd, len(body)) + body
    return head + struct.pack('<I', zlib.crc32(head))


def page(payload, seq, flags, granule):
    head = b'OggS' + bytes([0, flags]) + struct.pack('<QIII', granule, 123, seq, 0)
    raw = bytearray(head + bytes([1, len(payload)]) + payload)
    polynomial = 0x104c11db7
    remainder = int.from_bytes(raw, 'big') << 32
    while remainder.bit_length() >= polynomial.bit_length():
        remainder ^= polynomial << (remainder.bit_length() - polynomial.bit_length())
    raw[22:26] = struct.pack('<I', remainder)
    return bytes(raw)


def main():
    raw = page(b'container-test', 0, 2, 0) + page(b'end', 1, 4, 48000)
    size = struct.pack('<I', len(raw))
    start = frame(0x0245, size)
    done = frame(0x0445, size)
    def data(chunk, end):
        return frame(0x0345, struct.pack('<I', end) + chunk)
    full = data(raw, len(raw))
    half = len(raw)//2
    rows = []
    def add(name, chunks, accept=False, **kw):
        rows.append(dict(id=name, notifications=[c.hex() for c in chunks], accept=accept, **kw))
    good = start + full + done
    add('normal', [good], True)
    add('fragmented-bytewise', [bytes([x]) for x in good], True)
    add('out-of-order', [start, data(raw[half:], len(raw)), data(raw[:half], half), done], True)
    add('identical-overlap', [start, full, full, done], True)
    add('missing-crc', [good[:-4]])
    add('bad-crc', [start, full[:-1]+bytes([full[-1]^1]), done])
    add('truncated-header', [good[:7]])
    add('malicious-length', [b'\xfc'*4+struct.pack('<HH', 0x0345, 65535)])
    add('wrong-magic', [b'junk'+good])
    add('hole-at-start', [start, data(raw[half:], len(raw)), done])
    add('hole-in-middle', [start, data(raw[:10], 10), data(raw[20:], len(raw)), done])
    add('conflicting-overlap', [start, full, data(b'X', 1), done])
    add('offset-underflow', [start, data(b'XX', 1), done])
    add('offset-overflow', [start, data(raw, len(raw)+1), done])
    add('error-then-done', [start, full, frame(0x0545,b'\x01'), done])
    add('empty-error-then-done', [start, full, frame(0x0545), done])
    add('wrong-completion-size', [start, full, frame(0x0445,struct.pack('<I',len(raw)+1))])
    add('empty-completion', [start, full, frame(0x0445)])
    add('missing-completion', [start, full])
    add('no-data', [start])
    add('no-response', [])
    add('repeated-size', [start, start, full, done])
    add('zero-size', [frame(0x0245,b'\0'*4),done])
    add('huge-file', [frame(0x0245,struct.pack('<I',0xffffffff))])
    add('data-before-size', [full,start,done])
    add('size-body-truncated', [frame(0x0245,b'\0')])
    add('empty-data', [start,frame(0x0345,b'\0'*4),done])
    add('trailing-frame-truncated', [good+b'\xfc'])
    add('error-after-done-same-notification', [good+frame(0x0545,b'\x01')])
    oggs = [('normal',raw,True), ('truncated-header', raw[:20],False),
            ('truncated-payload',raw[:-1],False), ('trailing-junk',raw+b'X',False),
            ('bad-page-crc',raw[:-1]+b'X',False), ('missing-end',raw[:42],False),
            ('wrong-sequence',page(b'x',0,2,0)+page(b'y',2,4,1),False),
            ('no-beginning',page(b'x',0,4,1),False)]
    for name, content, ok in oggs:
        if not ok:
            n = len(content)
            add('ogg-'+name,[frame(0x0245,struct.pack('<I',n)),data(content,n),frame(0x0445,struct.pack('<I',n))])
    list_rows = [
        dict(id='multiple-responses', bodies=['1,test-a,20260101000000,73;', '2,test-b,20260101000001,74;'], count=2, accept=True),
        dict(id='duplicate-response', bodies=['1,test-a,20260101000000,73;']*2, count=1, accept=True),
        dict(id='explicit-empty', bodies=[''], count=0, accept=True),
        dict(id='timeout', bodies=[], count=0, accept=False),
        dict(id='unverified-count', bodies=['1,test-a,20260101000000,73;'], count=None, accept=False),
        dict(id='missing-page', bodies=['1,test-a,20260101000000,73;'], count=2, accept=False),
        dict(id='conflict', bodies=['1,test-a,20260101000000,73;', '1,test-a,20260101000000,74;'], count=1, accept=False),
        dict(id='malformed', bodies=['not-a-list'], count=0, accept=False),
        dict(id='path-traversal', bodies=['1,../escape,20260101,73;'], count=1, accept=False),
    ]
    for row in list_rows:
        row['notifications'] = [frame(0x0043,b.encode()).hex() for b in row.pop('bodies')]
    fixture = dict(schema='koe-p0-v1', provenance='synthetic container bytes; no device, credential or audio material',
                   expected_hex=raw.hex(), expected_sha256=hashlib.sha256(raw).hexdigest(),
                   downloads=rows, lists=list_rows,
                   ogg=[dict(id=n,hex=v.hex(),accept=ok) for n,v,ok in oggs])
    target = ROOT/'contracts/p0/v1/receive.json'
    rendered = json.dumps(fixture,indent=2)+'\n'
    if '--check' in sys.argv:
        if target.read_text() != rendered:
            raise SystemExit('Vector regeneration mismatch')
        print('Vector regeneration identical: PASS')
    else:
        target.write_text(rendered)


if __name__ == '__main__':
    main()
