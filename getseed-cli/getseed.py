#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
getseed.py — 得到 AI 录音卡（GetSeed / GSC10）电脑端直连工具 & 协议探针

这是一份独立的、从协议文档从零实现的 Python 客户端（未拷贝任何第三方代码）。
协议事实出处：Shawn-TKD/getseed-ble-protocol（MIT License, Copyright (c) 2026 Shawn-TKD），
该文档在固件 0.1.8 上实测验证。

⚠️ 重要：固件 0.2.5 起，官方开始引入"云端一机一码"认证，0.2.7 后明文拉取已失效。
   若你的卡是 0.2.x，明文命令可能被拒绝 —— 此时请用 `probe` 子命令把原始帧 dump 出来，
   用于分析 0.2.5 的新握手（下一步需要配合抓包）。

安全设计（刻意）：
  * 默认只读。不会主动删除或清空；本机读取是否影响卡上留存尚未实测。
  * 刻意【不实现】0x0041（清空已传输文件）—— 官方 App 一连上就发它，会永久删录音。
  * 0x0044（删除单个文件）仅在 `delete --yes` 时发送。

用法：
  python getseed.py scan                  扫描附近的 Get-* 卡片
  python getseed.py info                  连接并读设备信息（时间/MTU/存储/固件探测）
  python getseed.py list                  列出卡上录音
  python getseed.py pull <文件名>          下载一条录音（存成 .ogg）
  python getseed.py pull --all            下载全部
  python getseed.py probe                 ★诊断模式：连接后 dump 所有原始帧（分析 0.2.5 用）
  python getseed.py delete <文件名> --yes  删除一条（永久，谨慎）

选项：
  --addr ADDR    指定设备（系统 UUID / 名字 / Get-XXXXXX）
  --out DIR      下载保存目录（默认 ~/GetSeed）
  --timeout S    扫描超时秒（默认 15）
  --json         机器可读输出
