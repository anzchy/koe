#!/usr/bin/env python3
"""
GetSeed (firmware 0.2.5+) BLE challenge-response — SOLVED & VERIFIED.

Recovered from the official Android app com.biji.getnotes v4.4.0
(lib/arm64-v8a/libapp.so, Flutter/Dart AOT, not obfuscated) by compiling the
Dart runtime with blutter and reading the named disassembly of
    package:jiatui_meet/cmd/bind_auth_cmd_parser.dart :: BindAuthCmdParser
    package:jiatui_meet/cmd/bind_auth_session.dart    :: BindAuthSession

The per-session "auth proof" (logical command 0x43) is NOT a CBC-MAC and does
NOT use ECDH/HKDF (those PointyCastle classes are linked for the one-time BIND
flow — buildBindPart1/buildBindPart2 — not for the per-connection proof).

CONSTRUCTION (BindAuthCmdParser.buildAuthProof, addr 0xf100d0):
    block = bytes([0xA1, 0x01, txn]) + nonce(12) + bytes([0x00])   # 16 bytes
    ct    = AES_128_ECB(key=auth_key).encrypt(block)               # single block
    resp  = ct[:12]
The command frame then emitted (buildAuthProof via _request(0x43, txn)) is:
    [0x43, txn, resp(12), 0x00, 0x00]                              # 16 bytes

Verified against the one captured BLE sample (auth_key from the device's
cloud auth-key API response — see §8.2 of 原理说明.md):
    auth_key = 5745c6485dad907497f65d36b5c1f0e0
    nonce    = ab19908b46ce18fab7d1b2c0      (txn = 0x01)
    resp     = 4d420a6fd621b0e409131783      -> reproduced exactly.

LAYERING
--------
Two independent AES-128-ECB layers, two different keys, don't confuse them:
  - PROOF layer (this module):   key = per-device auth_key (cloud "一机一码")
  - TRANSPORT layer (9000 chan):  key = b"Walkiz52832iLock" (fixed), wraps each
    16-byte logical frame (0x01/0x02/0x42/0x43/... and device replies) before
    writing 9001 / after reading 9002. See getseed.py.

The auth_key is per device, provisioned by the cloud and bound to the account.
Obtain yours from the app's own traffic once (your own bound device):
    POST https://dmind.luojilab.com/voicenotes/mind/app/v1/devices/auth-key
    -> {"c":{"auth_key":"<32 hex chars>"}}
and cache it; the device never needs the cloud again once paired.
"""
from __future__ import annotations

from Crypto.Cipher import AES

# Fixed transport-layer key for the 9000/9001/9002 AES-128-ECB envelope.
# NOT the authentication secret.
WALKIZ_TRANSPORT_KEY = b"Walkiz52832iLock"

# Fixed 3-byte prefix of the AES-ECB proof block ([0xA1, 0x01, txn]).
_PROOF_PREFIX = bytes([0xA1, 0x01])

# Known-good regression sample (auth_key is this specific device's cloud key).
SAMPLE_AUTH_KEY = bytes.fromhex("5745c6485dad907497f65d36b5c1f0e0")
SAMPLE_NONCE = bytes.fromhex("ab19908b46ce18fab7d1b2c0")
SAMPLE_TXN = 0x01
SAMPLE_RESPONSE = bytes.fromhex("4d420a6fd621b0e409131783")


def respond(nonce12: bytes, auth_key: bytes, txn: int = 0x01) -> bytes:
    """Compute the 12-byte auth proof for a device challenge.

    nonce12  : the 12-byte nonce the device returned in its 0xC2 reply.
    auth_key : this device's 16-byte per-device key (cloud auth-key API).
    txn      : transaction byte echoed from the handshake (0x01 in practice).

    Returns the 12 bytes to place after `0x43 txn` in the proof frame.
    """
    if len(nonce12) != 12:
        raise ValueError("nonce must be exactly 12 bytes")
    if len(auth_key) != 16:
        raise ValueError("auth_key must be exactly 16 bytes")
    if not 0 <= txn <= 0xFF:
        raise ValueError("txn must be a single byte (0..255)")
    block = _PROOF_PREFIX + bytes([txn]) + nonce12 + b"\x00"  # 16 bytes
    assert len(block) == 16
    ct = AES.new(auth_key, AES.MODE_ECB).encrypt(block)
    return ct[:12]


def build_auth_start_frame(txn: int = 0x01) -> bytes:
    """Logical 16-byte frame that asks the device for a nonce (cmd 0x42).
    _request(0x42, txn): [0x42, txn, 0*14]. Transport-encrypt before sending."""
    return bytes([0x42, txn]) + b"\x00" * 14


def build_auth_proof_frame(nonce12: bytes, auth_key: bytes, txn: int = 0x01) -> bytes:
    """Logical 16-byte proof frame (cmd 0x43): [0x43, txn, resp(12), 0, 0].
    Transport-encrypt before sending."""
    resp = respond(nonce12, auth_key, txn)
    return bytes([0x43, txn]) + resp + b"\x00" * 2


def self_test() -> bool:
    got = respond(SAMPLE_NONCE, SAMPLE_AUTH_KEY, SAMPLE_TXN)
    ok = got == SAMPLE_RESPONSE
    print(f"respond() = {got.hex()}")
    print(f"expected  = {SAMPLE_RESPONSE.hex()}")
    print("self_test:", "PASS ✓" if ok else "FAIL ✗")
    return ok


if __name__ == "__main__":
    import sys
    sys.exit(0 if self_test() else 1)
