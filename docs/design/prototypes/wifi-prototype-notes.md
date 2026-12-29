# Wi-Fi 快传 · 完整 User Journey

**Throwaway / 合成模拟 / 只保留用户选定的 Wi-Fi 快传界面，非产品实现或投产验收。** 该界面来自已选定的历史方案，已按双审修订并修复恢复失败后的备用确认循环。历史多方案可由版本记录追溯，当前页面不再提供切换或对比入口。

Wi-Fi 是文件主传输；BLE 发现、认证、热点开关保留，蓝牙文件传输只在用户明确确认时备用。没有设备、权限、系统设置、网络切换、上传或真实文件操作。所有录音名称、2032 年日期、时长、MB 大小都是新造合成资料，不是设备实测。

## 启动、入口与完整旅程

```sh
python3 docs/design/prototypes/serve-wifi-prototype.py --port 8798
```

仅标准库、bind 127.0.0.1、serve 当前 prototype 目录。也支持直接打开 file:// HTML 并附 query。实施者没有启动 HTTP 服务。

- [canonical 完整旅程](user-journey.html)：**无 query** 也整合 Wi-Fi 快传；保留 A 首次、B 日常、C 异常、D 云端重转和界面索引。
- [完整旅程的 Wi-Fi 别名](user-journey.html?prototype=wifi&variant=A)：不再覆盖成三段增量页，不会丢 D。
- [Wi-Fi 快传](card.html?prototype=wifi&variant=A)：选定方向，沿用真实窗口/侧栏/列表与详情密度。
- [普通 Card 历史演示](card.html)：原场景仍可独立使用。首次连接/认证的旅程链接使用 memory=1；首次认证及 memory=1 密钥修复设置页的“验证并重连”都转入 Wi-Fi 快传；普通无 memory 参数的历史设置页仍回旧清单。

旅程步骤按原约定新标签、rel=noopener，缩略 iframe 使用 embed=1；memory=1 让历史回听/转录/编辑/导出/设置页面及后续链接跳过共享持久化。canonical journey 自己的主题也只在内存中。既有云端目标服务/首次上传确认路径保留，快传授权不会替代上传同意。

## 默认与布局

- 默认选全部未入库项，显示本批条数、合成总大小，提供全选/清空、刷新合成清单。历史已入库与本批提交数分开；未选项明确“未选入本批次”。
- 同意开始后本批锁定，结束后点“继续选择下一批”，默认再选未入库/非待核对项。传输期间不追加清单。
- 每批先确认当前网络 → 卡热点，醒目提示通话、远程连接、云同步可能中断；不估计耗时、不保证互联网恢复。初始蓝牙为次级链接，拒绝/故障后明确呈现。
- 动态阶段标题取代固定快传宣传标题，任务眉题显示当前 Wi-Fi 或蓝牙备用通道；右侧可滚动内容与固定网络/操作底栏分开，停止入口不随内容滚走。1020×560 深浅色需 Root 实际复核，不能只靠 CSS 推定通过。
- 侧栏“全部录音”、全局“查看录音”会切到真正可点击的**同页内存库**；可查看/模拟回听已入库项并回任务。任务和网络提醒持续保留，切视图不取消、不丢内存。后续回听/转录/编辑/导出完整历史演示可在新标签继续，明确是独立示例。

## 文件结果与网络结果独立

1. 加入 → 接收 → 完整性校验 → 本机写入 → 模拟提交。接收完成不显示入库成功；校验不是满格成功条，只有提交或核对已提交才增加保存数。
2. joining、transferring、verifying、writing、interrupted、controlLost、非原网络 joinFailed 均有停止恢复出口。中止校验说明本条不入库，在当前任务可重新核验，停止后明确下次从零取回；已经通过校验的写入失败/停止项进入可重入的本机登记队列。
3. 校验失败、本机写入失败、登记结果未知各有独立状态：重新核验、修复本机后补登记、先核对提交。不能把本机失败归咎 Wi-Fi，不靠反复下载解决未知登记。
4. 记录本批开始前的连接（也可为另一网络），区分未改变、切换结果未确认、已改变和已恢复/手动离开热点。最后一条提交/停止只在本批实际切网或切换结果未确认时进入恢复；未切网的蓝牙首传结束、首次取消、库内补登记不改变 Mac 网络。热点关闭可独立尝试，不假称 Mac 连接改变。结果仍需“模拟”按钮推进。
5. Mac 网络恢复与关闭卡热点分别出结果。蓝牙断开先保守暂停，保留当前阶段/已保存数；确认前断开如实显示已关闭的热点，重连回确认；首次备用确认断开后取消可回未连接引导；Mac 恢复不等蓝牙。没有确认热点关闭时只称“未知/可能仍开/关闭失败”，不承诺超时自关。
6. 恢复失败提供页面内手动设置指引、模拟连接另一网络、重新检查、查看录音/回任务。“稍后处理网络”只结束本批并保留失败提醒，不重启恢复，不把已完成批次改成停止未完成；主动再次恢复才重试。连接另一网络只证明离开卡热点，互联网仍显示未确认；需要独立“模拟检查互联网可达”才变为可调度网络任务。
7. 转录设置是独立内存视图：默认手动，本地自动与网络自动分开；网络自动另需显式上传同意，并等待离开卡热点且互联网确认。这里只显示是否可调度，**不执行转录或上传**。