"""
import argparse
import asyncio
import json
import os
import struct
import sys
import time
import zlib
from datetime import datetime

# Optional dependencies are loaded only when hardware/authentication is used.
BleakClient = BleakScanner = None

from validation import (ValidationError, iter_frames, Download, validate_ogg,
                        parse_list, validate_name)

# ---- GATT（UUID 后缀 57616c6b697a = ASCII "Walkiz"，BES 方案标识）----
SVC_CTL = "00009100-0000-1000-8000-57616c6b697a"   # 控制/文件通道（明文）
CH_WRITE = "00009101-0000-1000-8000-57616c6b697a"  # 写
CH_NOTIFY = "00009102-0000-1000-8000-57616c6b697a"  # 通知
SVC_DAT = "00009000-0000-1000-8000-57616c6b697a"   # 数据/AES 通道（0.2.5 认证握手走这里）
CH_DAT_W = "00009001-0000-1000-8000-57616c6b697a"  # 数据写
CH_DAT_N = "00009002-0000-1000-8000-57616c6b697a"  # 数据通知
NAME_PREFIX = "Get-"
COMPANY_ID = 0x544A   # 广播厂商 ID（小端 4A 54）

# ---- 固件 0.2.5+ 认证握手（动态挑战-应答，已破解并验证，见 原理说明.md §8.4）----
# 两层 AES-128-ECB：
#   传输层 = 固定 Walkiz 密钥，整体包住每个 16B 逻辑帧（写 9001 / 读 9002）；
#   应答层 = 本设备 auth_key（一机一码），对 A1 01 txn‖nonce‖00 加密取前 12B。
# 流程：→01 →02 →(42 01 取 nonce) →(43 01 <resp12> 00 00) ←c3 01 00 01 成功。
# Device credentials must be supplied explicitly in the local environment.
AUTH_TXN = 0x01


def _wlk_enc(block16: bytes) -> bytes:
    from Crypto.Cipher import AES
    from getseed_auth import WALKIZ_TRANSPORT_KEY
    return AES.new(WALKIZ_TRANSPORT_KEY, AES.MODE_ECB).encrypt(block16)


def _wlk_dec(block16: bytes) -> bytes:
    from Crypto.Cipher import AES
    from getseed_auth import WALKIZ_TRANSPORT_KEY
    return AES.new(WALKIZ_TRANSPORT_KEY, AES.MODE_ECB).decrypt(block16)

# ---- 控制通道命令码（cmd, u16 LE）----
C_PURGE = 0x0041      # ☠️ 清空已传输文件 —— 本工具刻意不发
C_STORAGE = 0x0042    # 存储信息
C_LIST = 0x0043       # 文件列表
C_DELETE = 0x0044     # 删除单个文件
C_DEV_TIME = 0x0046   # 设备当前时间
C_MTU_RPT = 0x0047    # MTU 上报
C_STATUS = 0x0050     # 状态查询
C_ONLINE = 0x0140     # 设备上线通知（设备→主机）
C_DOWNLOAD = 0x0145   # 请求下载
C_SYNC_TIME = 0x0146  # 时间同步
C_PROGRESS = 0x0150   # 传输进度
C_FILE_SIZE = 0x0245  # 文件大小（设备→主机）；文件不存在时 = 0
C_DATA = 0x0345       # 数据块（offset u32 LE + 数据；offset 是块的结束位置）
C_DONE = 0x0445       # 传输完成（设备→主机）
C_ERR = 0x0545        # 错误码；0x5A = 文件不存在

ERR_NOT_FOUND = 0x5A
MAGIC = b"\xfc\xfc\xfc\xfc"

CMD_NAMES = {
    C_PURGE: "PURGE", C_STORAGE: "STORAGE", C_LIST: "LIST", C_DELETE: "DELETE",
    C_DEV_TIME: "DEV_TIME", C_MTU_RPT: "MTU", C_STATUS: "STATUS", C_ONLINE: "ONLINE",
    C_DOWNLOAD: "DOWNLOAD", C_SYNC_TIME: "SYNC_TIME", C_PROGRESS: "PROGRESS",
    C_FILE_SIZE: "FILE_SIZE", C_DATA: "DATA", C_DONE: "DONE", C_ERR: "ERR",
}


# ---------- 帧编解码 ----------
def build_frame(cmd: int, body: bytes = b"") -> bytes:
    """FC FC FC FC | cmd(u16 LE) | len(u16 LE) | body | crc32(u32 LE, zlib, 算前面所有字节)"""
    head = MAGIC + struct.pack("<HH", cmd, len(body)) + body
    return head + struct.pack("<I", zlib.crc32(head) & 0xFFFFFFFF)


# ---------- 会话 ----------
class Card:
    def __init__(self, addr=None, verbose=True, dump=False, do_auth=True, auth_key=None):
        self.addr = addr
        self.verbose = verbose
        self.dump = dump
        self.do_auth = do_auth
        self.auth_key = auth_key
        self.data_resp = []       # 9002 上收到的原始密文响应
        self.data_plain = []      # 9002 解密后的明文帧
        self.authed = False
        self.client = None
        self.device = None
        self._rx = bytearray()
        self.frames = []          # (cmd, body) 全量，probe 用
        self.raw_notifications = []  # bytes 原始通知，probe 用
        # 解析出来的状态
        self.list_responses = []
        self.protocol_error = None
        self._list_started = False
        self.dev_time = None
        self.mtu = None
        self.storage_free_kb = None
        self.del_ack = None
        self.dl = None
        self.err = None

    def log(self, *a):
        if self.verbose:
            print(*a, file=sys.stderr, flush=True)

    async def connect(self, timeout=15.0, retries=3):
        global BleakClient, BleakScanner
        if self.do_auth:
            key = self.auth_key or os.environ.get("GETSEED_AUTH_KEY")
            if not key or len(key.strip()) != 32:
                raise ValidationError("Set GETSEED_AUTH_KEY explicitly (32 hex characters)")
            try:
                self.auth_key = bytes.fromhex(key.strip())
            except ValueError:
                raise ValidationError("Invalid local credential format") from None
            if len(self.auth_key) != 16:
                raise ValidationError("Invalid local credential format")
        from bleak import BleakClient, BleakScanner
        if self.addr:
            dev = await BleakScanner.find_device_by_address(self.addr, timeout=timeout)
            if not dev:
                dev = await self._find(lambda d, ad: _match(self.addr, d, ad), timeout)
        else:
            dev = await self._find(
                lambda d, ad: (d.name or ad.local_name or "").startswith(NAME_PREFIX), timeout)
        if not dev:
            raise RuntimeError("未找到卡片。请确认：卡已开机、白灯闪烁、且未被手机 App 占用连接。")
        self.device = dev
        self.log(f"[发现] {dev.name or '?'}  {dev.address}")
        last = None
        for i in range(retries):
            try:
                self.client = BleakClient(dev, timeout=40.0)
                await self.client.connect()
                break
            except Exception as e:  # noqa
                last = e
                self.log(f"[重试 {i + 1}/{retries}] {e}")
                await asyncio.sleep(2.0)
        else:
            raise RuntimeError(f"连接失败：{last}")
        self.log(f"[连接] 成功，MTU={self.client.mtu_size}")
        # 控制通道是否存在？（0.2.x 若改了服务结构，这里能第一时间暴露）
        svcs = self.client.services
        if svcs.get_characteristic(CH_NOTIFY) is None:
            names = [s.uuid for s in svcs]
            raise RuntimeError(
                "连上了，但找不到控制通道 notify 特征 9102。\n"
                "  这通常意味着固件改了 GATT 结构（0.2.x 可能如此）。\n"
                f"  实际服务列表：{names}")
        await self.client.start_notify(CH_NOTIFY, self._on_notify)
        # 订阅数据通道（认证响应走这里）；旧固件可能没有，忽略失败
        try:
            await self.client.start_notify(CH_DAT_N, self._on_data)
        except Exception as e:  # noqa
            self.log(f"[提示] 数据通道 9002 订阅失败（旧固件可能无需）：{e}")
        await asyncio.sleep(0.4)
        if self.do_auth:
            await self.authenticate()
        return self

    async def _send_logical(self, frame16: bytes):
        """把一个 16B 逻辑帧 Walkiz-ECB 加密后写数据通道 9001。"""
        if len(frame16) != 16:
            frame16 = (frame16 + b"\x00" * 16)[:16]
        await self.client.write_gatt_char(CH_DAT_W, _wlk_enc(frame16), response=False)

    async def _await_plain(self, opcode: int, timeout=3.0):
        """等 9002 上解密后首字节 == opcode 的明文帧。"""
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            for p in self.data_plain:
                if p and p[0] == opcode:
                    return p
            await asyncio.sleep(0.05)
        return None

    async def authenticate(self):
        """固件 0.2.5+ 动态挑战-应答：取 nonce → 用 auth_key 算应答 → 解锁控制通道。"""
        self.data_resp = []
        self.data_plain = []
        try:
            # 01/02：读设备信息 / SN（可选，主要用于确认链路；也让设备进入会话）
            await self._send_logical(bytes([0x01]) + b"\x00" * 15); await asyncio.sleep(0.2)
            await self._send_logical(bytes([0x02]) + b"\x00" * 15); await asyncio.sleep(0.2)
            # 42 txn：请求挑战 nonce
            await self._send_logical(bytes([0x42, AUTH_TXN]) + b"\x00" * 14)
            reply = await self._await_plain(0xC2)  # c2 01 00 <nonce12> 00
            if not reply:
                self.log("[认证] 未收到 nonce（c2）——可能旧固件免认证，或 auth_key 无关。")
                self.authed = False
                return False
            nonce = reply[3:15]
            self.log("[认证] 收到挑战")
            # 43 txn <resp12> 00 00：提交应答
            from getseed_auth import respond as auth_respond
            resp = auth_respond(nonce, self.auth_key, AUTH_TXN)
            await self._send_logical(bytes([0x43, AUTH_TXN]) + resp + b"\x00" * 2)
            ok = await self._await_plain(0xC3)  # c3 01 00 01 成功 / c3 01 07 失败
            if ok and len(ok) >= 4 and ok[2] == 0x00:
                self.authed = True
                self.log("[认证] 成功 ✓（c3 01 00 01）")
            else:
                self.authed = False
                self.log("[认证] 失败（检查本机配置）")
        except Exception as e:  # noqa
            self.log(f"[认证] 异常：{e}")
            self.authed = False
        return self.authed

    def _on_data(self, _c, data):
        v = bytes(data)
        self.data_resp.append(v)
        if len(v) == 16:
            try:
                p = _wlk_dec(v)
                self.data_plain.append(p)
                if self.dump:
                    self.log("  « authentication response (redacted)")
                return
            except Exception:
                pass
        if self.dump:
            self.log("  « authentication response (redacted)")

    async def _find(self, flt, timeout):
        try:
            return await BleakScanner.find_device_by_filter(flt, timeout=timeout)
        except Exception:
            return None

    async def close(self):
        if self.client:
            for ch in (CH_NOTIFY, CH_DAT_N):
                try:
                    await self.client.stop_notify(ch)
                except Exception:
                    pass
            try:
                await self.client.disconnect()
            except Exception:
                pass

    def _on_notify(self, _c, data):
        v = bytes(data)
        self.raw_notifications.append(v)
        if self.dump:
            self.log(f"  « notify {len(v):3d}B  {v.hex()}")
        self._rx.extend(v)
        try:
            for cmd, body in iter_frames(self._rx):
                self.frames.append((cmd, body))
                self._dispatch(cmd, body)
        except (ValidationError, UnicodeError) as exc:
            self.protocol_error = str(exc)

    def _dispatch(self, cmd, body):
        if self.dump:
            nm = CMD_NAMES.get(cmd, f"0x{cmd:04x}")
            self.log(f"    ↳ 帧 {nm:10s} len={len(body)} body={body[:48].hex()}")
        if cmd == C_LIST:
            self.list_responses.append(body.decode("utf-8", "strict"))
        elif cmd == C_DEV_TIME:
            self.dev_time = body.decode("utf-8", "replace")
        elif cmd in (C_MTU_RPT,) and len(body) >= 5:
            self.mtu = struct.unpack_from("<H", body, 3)[0]
        elif cmd == C_STORAGE and len(body) >= 8:
            self.storage_free_kb = struct.unpack_from("<I", body, 4)[0]
        elif cmd == C_DELETE:
            self.del_ack = body[:1]
        elif cmd in (C_FILE_SIZE, C_DATA, C_DONE, C_ERR):
            if cmd == C_ERR:
                self.err = body[:1] or b"unknown"
            if self.dl is not None:
                self.dl.feed(cmd, body)

    async def send(self, cmd, body=b""):
        if cmd in (C_PURGE, C_DELETE):
            raise ValidationError("Destructive commands disabled in P0 reference tool")
        await self.client.write_gatt_char(CH_WRITE, build_frame(cmd, body), response=False)

    # --- 操作 ---
    async def sync_time(self):
        ts = datetime.now().strftime("%Y%m%d%H%M%S").encode()
        await self.send(C_SYNC_TIME, ts)
        await asyncio.sleep(0.4)

    async def read_status(self):
        for cmd in (C_DEV_TIME, C_MTU_RPT, C_STORAGE):
            await self.send(cmd)
            await asyncio.sleep(0.5)

    def _check_protocol(self):
        if self.protocol_error:
            raise ValidationError(self.protocol_error)

    async def get_list(self, timeout=5.0, expected_count=None):
        # No known list terminator: collect the entire response window, then
        # require an independent count. Never label an unproven subset complete.
        self._check_protocol()
        if self._list_started:
            raise ValidationError("Reconnect before another list request (late response isolation)")
        self._list_started = True
        self.list_responses = []
        self.err = None
        await self.send(C_STATUS)
        await self.send(C_LIST, bytes.fromhex("0100000005000000"))
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            self._check_protocol()
            if self.err is not None:
                raise ValidationError("Device reported list error")
            await asyncio.sleep(min(0.01, max(0, deadline - time.monotonic())))
        self._check_protocol()
        if self.err is not None:
            raise ValidationError("Device reported list error")
        if self._rx:
            raise ValidationError("Truncated list frame")
        if not self.list_responses:
            raise TimeoutError("No list response; card emptiness is unknown")
        files = parse_list(";".join(self.list_responses))
        if expected_count is None or len(files) != expected_count:
            raise ValidationError("List completeness unverified; supply independent expected count")
        return files

    async def download(self, name, timeout_s=10.0, expected_size=None):
        validate_name(name)
        self._check_protocol()
        if self.dl is not None:
            raise ValidationError("Reconnect before another download (late data isolation)")
        self.dl = Download(expected_size=expected_size)
        self.err = None
        try:
            await self.send(C_DOWNLOAD, b"\x00\x00\x00\x00" + name.encode())
            last_progress = time.monotonic()
            received = 0
            while True:
                self._check_protocol()
                if self.dl.error:
                    raise ValidationError(self.dl.error)
                if self.dl.done:
                    if self._rx:
                        raise ValidationError("Truncated trailing frame")
                    return self.dl.finish()
                if self.dl.got > received:
                    received = self.dl.got
                    last_progress = time.monotonic()
                if time.monotonic() - last_progress >= timeout_s:
                    raise TimeoutError("Download stalled without new data")
                await asyncio.sleep(0.01)
        except BaseException:
            # Reuse after a failed/cancelled request could accept late old data.
            self.protocol_error = "Download ended unsuccessfully; reconnect required"
            raise

    async def delete(self, name, wait=3.0):
        self.del_ack = None
        await self.send(C_DELETE, name.encode())
        t0 = time.time()
        while self.del_ack is None and time.time() - t0 < wait:
            await asyncio.sleep(0.1)
        return self.del_ack == b"\x01"


def _match(key, d, ad):
    k = key.lower()
    return k in (d.address or "").lower() or k in (d.name or ad.local_name or "").lower()


def ogg_duration(raw: bytes) -> float:
    try:
        i, gp = 0, 0
        while i + 27 <= len(raw) and raw[i:i + 4] == b"OggS":
            gp = struct.unpack_from("<q", raw, i + 6)[0]
            nseg = raw[i + 26]
            blen = sum(raw[i + 27:i + 27 + nseg])
            i += 27 + nseg + blen
        return gp / 48000.0
    except Exception:
        return 0.0


# ---------- 子命令 ----------
async def cmd_scan(args):
    from bleak import BleakScanner
    print("扫描中…（%ds）" % args.timeout, file=sys.stderr)
    devs = await BleakScanner.discover(timeout=args.timeout, return_adv=True)
    rows = []
    for addr, (d, adv) in devs.items():
        nm = d.name or adv.local_name or ""
        mfg = adv.manufacturer_data or {}
        is_card = nm.startswith(NAME_PREFIX) or COMPANY_ID in mfg
        if is_card:
            rows.append({"addr": addr, "name": nm, "rssi": adv.rssi,
                         "mfg": {hex(k): v.hex() for k, v in mfg.items()}})
    if args.json:
        print(json.dumps(rows, ensure_ascii=False, indent=1))
    elif not rows:
        print("未发现 Get-* 卡片。确认卡已开机（白灯闪烁），且没有被手机 App 连着。")
    else:
        for r in rows:
            print(f"  {r['addr']:40s} {r['name']:14s} rssi={r['rssi']}  mfg={r['mfg']}")
    return 0


async def cmd_info(args):
    c = await Card(args.addr, dump=args.json is False).connect(timeout=args.timeout)
    try:
        await c.sync_time()
        await c.read_status()
        files = await c.get_list(expected_count=args.expected_count)
        out = {
            "addr": c.device.address, "name": c.device.name,
            "client_mtu": c.client.mtu_size, "device_mtu": c.mtu,
            "device_time": c.dev_time,
            "free_gib": round(c.storage_free_kb / 1024 / 1024, 2) if c.storage_free_kb else None,
            "free_gb": round(c.storage_free_kb * 1024 / 1e9, 2) if c.storage_free_kb else None,
            "files": len(files),
            "control_channel_ok": True,
        }
        if args.json:
            print(json.dumps(out, ensure_ascii=False, indent=1))
        else:
            print("设备        :", out["name"], out["addr"])
            print("客户端 MTU  :", out["client_mtu"])
            print("设备上报MTU :", out["device_mtu"] or "(未回应)")
            print("设备时间    :", out["device_time"] or "(未回应 —— 0.2.x 可能拒绝明文命令)")
            print("可用空间    :", f"{out['free_gib']} GiB ({out['free_gb']} GB)" if out["free_gib"] else "(未回应)")
            print("录音数      :", out["files"])
            if not c.dev_time and not c.storage_free_kb:
                print("\n⚠️ 控制通道连上了，但设备对明文命令【没有任何回应】。")
                print("   这与固件 0.2.5+ 引入认证的描述吻合。请跑 `probe` 看原始帧，并考虑抓包分析新握手。")
        return 0
    finally:
        await c.close()


async def cmd_list(args):
    c = await Card(args.addr).connect(timeout=args.timeout)
    try:
        await c.sync_time()
        files = await c.get_list(expected_count=args.expected_count)
        if args.json:
            print(json.dumps(files, ensure_ascii=False, indent=1))
        elif not files:
            print("列表为空。注意：空列表在明文协议里是正常状态；0.2.x 下也可能是认证未通过。")
        else:
            for f in files:
                print(f"  {f['name']:34s} {f['time']}  {f['size']:>9d} B")
        return 0
    finally:
        await c.close()


async def cmd_probe(args):
    """诊断：连接后把官方 App 的开场序列走一遍，dump 全部原始帧，用于分析 0.2.5 新握手。"""
    c = await Card(args.addr, dump=True).connect(timeout=args.timeout)
    try:
        print("== 已连接，开始按明文协议逐条试探，观察设备回应 ==", file=sys.stderr)
        for cmd, note in [
            (C_STATUS, "状态查询 0x0050"),
            (C_SYNC_TIME, "时间同步 0x0146"),
            (C_DEV_TIME, "设备时间 0x0046"),
            (C_MTU_RPT, "MTU 0x0047"),
            (C_STORAGE, "存储 0x0042"),
        ]:
            body = datetime.now().strftime("%Y%m%d%H%M%S").encode() if cmd == C_SYNC_TIME else b""
            print(f"\n→ {note}", file=sys.stderr)
            await c.send(cmd, body)
            await asyncio.sleep(1.0)
        print("\n→ 文件列表 0x0043", file=sys.stderr)
        await c.send(C_LIST, bytes.fromhex("0100000005000000"))
        await asyncio.sleep(2.0)
        print("\n== 汇总：共收到 %d 个通知 / %d 个解析帧 ==" % (
            len(c.raw_notifications), len(c.frames)), file=sys.stderr)
        if args.json:
            print(json.dumps({
                "notifications": [n.hex() for n in c.raw_notifications],
                "frames": [{"cmd": hex(cmd), "name": CMD_NAMES.get(cmd, "?"),
                            "body": b.hex()} for cmd, b in c.frames],
                "any_response": bool(c.raw_notifications),
            }, ensure_ascii=False, indent=1))
        elif not c.raw_notifications:
            print("\n设备对所有明文命令零回应 ⇒ 0.2.5 很可能已启用认证，明文通道被静默忽略。",
                  file=sys.stderr)
        return 0
    finally:
        await c.close()


async def cmd_pull(args):
    out = os.path.expanduser(args.out)
    os.makedirs(out, exist_ok=True)
    c = await Card(args.addr).connect(timeout=args.timeout)
    try:
        await c.sync_time()
        files = await c.get_list(expected_count=args.expected_count)
        if args.all:
            targets = files
        elif args.name:
            targets = [f for f in files if f["name"] == args.name] or [
                {"name": args.name, "size": 0, "time": "?"}]
        else:
            print("请指定文件名，或用 --all", file=sys.stderr)
            return 2
        if not targets:
            print("没有可下载的文件。", file=sys.stderr)
            return 0
        print("[下载] 不主动删除；读取是否影响卡上留存尚待验证。", file=sys.stderr)
        results = []
        for target_index, f in enumerate(targets):
            if target_index:
                await c.close()
                c = await Card(args.addr).connect(timeout=args.timeout)
            print(f"[下载] {f['name']} ({f['size']} B)", file=sys.stderr)
            raw = await c.download(f["name"], expected_size=f["size"] or None)
            import uuid
            fp = os.path.join(out, str(uuid.uuid4()) + ".ogg")
            part = fp + ".part"
            try:
                with open(part, "xb") as fh:
                    fh.write(raw)
                    fh.flush()
                    os.fsync(fh.fileno())
                os.replace(part, fp)
            finally:
                if os.path.exists(part):
                    os.unlink(part)
            ok = raw[:4] == b"OggS"
            dur = ogg_duration(raw)
            print(f"  → {fp}  {len(raw)}B  {dur:.1f}s  Ogg={ok}", file=sys.stderr)
            results.append({"name": f["name"], "path": fp, "bytes": len(raw),
                            "ogg": ok, "duration": round(dur, 2)})
        if args.json:
            print(json.dumps(results, ensure_ascii=False, indent=1))
        return 0
    finally:
        await c.close()


async def cmd_delete(args):
    if not args.yes:
        print("⚠️ 删除不可恢复。确认请加 --yes", file=sys.stderr)
        return 2
    if not args.name:
        print("请指定要删除的文件名", file=sys.stderr)
        return 2
    c = await Card(args.addr).connect(timeout=args.timeout)
    try:
        ok = await c.delete(args.name)
        print(("✓ 已删除 " if ok else "✗ 删除失败 ") + args.name, file=sys.stderr)
        return 0 if ok else 1
    finally:
        await c.close()


def main():
    ap = argparse.ArgumentParser(
        description="得到 AI 录音卡（GetSeed）直连工具 / 协议探针",
        formatter_class=argparse.RawDescriptionHelpFormatter, epilog=__doc__)
    ap.add_argument("command", choices=["scan", "info", "list", "pull", "probe", "delete"])
    ap.add_argument("name", nargs="?", help="pull/delete 的文件名")
    ap.add_argument("--addr", default=None, help="系统 UUID / 名字 / Get-XXXXXX")
    ap.add_argument("--out", default="~/GetSeed")
    ap.add_argument("--all", action="store_true")
    ap.add_argument("--yes", action="store_true")
    ap.add_argument("--timeout", type=float, default=15.0)
    ap.add_argument("--json", action="store_true")
    ap.add_argument("--expected-count", type=int, help="独立核对的卡上录音数（列表完整性门禁）")
    args = ap.parse_args()
    fn = {"scan": cmd_scan, "info": cmd_info, "list": cmd_list,
          "pull": cmd_pull, "probe": cmd_probe, "delete": cmd_delete}[args.command]
    try:
        sys.exit(asyncio.run(fn(args)))
    except KeyboardInterrupt:
        sys.exit(0)
    except Exception as e:  # noqa
        print(f"错误：{e}", file=sys.stderr)
        sys.exit(1)


if __name__ == "__main__":
    main()
