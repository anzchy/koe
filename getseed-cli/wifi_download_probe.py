#!/usr/bin/env python3
"""Issue #8：同一次会话内用 BLE 和 Wi-Fi 下载同一条录音，比对 SHA-256。

- BLE 侧复用 getseed.Card.download（只读；基类发送层已拦 0x0041/0x0044）。
- Wi-Fi 侧：开热点 → Mac 连 GetSeed → 裸 TCP 取文件（§7.2 帧协议）→ 关热点、恢复网络。
- 不对时、不删除、不清空。两副本长度+SHA-256 一致且均解码为合法 Ogg 才算通过。
"""
import argparse
import asyncio
import hashlib
import struct
import sys
import time

from getseed import Card, ogg_duration
from validation import ValidationError, validate_ogg
from wifi_hotspot_probe import C_HOTSPOT, ON, OFF, turn_off
from wifi_connect_probe import RealNet, SSID, CARD_SUBNET

HOST, PORT = "192.168.0.1", 8080
MAGIC = b"\xfc\xfc\xfc\xfc"
T_REQUEST, T_SIZE, T_DATA, T_DONE = 1, 2, 3, 5
PASSWORD = "12345678"  # §7.1 固定默认值；仅本地测试用


def build_request(name, offset=0):
    body = name.encode()
    return MAGIC + struct.pack("<III", T_REQUEST, len(body), offset) + body


async def receive(reader, max_bytes=512 * 1024 * 1024):
    """按 §7.2 解帧：size → data×N → done。返回 (声明大小, 数据)。"""
    size, data = None, bytearray()
    while True:
        head = await reader.readexactly(16)
        if head[:4] != MAGIC:
            raise ValidationError("Wi-Fi 帧魔数错误")
        typ, ln, _arg = struct.unpack_from("<III", head, 4)
        if ln > max_bytes or len(data) + ln > max_bytes:
            raise ValidationError("Wi-Fi 帧超出上限")
        body = await reader.readexactly(ln) if ln else b""
        if typ == T_SIZE:
            size = struct.unpack("<I", body)[0]
        elif typ == T_DATA:
            data += body
        elif typ == T_DONE:
            return size, bytes(data)
        else:
            raise ValidationError(f"Wi-Fi 未知帧类型 {typ}")


async def download_over_wifi(name, offset=0, opener=asyncio.open_connection,
                             host=HOST, port=PORT, timeout=60.0):
    reader, writer = await asyncio.wait_for(opener(host, port), 10.0)
    try:
        writer.write(build_request(name, offset))
        await writer.drain()
        size, data = await asyncio.wait_for(receive(reader), timeout)
    finally:
        writer.close()
        try:
            await writer.wait_closed()
        except Exception:
            pass
    if size is not None and offset == 0 and size != len(data):
        raise ValidationError(f"Wi-Fi 大小不符：声明 {size}，收到 {len(data)}")
    return data


class DownloadCard(Card):
    """基类（放行列表/下载/开热点，拦删除/清空）+ 开/关热点轮询。"""

    async def hotspot(self, state, timeout):
        start = len(self.frames)
        await self.send(C_HOTSPOT, state)
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            if self.protocol_error:
                raise ValidationError(self.protocol_error)
            for cmd, body in self.frames[start:]:
                if cmd == C_HOTSPOT:
                    return body
            await asyncio.sleep(0.05)
        return None


def sha(b):
    return hashlib.sha256(b).hexdigest()


