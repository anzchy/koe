#!/usr/bin/env python3
"""Issue #8 探针：认证 → 开热点 → 等待 → 关热点。不对时、不列表、不下载、不删除。

0x0140 的 body 01/00 = 开/关热点，来自固件 0.2.5 与官方 App 的蓝牙抓包。
卡用同一命令码回复：开成功回 01，关成功回 00。

用法（GETSEED_AUTH_KEY 须已在环境变量中）：
  python getseed-cli/wifi_hotspot_probe.py [--addr 地址] [--hold 60]
"""
import argparse
import asyncio
import sys
import time

from getseed import Card
from validation import ValidationError

C_STATUS = 0x0050
C_HOTSPOT = 0x0140
ON, OFF = b"\x01", b"\x00"
ALLOWED = {(C_STATUS, b""), (C_HOTSPOT, ON), (C_HOTSPOT, OFF)}


class HotspotCard(Card):
    """发送层白名单：命令码和 body 都必须完全匹配，其余一律在写入前拒绝。"""

    async def send(self, cmd, body=b""):
        if (cmd, bytes(body)) not in ALLOWED:
            raise ValidationError(f"Command 0x{cmd:04x} not allowed in hotspot probe")
        await super().send(cmd, body)

    async def hotspot(self, state, timeout):
        """发送开/关命令，返回卡的回复 body；超时返回 None。只认发送之后的回复。"""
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


async def turn_off(card, say, timeout=10.0, attempts=2):
    for _ in range(attempts):
        try:
            if await card.hotspot(OFF, timeout) == OFF:
                say("[热点] 已关闭，卡已确认")
                return True
        except Exception as exc:  # 关闭是收尾动作，失败也要继续重试并断开
            say(f"[热点] 关闭命令失败：{exc}")
    say("[警告] 卡没有确认关闭热点。请看 Wi-Fi 菜单，热点若仍在，请重启录音卡。")
    return False


async def run(card, hold, say=print, open_timeout=30.0, close_timeout=10.0):
    """返回 True 表示热点成功打开且确认关闭。"""
    await card.connect()
    opened = closed = False
    try:
        say("[热点] 正在打开，通常需要约 8 秒……")
        began = time.monotonic()
        try:
            reply = await card.hotspot(ON, open_timeout)
            opened = reply == ON
            if opened:
                say(f"[热点] 已打开，用时 {time.monotonic() - began:.1f} 秒")
                say(f"现在打开 Mac 的 Wi-Fi 菜单：记下新热点的名称，以及有没有锁。先不要连接。"
                    f"（{hold:g} 秒后自动关闭，Ctrl-C 可提前关闭）")
                await asyncio.sleep(hold)
            else:
                say("[热点] 打开失败，卡的回复："
                    + ("超时无回复" if reply is None else reply.hex() or "空"))
        finally:
            closed = await turn_off(card, say, close_timeout)
    finally:
        await card.close()
    return opened and closed


def hold_seconds(text):
    value = float(text)
    if not 5 <= value <= 300:
        raise argparse.ArgumentTypeError("--hold 须在 5 到 300 秒之间")
    return value


def main():
    parser = argparse.ArgumentParser(description="短暂打开录音卡热点，查看名称和是否加密")
    parser.add_argument("--addr", help="录音卡的本机蓝牙地址；附近有多张卡时必填")
    parser.add_argument("--hold", type=hold_seconds, default=60.0, help="保持秒数，默认 60")
    args = parser.parse_args()
    try:
        return 0 if asyncio.run(run(HotspotCard(addr=args.addr), args.hold)) else 1
    except KeyboardInterrupt:
        print("[中止] 已按 Ctrl-C 退出", file=sys.stderr)
        return 130
    except Exception as exc:
        print(f"[错误] {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
