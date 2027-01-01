# Ticket 95 · Wi-Fi 限定网卡与连接检查：验证摘要

## 结论

代码和测试已写好，Swift 构建和测试待跑。执行源码：待填。

| 项目 | 结果 |
|---|---|
| KoeKit 构建与全部测试 | 待填 |
| 新增套件连续 10 轮 | 待填 |
| iOS 共享编译 | 待填 |
| KoeApp、KoeProbe、KoeCLI 回归 | 待填 |
| 失败对照 | 待填 |
| 目标 macOS 26 CI | 待填 |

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

## 任务历史

数据库用 `CHECK` 限定了原因代码，旧库存不进新代码。“回复不符合协议”因此只在本次运行中报告，任务历史仍记 `invalidTransfer`，不改数据库结构。

## 待验

- 真卡：端口检查后立即断开对卡有无影响；首个回复能否触发确认。
- 真实的权限提示：允许、拒绝、不回答、等待中取消。从终端运行的程序自动获准，须用签名的 App 测。
- Wi-Fi 关闭、未加入网络、热点没有网关时，系统给出的路径和原因。
- 同时接有线网络，以及上表中的各类 VPN。
- iPhone 上的表现。