## 蓝牙确认与焦点

确认列出本次剩余 N 条名称，已保存不重传，仅本次有效，下批仍 Wi-Fi。未传过项叫“开始”，中断项才称从零重试，绝非断点续传。网络未恢复时保留警告，不静默继续；用户若仍选择备用必须再次明确确认。取消或 Esc 会同时撤销本轮 pending 通道、已同意标记和备用意图，之后任何网络恢复都不能再偷偷开始蓝牙；若要用蓝牙必须重新确认。首次确认且恢复成功的预定备用路径、恢复失败后二次明确确认的剩余项路径均保留。

用户触发阶段变化时焦点去阶段标题或安全取消；备用确认默认取消，Esc 退出确认。后台模拟事件不主动聚焦产品标题，稳定的 aria-live 节点播报阶段/结果/网络。侧栏不再承担反复 status 播报。iframe 不移焦、不显示设计面板；页面不再有方案切换浮层或左右键切换。VoiceOver 未运行，不宣称可访问性验收通过。

## 静态场景 URL

以下均为白名单合成预设，不代表已经发生实际操作。手动动作只在内存中，刷新回入口预设。为兼容旧链接，variant 参数统一归一为 A；所有其他旧值都渲染同一已选界面，不是方案选择。

- [首次选择](card.html?prototype=wifi&variant=A&demo=normal)、[日常历史/刷新](card.html?prototype=wifi&variant=A&demo=daily)
- [切网确认](card.html?prototype=wifi&variant=A&demo=confirm)、[卡热点重试确认](card.html?prototype=wifi&variant=A&demo=retryConfirm)
- [部分完成后中断](card.html?prototype=wifi&variant=A&demo=interrupted)、[主动停止后的自动恢复](card.html?prototype=wifi&variant=A&demo=stopped)
- [途中控制断开](card.html?prototype=wifi&variant=A&demo=controlLost)、[加入时控制断开](card.html?prototype=wifi&variant=A&demo=controlLostJoining)
- [恢复失败](card.html?prototype=wifi&variant=A&demo=restoreFailed)、[手动连接其他网络](card.html?prototype=wifi&variant=A&demo=manualNetwork)
- [校验失败](card.html?prototype=wifi&variant=A&demo=validationFailed)、[写入失败](card.html?prototype=wifi&variant=A&demo=writeFailed)、[登记待核对](card.html?prototype=wifi&variant=A&demo=registrationPending)
- [已保存库](card.html?prototype=wifi&variant=A&demo=library)、[热点关闭失败](card.html?prototype=wifi&variant=A&demo=hotspotCloseFailed)

## 检查与生产待验证

本轮针对 PR55 最终双审的 M1–M7 修改，原审查的静态 PASS 不覆盖已实测发现的失败。Node/链接/白空格静态结果见交接；旧版 Root 11/32 项检查不作为这些新分支的验证。既有 Playwright 环境要求 approval 而 policy 为 never，本轮不绕过或重试受限入口。实际浏览器操作由 Root 按正负配对请求执行；VoiceOver 未验。

生产仍待技术验证：BLE 断开后 Wi-Fi 能否独立继续、热点开启/关闭/不可达的确切证据、Mac 恢复与其他网络/互联网判定、真实校验/磁盘写入/提交未知、批次取消与完整文件保全、系统生命周期和辅助功能。关窗/退出/睡眠/拔卡不在网页中伪造结果；生产需独立设计和验证，刷新仅重置模拟。既有 PR53 长样本/恢复未知边界未因 UI 修订解决。没有真实 Swift/App、设备、凭据、网络设置、上传或库访问。
