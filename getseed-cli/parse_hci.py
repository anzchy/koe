#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
parse_hci.py — 从 iOS sysdiagnose 里的蓝牙 HCI 抓包中提取 GetSeed 的 ATT 流量。

支持两种容器格式：
  * btsnoop（文件头 'btsnoop\\0'）—— iOS 常见
  * PacketLogger .pklg（无魔数，记录 = u32 BE 长度 + 时间戳 + 类型字节 + HCI 包）

只解 ACL → L2CAP(CID=0x0004, ATT) 层，输出：
  - Write Request/Command (0x12/0x52)：App → 卡 写了什么（含控制通道 fcfcfcfc 帧、9000 AES 块）
  - Handle Value Notification (0x1b)：卡 → App 回了什么

用法：
  python parse_hci.py <抓包文件>              人读
  python parse_hci.py <抓包文件> --json       机读
  python parse_hci.py <抓包文件> --all         不只 GetSeed，打印所有 ATT
"""
import argparse
import json
import struct
import sys
import zlib

ATT_OPS = {
    0x01: "ERROR_RSP", 0x02: "MTU_REQ", 0x03: "MTU_RSP",
    0x0a: "READ_REQ", 0x0b: "READ_RSP",
    0x12: "WRITE_REQ", 0x13: "WRITE_RSP", 0x52: "WRITE_CMD",
    0x1b: "NOTIFY", 0x1d: "INDICATE", 0x1e: "CONFIRM",
}
MAGIC = b"\xfc\xfc\xfc\xfc"
CMD_NAMES = {
    0x0041: "PURGE", 0x0042: "STORAGE", 0x0043: "LIST", 0x0044: "DELETE",
    0x0046: "DEV_TIME", 0x0047: "MTU", 0x0050: "STATUS", 0x0140: "ONLINE",
    0x0145: "DOWNLOAD", 0x0146: "SYNC_TIME", 0x0150: "PROGRESS",
    0x0245: "FILE_SIZE", 0x0345: "DATA", 0x0445: "DONE", 0x0545: "ERR",
}


def decode_ctrl_frames(payload: bytes):
    """把控制通道 value 里的 fcfcfcfc 帧拆出来（可能一条里多帧）。"""
    out = []
    i = 0
    while True:
        j = payload.find(MAGIC, i)
        if j < 0 or len(payload) - j < 8:
            break
        cmd, ln = struct.unpack_from("<HH", payload, j + 4)
        body = payload[j + 8:j + 8 + ln]
        crc_ok = None
        if len(payload) - j >= 8 + ln + 4:
            got = struct.unpack_from("<I", payload, j + 8 + ln)[0]
            crc_ok = (got == zlib.crc32(payload[j:j + 8 + ln]) & 0xFFFFFFFF)
        out.append({"cmd": cmd, "name": CMD_NAMES.get(cmd, f"0x{cmd:04x}"),
                    "body": body.hex(), "crc_ok": crc_ok})
        i = j + 8 + ln + (4 if crc_ok is not None else 0)
    return out


# ---------- 容器解析：产出 (direction, acl_payload) ----------
def iter_acl_btsnoop(data: bytes):
    # btsnoop: 16B header. record: olen(4) ilen(4) flags(4) drops(4) ts(8) payload
    off = 16
    n = len(data)
    while off + 24 <= n:
        olen, ilen, flags = struct.unpack_from(">III", data, off)
        off += 24
        if off + ilen > n:
            break
        pkt = data[off:off + ilen]
        off += ilen
        # btsnoop for HCI: datalink in header byte8..; here assume H4 (first byte = pkt type)
        direction = "RX" if (flags & 0x01) else "TX"   # bit0: 1=received
        if pkt and pkt[0] == 0x02:  # H4 ACL
            yield direction, pkt[1:]
        elif len(pkt) >= 1 and (flags & 0x02) == 0:
            # some btsnoop use no H4 type byte; try treat whole as ACL
            yield direction, pkt


def iter_acl_pklg(data: bytes):
    # PacketLogger: record = len(4 BE) | ts_s(4 BE) ts_us(4 BE) | type(1) | payload
    off = 0
    n = len(data)
    while off + 13 <= n:
        ln = struct.unpack_from("<I", data, off)[0]   # PacketLogger: 长度为小端
        if ln < 9 or off + 4 + ln > n:
            break
        typ = data[off + 12]
        payload = data[off + 13:off + 4 + ln]
        off += 4 + ln
        # types: 0x02 sent ACL, 0x03 recv ACL
        if typ == 0x02:
            yield "TX", payload
        elif typ == 0x03:
            yield "RX", payload


def iter_att(acl_iter):
    """ACL → L2CAP → ATT。处理 L2CAP 分片的首包即可（ATT PDU 一般单包）。"""
    for direction, acl in acl_iter:
        if len(acl) < 8:
            continue
        # ACL: handle+flags(2), aclLen(2), then L2CAP: l2len(2), cid(2), payload
        l2len, cid = struct.unpack_from("<HH", acl, 4)
        if cid != 0x0004:   # ATT fixed CID
            continue
        att = acl[8:8 + l2len]
        if not att:
            continue
        yield direction, att[0], att[1:]


# ---------- 主流程 ----------
def load(path):
    data = open(path, "rb").read()
    if data[:8] == b"btsnoop\x00":
        return "btsnoop", iter_acl_btsnoop(data)
    return "pklg", iter_acl_pklg(data)


def run(path, show_all=False, as_json=False):
    fmt, acl = load(path)
    events = []
    handle_hint = {}  # handle -> last seen, to correlate
    for direction, op, body in iter_att(acl):
        name = ATT_OPS.get(op, f"0x{op:02x}")
        rec = {"dir": direction, "op": name}
        if op in (0x12, 0x52) and len(body) >= 2:  # write req/cmd: handle(2) + value
            h = struct.unpack_from("<H", body, 0)[0]
            val = body[2:]
            rec["handle"] = f"0x{h:04x}"
            rec["value"] = val.hex()
            if MAGIC in val:
                rec["ctrl_frames"] = decode_ctrl_frames(val)
        elif op == 0x1b and len(body) >= 2:  # notify: handle(2) + value
            h = struct.unpack_from("<H", body, 0)[0]
            val = body[2:]
            rec["handle"] = f"0x{h:04x}"
            rec["value"] = val.hex()
            if MAGIC in val:
                rec["ctrl_frames"] = decode_ctrl_frames(val)
        elif op in (0x02, 0x03):
            rec["mtu"] = struct.unpack_from("<H", body, 0)[0] if len(body) >= 2 else None
        else:
            rec["raw"] = body.hex()
        # 过滤：默认只看带 fcfcfcfc 帧 或 有 value 的写/通知（GetSeed 通道）
        interesting = ("ctrl_frames" in rec) or (rec.get("value") and op in (0x12, 0x52, 0x1b))
        if show_all or interesting:
            events.append(rec)

    if as_json:
        print(json.dumps({"format": fmt, "count": len(events), "events": events},
                         ensure_ascii=False, indent=1))
        return
    print(f"# 容器格式: {fmt}   提取事件: {len(events)}\n")
    for e in events:
        line = f"[{e['dir']}] {e['op']:10s} h={e.get('handle','?')} "
        if "ctrl_frames" in e:
            for f in e["ctrl_frames"]:
                crc = "" if f["crc_ok"] is None else ("✓" if f["crc_ok"] else "✗CRC")
                line += f"\n     帧 {f['name']:10s} body={f['body']} {crc}"
        elif "value" in e:
            line += f"val={e['value']}"
        elif "mtu" in e:
            line += f"MTU={e['mtu']}"
        print(line)


def main():
    ap = argparse.ArgumentParser(description="解析 iOS HCI 抓包里的 GetSeed ATT 流量")
    ap.add_argument("file")
    ap.add_argument("--json", action="store_true")
    ap.add_argument("--all", action="store_true", help="打印所有 ATT，不只 GetSeed")
    args = ap.parse_args()
    run(args.file, show_all=args.all, as_json=args.json)


if __name__ == "__main__":
    main()