async def run(card, net, *, name=None, expected_count=None, ble_compare=True,
              open_timeout=30.0, settle=3.0, dhcp_poll=0.6, say=print):
    """返回结果字典。不改卡；失败安全停。"""
    iface = await net.wifi_interface()
    origin = await net.current_ssid(iface)
    say(f"[网络] 接口 {iface}，当前 {origin or '未连接'}")
    await card.connect()
    result = {"ok": False}
    try:
        files = await card.get_list(expected_count=expected_count)
        names = [f['name'] for f in files]
        if name is None:
            if len(names) != 1:
                raise ValidationError(f"卡上有 {len(names)} 条，请用 --name 指定：{names}")
            name = names[0]
        elif name not in names:
            raise ValidationError(f"卡上没有 {name}；现有：{names}")
        size = next(f['size'] for f in files if f['name'] == name)
        say(f"[目标] {name}（清单声明 {size} 字节）")

        ble_bytes = None
        if ble_compare:
            say("[BLE] 下载中（~25 KB/s）……")
            t0 = time.monotonic()
            ble_bytes = await card.download(name, expected_size=size)
            dt = time.monotonic() - t0
            validate_ogg(ble_bytes)
            say(f"[BLE] 完成 {len(ble_bytes)} 字节，{dt:.1f}s，{len(ble_bytes)/dt/1000:.1f} KB/s")

        say("[热点] 打开中（~8s）……")
        if await card.hotspot(ON, open_timeout) != ON:
            raise ValidationError("热点未能打开")
        wifi_bytes = None
        try:
            await asyncio.sleep(settle)
            say(f"[Wi-Fi] 连接 {SSID} 并取 DHCP 地址……")
            code, out, err = await net.join(iface, SSID, PASSWORD)
            if code != 0:
                raise ValidationError(f"加入 {SSID} 失败：{(err or out).strip()[:80]}")
            ip = None
            for _ in range(10):
                await asyncio.sleep(dhcp_poll)
                ip = await net.client_ip(iface)
                if ip and ip.startswith(CARD_SUBNET):
                    break
            if not ip or not ip.startswith(CARD_SUBNET):
                raise ValidationError(f"未取得 {CARD_SUBNET}x 地址（当前 {ip}）")
            say(f"[Wi-Fi] 已连，地址 {ip}；TCP 下载 {name}……")
            t0 = time.monotonic()
            wifi_bytes = await download_over_wifi(name, offset=0, opener=net.opener)
            dt = time.monotonic() - t0
            validate_ogg(wifi_bytes)
            say(f"[Wi-Fi] 完成 {len(wifi_bytes)} 字节，{dt:.1f}s，{len(wifi_bytes)/dt/1000:.1f} KB/s")
        finally:
            if origin:
                say(f"[网络] 恢复到 {origin}")
                await net.join(iface, origin, "")
            await turn_off(card, say)
    finally:
        await card.close()

    result.update(name=name, declared_size=size,
                  wifi_size=len(wifi_bytes) if wifi_bytes else None,
                  wifi_sha256=sha(wifi_bytes) if wifi_bytes else None,
                  wifi_duration_s=round(ogg_duration(wifi_bytes), 2) if wifi_bytes else None)
    if ble_bytes is not None and wifi_bytes is not None:
        result["ble_size"] = len(ble_bytes)
        result["ble_sha256"] = sha(ble_bytes)
        result["match"] = (ble_bytes == wifi_bytes)
        result["ok"] = result["match"]
    else:
        result["ok"] = wifi_bytes is not None
    return result, (wifi_bytes, ble_bytes)


def main():
    ap = argparse.ArgumentParser(description="BLE 与 Wi-Fi 下载同一录音并比对 SHA-256")
    ap.add_argument("--addr", help="录音卡蓝牙地址，附近多卡时必填")
    ap.add_argument("--expected-count", type=int, required=True,
                    help="独立核对的卡上录音总数（安全必填）")
    ap.add_argument("--name", help="指定文件名；缺省时要求卡上恰有 1 条")
    ap.add_argument("--no-ble-compare", action="store_true",
                    help="跳过 BLE 对照下载（大录音用；仅校验 Wi-Fi 侧 Ogg）")
    ap.add_argument("--out", help="保存两副本的目录（私有，勿入库）")
    args = ap.parse_args()
    try:
        result, blobs = asyncio.run(run(
            DownloadCard(addr=args.addr), RealNet(),
            name=args.name, expected_count=args.expected_count,
            ble_compare=not args.no_ble_compare))
    except KeyboardInterrupt:
        print("[中止] Ctrl-C", file=sys.stderr)
        return 130
    except Exception as exc:
        print(f"[错误] {exc}", file=sys.stderr)
        return 1
    import json
    print(json.dumps(result, ensure_ascii=False, indent=2))
    if args.out:
        from pathlib import Path
        d = Path(args.out)
        d.mkdir(parents=True, exist_ok=True)
        wifi_bytes, ble_bytes = blobs
        if wifi_bytes:
            (d / f"{result['name']}.wifi").write_bytes(wifi_bytes)
        if ble_bytes:
            (d / f"{result['name']}.ble").write_bytes(ble_bytes)
        print(f"已保存到 {d}（私有，勿入库）", file=sys.stderr)
    if result["ok"] and result.get("match", True):
        print("\n✅ Wi-Fi 下载成功" + ("，且与 BLE 副本逐字节一致" if "match" in result else "（未做 BLE 对照）"))
        return 0
    print("\n❌ 不一致或失败", file=sys.stderr)
    return 1


if __name__ == "__main__":
    raise SystemExit(main())
