"""Existing authentication implementation. Credentials supplied by caller.

Offline P0 validates receive integrity only; no device-derived self-test data.
"""
from __future__ import annotations

from Crypto.Cipher import AES

WALKIZ_TRANSPORT_KEY = b"Walkiz52832iLock"

_PROOF_PREFIX = bytes([0xA1, 0x01])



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
