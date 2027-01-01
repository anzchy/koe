# Ticket 95 · Wi-Fi 限定网卡与连接检查：验证摘要

## 结论

本机整套检查在 `49bf329` 上全部通过。之后只改了一个测试的等待方式（`9657c2d`）和本文档，并重跑了 Wi-Fi 测试和后 7 项失败对照。没有用真卡、真实 Wi-Fi 或 VPN 测过。

| 项目 | 结果 |
|---|---|
| KoeKit 全部测试 | 400 + 313 个通过 |
| Wi-Fi 测试连续 10 轮 | 每轮都通过 |
| iOS 共享编译 | 通过 |
| KoeApp、KoeCLI、Python 测试 | 124、15、690 个通过 |
| KoeProbe | 能编译；测试没有在本机运行，由目标 CI 运行 |
| 失败对照 | 16 项，全部按预期失败 |
| 环境 | macOS 27.0.1、Swift 6.4.4。目标 macOS 26 CI 尚未运行 |

## 只走 Wi-Fi

连接要求使用 Wi-Fi 网卡。连上后再核对实际路径，不在 Wi-Fi 上就立即关闭，不发送内容。

| 情况 | 依据 | 状态 |
|---|---|---|
| 有线 | Network 头文件：设置所需网卡类型后，连接必须使用该类型 | 有官方依据，真机待验 |
| 普通 VPN | 虚拟网络属于 [`other` 类型](https://developer.apple.com/documentation/network/nwinterface/interfacetype/other)，不是 Wi-Fi | 由文档推出，待验 |
| 强制路由的 VPN | [`enforceRoutes`](https://developer.apple.com/documentation/networkextension/nevpnprotocol/enforceroutes) 会覆盖 App 指定的网卡 | 参数本身拦不住；连上后的核对能否发现，待验 |
| 接管全部流量的 VPN | [`includeAllNetworks`](https://developer.apple.com/documentation/networkextension/nevpnprotocol/includeallnetworks) 让大部分流量走隧道；macOS 默认不排除本地网络 | 对指定了网卡的连接如何处理，文档没有说明，待验 |

所以目前不能承诺“任何 VPN 下都只走 Wi-Fi”。

## 失败原因的判断

| 报告 | 依据 | 何时报告 |
|---|---|---|
| 被拒 | 系统返回 `ECONNREFUSED` | 立即 |
| 本地网络权限被拒 | 路径不可用，原因是 `localNetworkDenied` | 到时限 |
| 没有 Wi-Fi | 原因是 `wifiDenied`；或没有给出原因，且路径上没有 Wi-Fi 网卡；或连上后发现不在 Wi-Fi 上 | 前两种到时限，最后一种立即 |
| 超时 | 路径可用，但一直没有应答 | 到时限 |
| 已取消 | 调用方取消 | 关闭连接后 |
| 未知 | 其他情况 | 到时限，或系统宣告失败时 |

[TN3179](https://developer.apple.com/documentation/technotes/tn3179-understanding-local-network-privacy) 说明，用户还没回答提示时，系统可能已经拒绝这次操作；用户允许后，系统会自动重试。因此不能一看到拒绝就报错。到时限时，接口分不清“用户选了拒绝”和“提示还没回答”，两者都报“权限被拒”。

## 坏数据与好数据同时到达

首次实跑发现：同一次读取中，坏数据会让前面已经合格的内容一起作废，报告的原因因此取决于网络怎样切分数据。现在解码器逐段交出内容。规则是：

- 首个回复合格就算已确认对方是卡，后面再坏也不收回。
- 文件收完后再来的任何数据都报“多余数据”（`invalidTransfer`），不论它像不像卡的格式。

`badBytesAreJudgedTheSameHoweverTheyArrive` 用四种切分方式验证结果相同。

## 任务历史

数据库用 `CHECK` 限定了原因代码，旧库存不进新代码。“回复不符合协议”因此只在本次运行中报告，任务历史仍记 `invalidTransfer`，不改数据库结构。

## 待验

- 真卡：端口检查后立即断开对卡有无影响；首个回复能否触发确认。
- 真实的权限提示：允许、拒绝、不回答、等待中取消。从终端运行的程序自动获准，须用签名的 App 测。
- Wi-Fi 关闭、未加入网络、热点没有网关时，系统给出的路径和原因。
- 同时接有线网络，以及上表中的各类 VPN。
- iPhone 上的表现。
