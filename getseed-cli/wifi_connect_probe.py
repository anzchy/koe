#!/usr/bin/env python3
"""Issue #8：开热点后，让 Mac 对 GetSeed 逐个试候选 Wi-Fi 密码。

成功判据 = 加入后拿到网关网段 192.168.0.x 的 DHCP 地址（卡的 SoftAP 固定用它）。
不下载、不改卡：发送层仍只放行开/关热点与状态查询（继承 HotspotCard）。
试完无论成败都恢复原 Wi-Fi 网络，并经蓝牙关热点。
"""
import argparse
import asyncio
import sys

from wifi_hotspot_probe import HotspotCard, ON, run as _unused_run, turn_off

SSID = "GetSeed"
CARD_SUBNET = "192.168.0."
GENERIC = ["12345678", "123456789", "1234567890", "0123456789",
           "88888888", "00000000", "11111111", "66666666", "87654321",
           "1234567812345678", "abcdefgh", "getseed8", "GetSeed8888"]


def candidates(mac=None, sn=None, extra=()):
    """WPA2-PSK 长度须 8..63；按去重顺序返回。"""
    out = list(GENERIC)
    if sn:
        out += [sn, sn.lower(), sn.upper()]
    if mac:
        h = "".join(c for c in mac.lower() if c in "0123456789abcdef")
        if h:
            out += [h, h.upper(), (h[-8:] * 2)[:16], "GetSeed" + h[-6:]]
    out += list(extra)
    seen = []
    for pwd in out:
        if 8 <= len(pwd) <= 63 and pwd not in seen:
            seen.append(pwd)
    return seen


class RealNet:
    """macOS 网络操作；每个方法都是协程，便于测试替身。"""

    # TCP 连接工厂；测试用假网络会覆盖它。
    opener = staticmethod(asyncio.open_connection)

    async def _run(self, *args, timeout=12.0):
        proc = await asyncio.create_subprocess_exec(
            *args, stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.PIPE)
        try:
            out, err = await asyncio.wait_for(proc.communicate(), timeout)
        except asyncio.TimeoutError:
            proc.kill()
            return 124, "", "timeout"
        return proc.returncode, out.decode("utf-8", "replace"), err.decode("utf-8", "replace")

    async def wifi_interface(self):
        _, out, _ = await self._run("networksetup", "-listallhardwareports")
        want = None
        for line in out.splitlines():
            line = line.strip()
            if line.startswith("Hardware Port:"):
                want = "Wi-Fi" in line
            elif line.startswith("Device:") and want:
                return line.split(":", 1)[1].strip()
        return "en0"

    async def current_ssid(self, iface):
        _, out, _ = await self._run("networksetup", "-getairportnetwork", iface)
        if ":" in out and "not associated" not in out.lower():
            return out.split(":", 1)[1].strip()
        return None

    async def join(self, iface, ssid, pwd):
        return await self._run("networksetup", "-setairportnetwork", iface, ssid, pwd)

    async def client_ip(self, iface):
        _, out, _ = await self._run("ipconfig", "getifaddr", iface)
        return out.strip() or None


async def try_passwords(net, iface, pwds, subnet=CARD_SUBNET, settle=4.0,
                        attempts=6, say=print):
    """逐个加入并验证；命中返回密码，否则 None。只读 IP，不发网卡密码到日志。"""
    for i, pwd in enumerate(pwds, 1):
        say(f"[{i}/{len(pwds)}] 尝试密码（{len(pwd)} 位）……")
        code, out, err = await net.join(iface, SSID, pwd)
        if code != 0:
            say(f"    拒绝：{(err or out).strip()[:80] or '加入失败'}")
            continue
        for _ in range(attempts):
            await asyncio.sleep(settle / attempts)
            ip = await net.client_ip(iface)
            if ip and ip.startswith(subnet):
                say(f"    ✓ 命中！已获 {ip}")
                return pwd
        say(f"    加入了但没拿到 {subnet}x 地址，判为错误密码")
    return None


async def run(card, net, pwds, *, open_timeout=30.0, say=print):
    """返回命中的密码（字符串）或 None。"""
    iface = await net.wifi_interface()
    origin = await net.current_ssid(iface)
    say(f"[网络] Wi-Fi 接口 {iface}，当前网络 {origin or '未连接'}")
    await card.connect()
    found = None
    try:
        say("[热点] 正在打开，约 8 秒……")
        if await card.hotspot(ON, open_timeout) != ON:
            say("[热点] 打开失败，放弃")
            return None
        say(f"[热点] 已打开，开始试 {len(pwds)} 个候选密码")
        await asyncio.sleep(3.0)
        found = await try_passwords(net, iface, pwds, say=say)
    finally:
        if origin:
            say(f"[网络] 恢复到 {origin}")
            await net.join(iface, origin, "")  # 已知网络，密码在钥匙串里
        await turn_off(card, say)
        await card.close()
    return found


def main():
    ap = argparse.ArgumentParser(description="开热点并对 GetSeed 试候选 Wi-Fi 密码")
    ap.add_argument("--addr", help="录音卡蓝牙地址，附近多卡时必填")
    ap.add_argument("--mac", help="卡 MAC，用于生成候选（广播可得，非机密）")
    ap.add_argument("--sn", help="卡 SN，用于生成候选")
    ap.add_argument("--extra-file", help="每行一个额外候选密码的文件路径")
    args = ap.parse_args()
    extra = []
    if args.extra_file:
        extra = [l.strip() for l in open(args.extra_file, encoding="utf-8") if l.strip()]
    pwds = candidates(args.mac, args.sn, extra)
    if not pwds:
        print("[错误] 没有有效候选密码（需 8..63 位）", file=sys.stderr)
        return 2
    try:
        found = asyncio.run(run(HotspotCard(addr=args.addr), RealNet(), pwds))
    except KeyboardInterrupt:
        print("[中止] Ctrl-C", file=sys.stderr)
        return 130
    except Exception as exc:
        print(f"[错误] {exc}", file=sys.stderr)
        return 1
    if found:
        print(f"\n命中密码：{found}")
        print("下一步：我用它让 Mac 连 GetSeed 下载一条测试录音并与蓝牙副本比对。")
        return 0
    print("\n候选都没命中。建议转反编译 APK 这条路。", file=sys.stderr)
    return 1


if __name__ == "__main__":
    raise SystemExit(main())
