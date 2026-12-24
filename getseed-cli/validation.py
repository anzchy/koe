"""Offline receive validation. No BLE, authentication, or external dependencies."""
import re
import struct
import zlib
from datetime import datetime

MAGIC = b'\xfc' * 4
MAX_BODY = 8192  # Conservative probe limit; larger firmware frames need evidence.
MAX_FILE = 128 * 1024 * 1024


class ValidationError(ValueError):
    pass


def iter_frames(buf):
    out = []
    while buf:
        if len(buf) < 4:
            if MAGIC.startswith(buf):
                break
            raise ValidationError('Invalid frame prefix')
        if buf[:4] != MAGIC:
            raise ValidationError('Invalid frame magic')
        if len(buf) < 8:
            break
        cmd, size = struct.unpack_from('<HH', buf, 4)
        if size > MAX_BODY:
            raise ValidationError('Frame length exceeds offline safety limit')
        end = 8 + size
        if len(buf) < end + 4:
            break
        if zlib.crc32(buf[:end]) & 0xffffffff != struct.unpack_from('<I', buf, end)[0]:
            raise ValidationError('Frame CRC mismatch')
        out.append((cmd, bytes(buf[8:end])))
        del buf[:end + 4]
    return out


def validate_name(name):
    if not re.fullmatch(r'[A-Za-z0-9][A-Za-z0-9_.-]{0,127}', name) or '..' in name:
        raise ValidationError('Unsafe recording filename')


def normalize_recording_time(value):
    if not isinstance(value, str):
        raise ValidationError('Invalid recording time')
    if re.fullmatch(r'[0-9]{14}', value):
        pattern = '%Y%m%d%H%M%S'
    elif re.fullmatch(r'[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2}', value):
        pattern = '%Y-%m-%d %H:%M:%S'
    else:
        raise ValidationError('Invalid recording time format')
    try:
        stamp = datetime.strptime(value, pattern)
    except ValueError:
        raise ValidationError('Invalid recording calendar date') from None
    return f'{stamp.year:04d}{stamp.month:02d}{stamp.day:02d}{stamp.hour:02d}{stamp.minute:02d}{stamp.second:02d}'


def parse_list(text):
    records = {}
    indexes = {}
    for row in text.split(';'):
        if not row.strip():
            continue
        parts = row.strip().split(',')
        if len(parts) != 4:
            raise ValidationError('Malformed list row')
        index, name, stamp, size = parts
        validate_name(name)
        if not index.isdecimal() or not size.isdecimal():
            raise ValidationError('Malformed list metadata')
        stamp = normalize_recording_time(stamp)
        if not 0 < int(size) <= MAX_FILE:
            raise ValidationError('List size outside safety limit')
        record = dict(index=index, name=name, time=stamp, size=int(size))
        if name in records and records[name] != record:
            raise ValidationError('Conflicting list record')
        if index in indexes and indexes[index] != name:
            raise ValidationError('Conflicting list index')
        records[name] = record
        indexes[index] = name
    return list(records.values())


def ogg_crc(data):
    crc = 0
    for byte in data:
        crc ^= byte << 24
        for _ in range(8):
            crc = ((crc << 1) ^ (0x04c11db7 if crc & 0x80000000 else 0)) & 0xffffffff
    return crc


def validate_ogg(raw):
    """Validate complete single-stream Ogg pages, CRC, sequence and endpoints.

    Container integrity only: not a decoder or proof of audible Opus content.
    """
    pos = 0
    sequence = 0
    serial = None
    ended = False
    continued = False
    while pos < len(raw):
        if ended or len(raw) - pos < 27 or raw[pos:pos+4] != b'OggS':
            raise ValidationError('Invalid or truncated Ogg page')
        if raw[pos+4] != 0:
            raise ValidationError('Unsupported Ogg version')
        flags = raw[pos+5]
        if flags & ~7 or bool(flags & 1) != continued:
            raise ValidationError('Invalid Ogg continuation')
        page_serial, seq = struct.unpack_from('<II', raw, pos+14)
        if serial is None:
            serial = page_serial
            if not flags & 2:
                raise ValidationError('Missing Ogg beginning')
        elif flags & 2:
            raise ValidationError('Unexpected Ogg beginning')
        if page_serial != serial or seq != sequence:
            raise ValidationError('Ogg stream or sequence mismatch')
        count = raw[pos+26]
        table_end = pos + 27 + count
        if table_end > len(raw):
            raise ValidationError('Truncated Ogg lacing')
        lacing = raw[pos+27:table_end]
        end = table_end + sum(lacing)
        if end > len(raw):
            raise ValidationError('Truncated Ogg payload')
        page = bytearray(raw[pos:end])
        expected = struct.unpack_from('<I', page, 22)[0]
        page[22:26] = b'\0' * 4
        if ogg_crc(page) != expected:
            raise ValidationError('Ogg CRC mismatch')
        if count:
            continued = lacing[-1] == 255
        ended = bool(flags & 4)
        if ended and continued:
            raise ValidationError('Incomplete final Ogg packet')
        sequence += 1
        pos = end
    if not sequence or not ended:
        raise ValidationError('Missing Ogg end')


class Download:
    def __init__(self, expected_size=None):
        self.expected_size = expected_size
        self.size = None
        self.buf = None
        self.covered = None
        self.got = 0
        self.done = False
        self.error = None

    def feed(self, cmd, body):
        if self.error:
            return
        try:
            if cmd == 0x0545:
                raise ValidationError('Device reported download error')
            if self.done:
                raise ValidationError('Download frame after completion')
            if cmd == 0x0245:
                if len(body) != 4 or self.size is not None:
                    raise ValidationError('Invalid or repeated file size')
                size, = struct.unpack('<I', body)
                if not 0 < size <= MAX_FILE or (self.expected_size is not None and size != self.expected_size):
                    raise ValidationError('Declared file size mismatch or unsafe size')
                self.size = size
                self.buf = bytearray(size)
                self.covered = bytearray(size)
            elif cmd == 0x0345:
                if self.size is None or len(body) <= 4:
                    raise ValidationError('Data before size or empty data')
                end, = struct.unpack_from('<I', body)
                chunk = body[4:]
                start = end - len(chunk)
                if start < 0 or end > self.size:
                    raise ValidationError('Data offset outside declared file')
                for i, byte in enumerate(chunk, start):
                    if self.covered[i] and self.buf[i] != byte:
                        raise ValidationError('Conflicting overlapping data')
                for i, byte in enumerate(chunk, start):
                    if not self.covered[i]:
                        self.got += 1
                    self.covered[i] = 1
                    self.buf[i] = byte
            elif cmd == 0x0445:
                # Conservative contract: completion carries total u32 size.
                # Must be confirmed on the target firmware before real use.
                if len(body) != 4 or self.size is None or struct.unpack('<I', body)[0] != self.size:
                    raise ValidationError('Invalid completion size')
                self.done = True
        except ValidationError as exc:
            self.error = str(exc)

    def finish(self):
        if self.error:
            raise ValidationError(self.error)
        if not self.done or self.size is None or self.got != self.size:
            raise ValidationError('Incomplete download or coverage hole')
        raw = bytes(self.buf)
        validate_ogg(raw)
        return raw
